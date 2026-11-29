begin;

alter table public.categories
  add column first_start time,
  add column last_start time,
  add constraint category_booking_start_window check (
    (first_start is null and last_start is null)
    or (first_start is not null and last_start is not null
      and first_start < time '24:00' and last_start < time '24:00'
      and mod(extract(epoch from first_start), 1800) = 0
      and mod(extract(epoch from last_start), 1800) = 0)
  );

create function public.set_merchant_category_booking_hours(
  p_shop_id uuid, p_code text, p_first_start time, p_last_start time
)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not reserveflow_private.is_shop_owner(p_shop_id) then raise insufficient_privilege; end if;
  update public.categories
  set first_start = p_first_start, last_start = p_last_start
  where shop_id = p_shop_id and code = p_code;
  if not found then raise no_data_found; end if;
end;
$$;
revoke all on function public.set_merchant_category_booking_hours(uuid,text,time,time) from public,anon,authenticated;
grant execute on function public.set_merchant_category_booking_hours(uuid,text,time,time) to authenticated;

create function reserveflow_private.category_allows_start(p_first time, p_last time, p_start time)
returns boolean language sql immutable set search_path = '' as $$
  select case
    when p_first is null then true
    when p_first <= p_last then p_start between p_first and p_last
    else p_start >= p_first or p_start <= p_last
  end;
$$;

create or replace function public.booking_catalog(p_shop_slug text)
returns jsonb
language sql stable security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'name', s.name,
    'timezone', s.timezone,
    'slip_attachments_enabled', true,
    'promptpay_enabled', exists(select 1 from public.shop_promptpay p where p.shop_id=s.id),
    'promptpay_mobile', (select p.mobile from public.shop_promptpay p where p.shop_id=s.id and length(p.mobile)=10),
    'categories', coalesce((
      select jsonb_agg(jsonb_build_object(
        'code', c.code, 'name', c.name, 'template', c.template,
        'price', c.price, 'service_fee', c.service_fee, 'hour_promotions', c.hour_promotions,
        'first_start', to_char(c.first_start,'HH24:MI'), 'last_start', to_char(c.last_start,'HH24:MI'),
        'resources', coalesce((
          select jsonb_agg(jsonb_build_object(
            'code', r.code, 'name', r.name, 'description', r.description, 'capacity', r.capacity, 'position', r.display->>'position', 'photo', r.display->>'photo'
          ) order by r.code)
          from public.resources r
          where (r.shop_id, r.category_code) = (c.shop_id, c.code) and not (r.display @> '{"archived":true}')
        ), '[]'::jsonb)
      ) order by c.sort_order, c.code)
      from public.categories c
      where c.shop_id = s.id and c.visible
    ), '[]'::jsonb)
  )
  from public.shops s
  where s.slug = p_shop_slug and s.public_booking_enabled and reserveflow_private.shop_booking_active(s.id);
$$;

create or replace function reserveflow_private.rf_submit_customer_booking(
  p_request_id uuid, p_shop_slug text, p_category_code text, p_resource_code text,
  p_date date, p_hour integer, p_hours integer, p_guests integer, p_tickets integer,
  p_name text, p_phone text, p_note text, p_minute integer, p_offer_amount numeric
)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  selected record;
  start_at timestamptz;
  end_at timestamptz;
  local_today date;
  duration_hours integer;
  quantity integer;
  total numeric;
  saved public.bookings%rowtype;
  customer_name text := btrim(coalesce(p_name, ''));
  normalized_phone text := regexp_replace(coalesce(p_phone, ''), '[[:space:]-]', '', 'g');
  customer_note text := btrim(coalesce(p_note, ''));
begin
  if p_request_id is null or p_date is null or not isfinite(p_date)
    or p_hour is null or p_hour not between 0 and 23
    or p_minute is null or p_minute not in (0, 30)
    or char_length(customer_name) not between 1 and 100
    or normalized_phone !~ '^0[0-9]{8,9}$' or char_length(customer_note) > 500
  then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  select s.id, s.timezone, c.template, c.price, c.service_fee, c.hour_promotions, c.first_start, c.last_start, r.capacity, r.display
    into selected
  from public.shops s
  join public.categories c on c.shop_id = s.id
  join public.resources r on (r.shop_id, r.category_code) = (c.shop_id, c.code)
  where s.slug = p_shop_slug and s.public_booking_enabled and c.visible
    and c.code = p_category_code and r.code = p_resource_code for share of r,c;
  if not found then
    raise exception using errcode = '22023', message = 'BOOKING_OPTION_UNAVAILABLE';
  end if;

  if selected.template in ('table', 'vip') then
    if p_guests is null or p_guests not between 1 and 100
      or (selected.capacity is not null and p_guests > selected.capacity) then
      raise exception using errcode = '22023', message = 'INVALID_CAPACITY';
    end if;
  elsif p_guests is not null then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  if selected.template = 'ticket' then
    if p_tickets is null or p_tickets not between 1 and 10
      or (selected.capacity is not null and p_tickets > selected.capacity) then
      raise exception using errcode = '22023', message = 'INVALID_CAPACITY';
    end if;
  elsif p_tickets is not null then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  if selected.template in ('staff', 'vip', 'seat') then
    if p_hours is null or p_hours not between 1 and
      (case when selected.template = 'seat' then 6 else 5 end) then
      raise exception using errcode = '22023', message = 'INVALID_BOOKING';
    end if;
    duration_hours := p_hours;
    quantity := p_hours;
  else
    if p_hours is not null and p_hours not between 1 and 5 then
      raise exception using errcode = '22023', message = 'INVALID_BOOKING';
    end if;
    duration_hours := coalesce(p_hours,2);
    quantity := coalesce(p_guests, p_tickets);
  end if;

  local_today := ((statement_timestamp() at time zone selected.timezone)-interval '6 hours')::date;
  start_at := (p_date + make_time(p_hour, p_minute, 0)) at time zone selected.timezone;
  end_at := start_at + make_interval(hours => duration_hours);
  total := coalesce(p_offer_amount,reserveflow_private.booking_category_amount(selected.template,selected.price,
    selected.service_fee,selected.hour_promotions,quantity));
  if total > 9999999999.99 then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING_PRICE';
  end if;

  -- Serialize retries for the same opaque request ID, including simultaneous calls.
  perform pg_advisory_xact_lock(hashtextextended('booking-request:' || p_request_id::text, 0));
  select * into saved from public.bookings where id = p_request_id;
  if found then
    if (saved.shop_id, saved.category_code, saved.resource_code, saved.starts_at, saved.ends_at,
        saved.guests, saved.tickets, saved.customer_name, saved.customer_phone, saved.customer_note)
      is distinct from (selected.id, p_category_code, p_resource_code, start_at, end_at,
        p_guests, p_tickets, customer_name, normalized_phone, customer_note) then
      raise exception using errcode = '22023', message = 'BOOKING_REQUEST_MISMATCH';
    end if;
    return jsonb_build_object('id', saved.id, 'amount', saved.amount);
  end if;

  if not reserveflow_private.shop_booking_active(selected.id) then
    raise exception using errcode='22023',message='BOOKING_OPTION_UNAVAILABLE';
  end if;
  if selected.display @> '{"archived":true}' then
    raise exception using errcode = '22023', message = 'BOOKING_OPTION_UNAVAILABLE';
  end if;

  if start_at <= statement_timestamp() or ((start_at at time zone selected.timezone)-interval '6 hours')::date > local_today + 90 then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING_DATE';
  end if;

  if not reserveflow_private.category_allows_start(selected.first_start, selected.last_start, make_time(p_hour,p_minute,0)) then
    raise exception using errcode='22023', message='BOOKING_OUTSIDE_CATEGORY_HOURS';
  end if;

  -- Lightweight abuse limit for enabled test shops, independent of UI validation.
  perform pg_advisory_xact_lock(hashtextextended('booking-phone:' || selected.id::text || ':' || normalized_phone, 0));
  if (select count(*) from public.bookings b where b.shop_id = selected.id
      and b.customer_phone = normalized_phone
      and b.created_at > statement_timestamp() - interval '1 hour') >= 5 then
    raise exception using errcode = '22023', message = 'BOOKING_RATE_LIMIT';
  end if;

  insert into public.bookings (
    id, shop_id, category_code, resource_code, starts_at, ends_at,
    customer_name, customer_phone, customer_note, guests, tickets, amount, status
  ) values (
    p_request_id, selected.id, p_category_code, p_resource_code, start_at, end_at,
    customer_name, normalized_phone, customer_note, p_guests, p_tickets, total, 'pending_confirm'
  );

  return jsonb_build_object('id', p_request_id, 'amount', total);
exception when exclusion_violation then
  raise exception using errcode = '23P01', message = 'BOOKING_SLOT_TAKEN';
end;
$$;

create or replace function public.booking_resource_next_start(
  p_shop_slug text,p_category_code text,p_resource_code text,p_business_date date,p_after time,p_hours integer
)
returns text language sql stable security definer set search_path='' as $$
  select to_char(candidate.starts,'HH24:MI')
  from public.shops s
  join public.categories c on c.shop_id=s.id and c.code=p_category_code and c.visible
  join public.resources r on r.shop_id=c.shop_id and r.category_code=c.code and r.code=p_resource_code
  cross join lateral (select coalesce(c.first_start,time '06:00') as first_start,
    coalesce(c.last_start,time '05:30') as last_start) hours
  cross join lateral generate_series(p_business_date + hours.first_start,
    p_business_date + (hours.last_start < hours.first_start)::integer + hours.last_start,
    interval '30 minutes') candidate(starts)
  where s.slug=p_shop_slug and s.public_booking_enabled
    and c.template in ('table','seat','vip')
    and reserveflow_private.shop_booking_active(s.id)
    and p_hours between 1 and case when c.template='seat' then 6 else 5 end
    and p_business_date >= (statement_timestamp() at time zone s.timezone)::date - 1
    and ((candidate.starts - interval '6 hours')::date <=
      ((statement_timestamp() at time zone s.timezone)-interval '6 hours')::date+90)
    and candidate.starts > p_business_date + case when hours.last_start < hours.first_start and p_after < hours.first_start then 1 else 0 end + p_after
    and (candidate.starts at time zone s.timezone) > statement_timestamp()
    and public.booking_floor_availability(s.id,c.code,r.code,candidate.starts at time zone s.timezone,
      (candidate.starts at time zone s.timezone)+make_interval(hours=>p_hours)) not in ('booked','review','in_use')
  order by candidate.starts limit 1;
$$;

notify pgrst,'reload schema';
commit;
