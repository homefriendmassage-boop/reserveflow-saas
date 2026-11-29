begin;

alter table reserveflow_private.pr_rounds
  add column first_multiplier integer not null default 1 check(first_multiplier between 1 and 3),
  add column cancellation_reason text check(length(cancellation_reason) between 1 and 300);

create function reserveflow_private.pr_credit_hours(p_start timestamptz,p_stop timestamptz,p_multiplier integer)
returns integer language sql immutable strict set search_path='' as $$
  select case when p_stop<=p_start then 0
    else ceil(extract(epoch from p_stop-p_start)/3600)::integer + p_multiplier-1 end;
$$;

create function reserveflow_private.pr_round_quarter(p_local timestamp)
returns timestamp language sql immutable strict set search_path='' as $$
  select date_trunc('hour',p_local)+make_interval(mins=>(
    (extract(minute from p_local)::integer/15)*15+
    case when extract(minute from p_local)::integer%15>=11 then 15 else 0 end));
$$;

create function reserveflow_private.pr_first_multiplier(p_booking uuid)
returns integer language sql stable set search_path='' as $$
  select case when current_setting('reserveflow.pr_request',true)=p_booking::text
    then coalesce(nullif(current_setting('reserveflow.pr_multiplier',true),'')::integer,1) else 1 end;
$$;

create or replace function public.create_merchant_booking(
  p_shop_id uuid, p_request_id uuid, p_category_code text, p_resource_code text,
  p_date date, p_hour integer, p_minute integer, p_guests integer, p_hours integer, p_tickets integer, p_name text, p_phone text
)
returns uuid
language plpgsql security definer
set search_path = ''
as $$
declare
  resource record;
  role_name text;
  start_at timestamptz;
  clock_time timestamptz := statement_timestamp();
  walk_in boolean := p_date is null and p_hour is null and p_minute is null;
  normalized_phone text := regexp_replace(coalesce(p_phone, ''), '[[:space:]-]', '', 'g');
  guest_name text := coalesce(nullif(btrim(p_name), ''), 'ลูกค้าหน้าร้าน');
  total numeric;
  duration_hours integer;
  quantity integer;
  existing public.bookings%rowtype;
begin
  select role into role_name from public.shop_members where shop_id=p_shop_id and user_id=(select auth.uid());
  if role_name is null then raise insufficient_privilege; end if;

  select s.timezone, c.price, c.service_fee, case when s.promotions_online_only then '{}'::jsonb else c.hour_promotions end as hour_promotions, c.template, r.capacity,r.display into resource
  from public.shops s
  join public.categories c on c.shop_id = s.id
  join public.resources r on (r.shop_id, r.category_code) = (c.shop_id, c.code)
  where s.id = p_shop_id
    and c.code = p_category_code and r.code = p_resource_code for share of r,c;

  if not found or p_request_id is null
    or char_length(guest_name) > 100
    or (normalized_phone <> '' and normalized_phone !~ '^0[0-9]{8,9}$') then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  if role_name='staff' and (resource.template not in ('table','seat') or not walk_in) then
    raise exception using errcode='42501',message='MERCHANT_BOOKING_FORBIDDEN';
  end if;

  if resource.template in ('table', 'vip') then
    if p_guests is null or p_guests not between 1 and 100
      or (resource.capacity is not null and p_guests > resource.capacity) then
      raise exception using errcode = '22023', message = 'INVALID_CAPACITY';
    end if;
  elsif p_guests is not null then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  if resource.template = 'ticket' then
    if p_tickets is null or p_tickets not between 1 and 10
      or (resource.capacity is not null and p_tickets > resource.capacity) then
      raise exception using errcode = '22023', message = 'INVALID_CAPACITY';
    end if;
  elsif p_tickets is not null then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  if resource.template in ('staff', 'vip', 'seat') then
    if p_hours is null or p_hours not between 1 and
      (case when resource.template = 'seat' then 6 else 5 end) then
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

  if walk_in then
    start_at := case when resource.template='staff' then
      reserveflow_private.pr_round_quarter(clock_time at time zone resource.timezone) at time zone resource.timezone
      else clock_time end;
  else
    if p_date is null or not isfinite(p_date)
      or p_hour is null or p_hour not between 0 and 23
      or p_minute is null or (case when resource.template='staff' then p_minute not in (0,15,30,45) else p_minute not in (0,30) end) then
      raise exception using errcode = '22023', message = 'INVALID_BOOKING_DATE';
    end if;
    start_at := (p_date + make_time(p_hour, p_minute, 0)) at time zone resource.timezone;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('booking-request:' || p_request_id::text, 0));
  select * into existing from public.bookings where id = p_request_id;
  if found then
    if (existing.shop_id, existing.category_code, existing.resource_code,
        existing.guests, existing.tickets, existing.customer_name, existing.customer_phone)
      is distinct from (p_shop_id, p_category_code, p_resource_code, p_guests, p_tickets, guest_name, normalized_phone)
      or existing.ends_at <> existing.starts_at + make_interval(hours => duration_hours)
      or (not walk_in and existing.starts_at <> start_at) then
      raise exception using errcode = '22023', message = 'BOOKING_REQUEST_MISMATCH';
    end if;
    return existing.id;
  end if;

  if resource.display @> '{"archived":true}' then
    raise exception using errcode = '22023', message = 'BOOKING_OPTION_UNAVAILABLE';
  end if;
  if not walk_in and (start_at <= clock_time or ((start_at at time zone resource.timezone)-interval '6 hours')::date >
    ((clock_time at time zone resource.timezone)-interval '6 hours')::date + 90) then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING_DATE';
  end if;
  total := reserveflow_private.booking_category_amount(resource.template,resource.price,
    resource.service_fee,resource.hour_promotions,quantity);
  if resource.template='staff' and reserveflow_private.pr_first_multiplier(p_request_id)>1 then
    total := resource.price*(duration_hours+reserveflow_private.pr_first_multiplier(p_request_id)-1)
      +resource.service_fee;
  end if;
  if total > 9999999999.99 then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING_PRICE';
  end if;

  insert into public.bookings (
    id, shop_id, category_code, resource_code, starts_at, ends_at,
    customer_name, customer_phone, guests, tickets, amount, status
  ) values (
    p_request_id, p_shop_id, p_category_code, p_resource_code, start_at, start_at + make_interval(hours => duration_hours),
    guest_name, normalized_phone, p_guests, p_tickets, total, case when walk_in then 'checked_in' else 'confirmed' end
  );
  return p_request_id;
exception when exclusion_violation then
  raise exception using errcode = '23P01', message = 'BOOKING_SLOT_TAKEN';
end;
$$;

create or replace function public.create_merchant_actual_booking(
  p_shop_id uuid, p_request_id uuid, p_category_code text, p_resource_code text,
  p_date date, p_hour integer, p_minute integer, p_guests integer, p_hours integer, p_tickets integer, p_name text, p_phone text
)
returns uuid
language plpgsql security definer
set search_path = ''
as $$
declare
  resource record;
  role_name text;
  start_at timestamptz;
  clock_time timestamptz := statement_timestamp();
  normalized_phone text := regexp_replace(coalesce(p_phone, ''), '[[:space:]-]', '', 'g');
  guest_name text := coalesce(nullif(btrim(p_name), ''), 'ลูกค้าหน้าร้าน');
  total numeric;
  duration_hours integer;
  quantity integer;
  existing public.bookings%rowtype;
begin
  select role into role_name from public.shop_members where shop_id=p_shop_id and user_id=(select auth.uid());
  if role_name is null then raise insufficient_privilege; end if;

  select s.timezone, c.price, c.service_fee, case when s.promotions_online_only then '{}'::jsonb else c.hour_promotions end as hour_promotions, c.template, r.capacity,r.display into resource
  from public.shops s
  join public.categories c on c.shop_id = s.id
  join public.resources r on (r.shop_id, r.category_code) = (c.shop_id, c.code)
  where s.id = p_shop_id
    and c.code = p_category_code and r.code = p_resource_code for share of r,c;

  if not found or p_request_id is null
    or char_length(guest_name) > 100
    or (normalized_phone <> '' and normalized_phone !~ '^0[0-9]{8,9}$') then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  if role_name='staff' and resource.template<>'table' then
    raise exception using errcode='42501',message='MERCHANT_BOOKING_FORBIDDEN';
  end if;

  if resource.template in ('table', 'vip') then
    if p_guests is null or p_guests not between 1 and 100
      or (resource.capacity is not null and p_guests > resource.capacity) then
      raise exception using errcode = '22023', message = 'INVALID_CAPACITY';
    end if;
  elsif p_guests is not null then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  if resource.template = 'ticket' then
    if p_tickets is null or p_tickets not between 1 and 10
      or (resource.capacity is not null and p_tickets > resource.capacity) then
      raise exception using errcode = '22023', message = 'INVALID_CAPACITY';
    end if;
  elsif p_tickets is not null then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING';
  end if;

  if resource.template in ('staff', 'vip', 'seat') then
    if p_hours is null or p_hours not between 1 and
      (case when resource.template = 'seat' then 6 else 5 end) then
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

  if p_date is null or not isfinite(p_date)
    or p_hour is null or p_hour not between 0 and 23 or p_minute is null or p_minute not between 0 and 59 then
    raise exception using errcode='22023',message='INVALID_ACTUAL_BOOKING_DATE';
  end if;
  start_at := (p_date+make_time(p_hour,p_minute,0)) at time zone resource.timezone;

  perform pg_advisory_xact_lock(hashtextextended('booking-request:' || p_request_id::text, 0));
  select * into existing from public.bookings where id = p_request_id;
  if found then
    if (existing.shop_id, existing.category_code, existing.resource_code,
        existing.guests, existing.tickets, existing.customer_name, existing.customer_phone)
      is distinct from (p_shop_id, p_category_code, p_resource_code, p_guests, p_tickets, guest_name, normalized_phone)
      or existing.ends_at <> existing.starts_at + make_interval(hours => duration_hours)
      or existing.starts_at <> start_at then
      raise exception using errcode = '22023', message = 'BOOKING_REQUEST_MISMATCH';
    end if;
    return existing.id;
  end if;

  if resource.template='staff' and p_minute not in (0,15,30,45) then
    raise exception using errcode='22023',message='INVALID_BOOKING';
  end if;
  if resource.display @> '{"archived":true}' then
    raise exception using errcode = '22023', message = 'BOOKING_OPTION_UNAVAILABLE';
  end if;
  if start_at > clock_time then
    raise exception using errcode='22023',message='INVALID_ACTUAL_BOOKING_DATE';
  end if;
  total := reserveflow_private.booking_category_amount(resource.template,resource.price,
    resource.service_fee,resource.hour_promotions,quantity);
  if resource.template='staff' and reserveflow_private.pr_first_multiplier(p_request_id)>1 then
    total := resource.price*(duration_hours+reserveflow_private.pr_first_multiplier(p_request_id)-1)
      +resource.service_fee;
  end if;
  if total > 9999999999.99 then
    raise exception using errcode = '22023', message = 'INVALID_BOOKING_PRICE';
  end if;

  insert into public.bookings (
    id, shop_id, category_code, resource_code, starts_at, ends_at,
    customer_name, customer_phone, guests, tickets, amount, status
  ) values (
    p_request_id, p_shop_id, p_category_code, p_resource_code, start_at, start_at + make_interval(hours => duration_hours),
    guest_name, normalized_phone, p_guests, p_tickets, total, 'checked_in'
  );
  return p_request_id;
exception when exclusion_violation then
  raise exception using errcode = '23P01', message = 'BOOKING_SLOT_TAKEN';
end;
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
    or p_minute is null or p_minute not in (0, 15, 30, 45)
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

  if selected.template<>'staff' and p_minute not in (0,30) then
    raise exception using errcode='22023',message='INVALID_BOOKING';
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

create or replace function reserveflow_private.pr_booking_changed() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.categories where (shop_id,code)=(new.shop_id,new.category_code) and template='staff') then return new; end if;
  perform reserveflow_private.pr_lock(new.shop_id);
  if tg_op='INSERT' then
    insert into reserveflow_private.pr_rounds(booking_id,created_by,mode,started_at,planned_end,operator_id,location_booking_id,first_multiplier)
    select new.id,actor.id,case when new.status='checked_in' then 'timed' end,
      case when new.status='checked_in' then new.starts_at end,
      case when new.status='checked_in' then new.ends_at end,
      case when new.status='checked_in' then actor.id end,
      case when current_setting('reserveflow.pr_request',true)=new.id::text
        then nullif(current_setting('reserveflow.pr_location',true),'')::uuid end,
      reserveflow_private.pr_first_multiplier(new.id)
    from (select case when exists(select 1 from public.shop_members
      where shop_id=new.shop_id and user_id=auth.uid() and role in ('owner','admin','cashier','staff')) then auth.uid() end id) actor;
    if new.status='checked_in' then
      perform reserveflow_private.pr_queue(new.id,'started');
    end if;
  elsif new.status='completed' and old.status is distinct from 'completed' then
    update reserveflow_private.pr_rounds set stopped_at=greatest(clock_timestamp(),started_at),operator_id=auth.uid()
    where booking_id=new.id and started_at is not null and stopped_at is null;
    if found then perform reserveflow_private.pr_queue(new.id,'done'); end if;
  end if;
  if new.status='confirmed' and (tg_op='INSERT' or old.status is distinct from 'confirmed') then
    perform reserveflow_private.pr_queue(new.id,'confirmed');
  end if;
  if (tg_op='INSERT' and new.status in ('confirmed','checked_in')) or (tg_op='UPDATE' and
    (new.status is distinct from old.status or new.starts_at is distinct from old.starts_at)) then
    perform reserveflow_private.pr_reschedule(new.shop_id);
  end if;
  return new;
end;
$$;

create or replace function reserveflow_private.pr_queue(p_booking uuid,p_event text,p_due timestamptz default now(),
  p_group boolean default false,p_next uuid default null)
returns void language sql set search_path='' as $$
  insert into reserveflow_private.line_outbox(kind,target_id,sender_bot_id,payload,next_at)
  select 'pr_round',target.id,target.bot_id,jsonb_build_object(
    'booking',b.id,'event',p_event,'next_booking',p_next,'shop',s.name,'person',person.name,
    'location',coalesce(room.name,'รอระบุห้อง/โต๊ะ'),
    'start',to_char(coalesce(round.started_at,b.starts_at) at time zone s.timezone,'DD/MM HH24:MI'),
    'end',coalesce(to_char((case when p_event='confirmed' then b.ends_at
      else coalesce(round.stopped_at,round.planned_end) end) at time zone s.timezone,'DD/MM HH24:MI'),'รอแอดมินกดจบ'),
    'next_start',to_char(n.starts_at at time zone s.timezone,'DD/MM HH24:MI'),'next_key',n.starts_at,
    'operator',coalesce(actor.display_name,round.operator_id::text,''),
    'creator',coalesce(creator.display_name,round.created_by::text,case when b.booking_channel='online' then 'จองออนไลน์' else '' end),
    'round_hours',reserveflow_private.pr_credit_hours(round.started_at,round.stopped_at,round.first_multiplier),
    'day_hours',coalesce(total.hours,0),'mode',round.mode,
    'accent',case when p_event='done' then coalesce(settings.done_color,'#149F79')
      when round.mode='auto' then coalesce(settings.auto_color,'#FFAD00')
      when round.mode='timed' then coalesce(settings.timed_color,'#E62C78') end),p_due
  from public.bookings b join public.shops s on s.id=b.shop_id
  join reserveflow_private.pr_resources link on (link.shop_id,link.category_code,link.resource_code)=(b.shop_id,b.category_code,b.resource_code)
  join reserveflow_private.pr_people person on person.id=link.person_id
  left join reserveflow_private.pr_rounds round on round.booking_id=b.id
  left join public.bookings location on location.id=round.location_booking_id
  left join public.resources room on (room.shop_id,room.category_code,room.code)=(location.shop_id,location.category_code,location.resource_code)
  left join public.bookings n on n.id=p_next
  left join lateral (select coalesce(i.identity_data->>'name',i.identity_data->>'full_name') display_name
    from auth.identities i where i.user_id=round.operator_id and i.provider in ('custom:line','custom:line-manual')
    order by i.created_at desc limit 1) actor on true
  left join lateral (select coalesce(i.identity_data->>'name',i.identity_data->>'full_name') display_name
    from auth.identities i where i.user_id=round.created_by and i.provider in ('custom:line','custom:line-manual')
    order by i.created_at desc limit 1) creator on true
  left join lateral (
    select sum(reserveflow_private.pr_credit_hours(pr.started_at,pr.stopped_at,pr.first_multiplier)) hours
    from reserveflow_private.pr_rounds pr join public.bookings pb on pb.id=pr.booking_id
    join reserveflow_private.pr_resources pl on (pl.shop_id,pl.category_code,pl.resource_code)=(pb.shop_id,pb.category_code,pb.resource_code)
    where pl.person_id=person.id and pb.status<>'cancelled' and pr.stopped_at is not null
      and ((pr.started_at at time zone s.timezone)-interval '6 hours')::date =
          ((round.started_at at time zone s.timezone)-interval '6 hours')::date
  ) total on true
  left join reserveflow_private.pr_settings settings on settings.shop_id=b.shop_id
  join reserveflow_private.line_targets target on
    ((not p_group and target.id=person.line_target_id) or
     (p_group and target.id=person.reminder_target_id and target.target_type='group'))
    and target.owner_scope=b.shop_id::text
  join reserveflow_private.shop_line_channels channel on channel.shop_id=b.shop_id and channel.bot_id=target.bot_id
  where b.id=p_booking;
$$;

create or replace function public.get_pr_schedule(p_shop uuid,p_day date)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare zone text; day_start timestamptz; day_end timestamptz;
begin
  perform reserveflow_private.pr_authorize(p_shop);
  select timezone into strict zone from public.shops where id=p_shop;
  day_start := (p_day+time '06:00') at time zone zone;
  day_end := (p_day+1+time '06:00') at time zone zone;
  return jsonb_build_object(
    'start',day_start,'end',day_end,'owner',exists(select 1 from public.shop_members where shop_id=p_shop and user_id=auth.uid() and role='owner'),
    'person_groups',true,
    'group_ready',not exists(select 1 from reserveflow_private.pr_people person
      left join reserveflow_private.line_targets t on t.id=person.reminder_target_id
      where person.shop_id=p_shop and person.retired_at is null
        and (t.id is null or not reserveflow_private.line_target_is_current(t))),
    'groups',coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'connected',t.created_at,'name',t.pr_label) order by t.created_at,t.id)
      from reserveflow_private.line_targets t where t.owner_scope=p_shop::text and t.target_type='group'
        and reserveflow_private.line_target_is_current(t)),'[]'),
    'settings',coalesce((select to_jsonb(s)-'shop_id' from reserveflow_private.pr_settings s where s.shop_id=p_shop),
      '{"reminder_minutes":15,"auto_color":"#FFAD00","timed_color":"#E62C78","done_color":"#149F79"}'::jsonb),
    'people',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'reminder_target_id',p.reminder_target_id,'retired',p.retired_at is not null,'has_link',p.line_target_id is not null,'linked',
      exists(select 1 from reserveflow_private.line_targets t
        join reserveflow_private.shop_line_channels c on c.shop_id=p.shop_id and c.bot_id=t.bot_id
        where t.id=p.line_target_id and t.owner_scope=p.shop_id::text)) order by p.name,p.id)
      from reserveflow_private.pr_people p where p.shop_id=p_shop),'[]'),
    'resources',coalesce((select jsonb_agg(jsonb_build_object('category',c.code,'code',r.code,'name',r.name,'label',c.name,'person',link.person_id)
      order by c.sort_order,r.name) from public.resources r join public.categories c on (c.shop_id,c.code)=(r.shop_id,r.category_code)
      left join reserveflow_private.pr_resources link on (link.shop_id,link.category_code,link.resource_code)=(r.shop_id,r.category_code,r.code)
      where r.shop_id=p_shop and c.template='staff' and not (r.display @> '{"archived":true}')),'[]'),
    'locations',coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'name',r.name,'start',b.starts_at) order by b.starts_at)
      from public.bookings b join public.categories c on (c.shop_id,c.code)=(b.shop_id,b.category_code)
      join public.resources r on (r.shop_id,r.category_code,r.code)=(b.shop_id,b.category_code,b.resource_code)
      where b.shop_id=p_shop and c.template in ('table','seat','vip') and b.status<>'cancelled'
        and b.starts_at<day_end and b.ends_at>day_start),'[]'),
    'rounds',coalesce((select jsonb_agg(jsonb_build_object(
      'id',b.id,'person',link.person_id,'status',b.status,'start',b.starts_at,'end',b.ends_at,
      'category',b.category_code,'resource',b.resource_code,'multiplier',coalesce(r.first_multiplier,1),'mode',r.mode,'started',r.started_at,'planned',r.planned_end,'stopped',r.stopped_at,
      'location_id',r.location_booking_id,'location',room.name,
      'created_by',coalesce(display.created_name,case when r.created_by is null then
        case when b.booking_channel='online' then 'จองออนไลน์' else 'ไม่ระบุผู้ลงจอง' end else r.created_by::text end),
      'live_next',next_booking.starts_at) order by b.starts_at,b.id)
      from public.bookings b join reserveflow_private.pr_resources link
        on (link.shop_id,link.category_code,link.resource_code)=(b.shop_id,b.category_code,b.resource_code)
      left join reserveflow_private.pr_rounds r on r.booking_id=b.id
      left join public.bookings loc on loc.id=r.location_booking_id
      left join public.resources room on (room.shop_id,room.category_code,room.code)=(loc.shop_id,loc.category_code,loc.resource_code)
      left join lateral (select coalesce(i.identity_data->>'name',i.identity_data->>'full_name') created_name
        from auth.identities i where i.user_id=r.created_by and i.provider in ('custom:line','custom:line-manual') order by i.created_at desc limit 1) display on true
      left join lateral (select n.starts_at from public.bookings n join reserveflow_private.pr_resources alias
        on (alias.shop_id,alias.category_code,alias.resource_code)=(n.shop_id,n.category_code,n.resource_code)
        where alias.person_id=link.person_id and n.id<>b.id and n.status in ('confirmed','checked_in')
          and r.stopped_at is null and n.starts_at>=r.started_at order by n.starts_at limit 1) next_booking on true
      where b.shop_id=p_shop and (b.status<>'cancelled' or r.started_at is not null) and (
        (coalesce(r.started_at,b.starts_at)<day_end and coalesce(r.stopped_at,r.planned_end,
          case when r.started_at is not null then now() else b.ends_at end)>day_start)
        or (r.started_at>=day_start and r.started_at<day_end)
      )),'[]'));
end;
$$;

create or replace function reserveflow_private.booking_pass_details(p_booking uuid)
returns jsonb language sql stable set search_path=''
as $$
  select jsonb_build_object('booking_id',b.id,'shop',s.name,'item',r.name,'category',c.name,
    'date',to_char((b.starts_at at time zone s.timezone)-interval '6 hours','DD/MM/YYYY'),
    'period',to_char(b.starts_at at time zone s.timezone,'HH24:MI')||
      case when (b.starts_at at time zone s.timezone)::time<time '06:00' then ' (+1 วัน)' else '' end||' – '||
      to_char(b.ends_at at time zone s.timezone,'HH24:MI')||
      case when ((b.starts_at at time zone s.timezone)-interval '6 hours')::date<>(b.ends_at at time zone s.timezone)::date
        then ' (+1 วัน)' else '' end,
    'hours',extract(epoch from b.ends_at-b.starts_at)/3600,'amount',b.amount,'status',b.status,
    'booking_channel',b.booking_channel,'category_template',c.template,
    'package_name',p.terms->>'name',
    'package_hours',p.terms->>'hours',
    'package_extra_hours',p.terms->>'extra_hours',
    'package_gift',p.terms->>'gift',
    'gift_coupon_status',case when p.terms->>'mode'='gift' then case
      when b.status='cancelled' or v.status='void' then 'void'
      when v.status='redeemed' then 'redeemed'
      when coalesce(v.expires_at,
        (reserveflow_private.rf_coupon_day_start(b.starts_at,s.timezone)+interval '1 day') at time zone s.timezone
      )<=now() then 'expired'
      when not reserveflow_private.rf_promotion_checked_in(b.id) then 'check_in_required'
      when v.id is null then 'payment_review'
      when binding.booking_id is null then 'not_linked'
      when delivery.status='sent' then 'sent'
      when delivery.status='failed' and delivery.attempts>=5 then 'failed'
      else 'queued' end end,
    'package_savings',greatest(0,(p.terms->>'regular_rate')::numeric*(p.terms->>'hours')::integer
      -(p.terms->>'price')::numeric))
  from public.bookings b join public.shops s on s.id=b.shop_id
  join public.categories c on (c.shop_id,c.code)=(b.shop_id,b.category_code)
  join public.resources r on (r.shop_id,r.category_code,r.code)=(b.shop_id,b.category_code,b.resource_code)
  left join reserveflow_private.rf_promotion_selections p on p.booking_id=b.id
  left join public.rf_promotion_vouchers v on v.booking_id=b.id and v.offer_id=p.offer_id
  left join reserveflow_private.rf_promotion_line_bindings binding on binding.booking_id=b.id
  left join public.rf_promotion_events delivery on delivery.voucher_id=v.id and delivery.kind='issued'
  where b.id=p_booking;
$$;
create function public.create_pr_merchant_booking(p_shop_id uuid,p_request jsonb,p_actual boolean,p_transfer boolean,
  p_line_user text,p_location uuid,p_multiplier integer)
returns uuid language plpgsql security definer set search_path='' as $$
declare booking uuid := (p_request->>'p_request_id')::uuid; result uuid;
begin
  if not exists(select 1 from public.shop_members where shop_id=p_shop_id and user_id=auth.uid()
    and role in ('owner','admin','cashier')) then raise insufficient_privilege; end if;
  if booking is null or p_multiplier not between 1 and 3 or p_multiplier is null or p_actual is null or p_transfer is null or
    (p_actual and p_transfer) then raise invalid_parameter_value; end if;
  if not exists(select 1 from public.categories where shop_id=p_shop_id and code=p_request->>'p_category_code' and template='staff')
    then raise invalid_parameter_value; end if;
  if p_location is not null and not exists(select 1 from public.bookings b join public.categories c
    on (c.shop_id,c.code)=(b.shop_id,b.category_code) where b.id=p_location and b.shop_id=p_shop_id
    and c.template in ('table','seat','vip') and b.status<>'cancelled')
  then raise exception 'PR_INVALID_LOCATION'; end if;
  perform pg_advisory_xact_lock(hashtextextended('booking-request:'||booking::text,0));
  if exists(select 1 from public.bookings b join reserveflow_private.pr_rounds r on r.booking_id=b.id
    where b.shop_id=p_shop_id and b.id=booking and (r.location_booking_id,r.first_multiplier) is distinct from (p_location,p_multiplier))
  then raise exception 'BOOKING_REQUEST_MISMATCH'; end if;
  perform set_config('reserveflow.pr_request',booking::text,true);
  perform set_config('reserveflow.pr_location',coalesce(p_location::text,''),true);
  perform set_config('reserveflow.pr_multiplier',p_multiplier::text,true);
  if p_transfer then
    result := public.create_counter_booking_payment(p_shop_id,p_request);
    -- The counter RPC creates an initial reservation before marking it as awaiting payment.
    delete from reserveflow_private.line_outbox where kind='pr_round' and delivered_at is null
      and payload->>'booking'=booking::text and payload->>'event' in ('confirmed','started')
      and exists(select 1 from public.bookings b where b.id=booking and b.status='pending_payment');
    update reserveflow_private.pr_rounds set mode=null,started_at=null,planned_end=null,operator_id=null
      where booking_id=booking and exists(select 1 from public.bookings b where b.id=booking and b.status='pending_payment');
    perform reserveflow_private.pr_reschedule(p_shop_id);
  else
    result := public.create_merchant_cash_booking(p_shop_id,p_request,p_actual,p_line_user);
  end if;
  if p_location is not null and not exists(
    select 1 from public.bookings b join public.shops s on s.id=b.shop_id
    join public.bookings room on room.id=p_location and room.shop_id=b.shop_id
    cross join lateral (
      select ((b.starts_at at time zone s.timezone)-interval '6 hours')::date work_day
    ) booked
    where b.id=booking and room.starts_at<((booked.work_day+1+time '06:00') at time zone s.timezone)
      and room.ends_at>((booked.work_day+time '06:00') at time zone s.timezone)
  ) then raise exception 'PR_INVALID_LOCATION'; end if;
  return result;
end;
$$;

create function public.cancel_pr_booking(p_shop uuid,p_booking uuid,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare reason text := btrim(p_reason);
begin
  if not exists(select 1 from public.shop_members where shop_id=p_shop and user_id=auth.uid()
    and role in ('owner','admin','cashier')) then raise insufficient_privilege; end if;
  if reason is null or length(reason) not between 1 and 300 then raise exception 'PR_CANCELLATION_REASON'; end if;
  perform 1 from public.bookings b join public.categories c on (c.shop_id,c.code)=(b.shop_id,b.category_code)
    where b.id=p_booking and b.shop_id=p_shop and c.template='staff' and b.status not in ('cancelled','completed')
    for update of b;
  if not found then raise exception 'INVALID_BOOKING_STATUS'; end if;
  perform reserveflow_private.pr_lock(p_shop);
  update reserveflow_private.pr_rounds set cancellation_reason=reason,
    stopped_at=case when started_at is not null then greatest(clock_timestamp(),started_at) else stopped_at end,
    operator_id=auth.uid() where booking_id=p_booking;
  perform public.change_merchant_table_booking_status(p_shop,p_booking,'cancelled');
  delete from reserveflow_private.line_outbox where kind='pr_round' and payload->>'booking'=p_booking::text
    and delivered_at is null;
  perform reserveflow_private.pr_queue(p_booking,'cancelled');
  update reserveflow_private.line_outbox set payload=payload||jsonb_build_object('reason',reason)
    where kind='pr_round' and payload->>'booking'=p_booking::text and payload->>'event'='cancelled' and delivered_at is null;
end;
$$;

create function public.send_pr_hours_report(p_shop uuid,p_day date,p_group uuid)
returns void language plpgsql security definer set search_path='' as $$
declare target reserveflow_private.line_targets%rowtype; zone text; shop_name text; totals jsonb; batch integer;
begin
  perform reserveflow_private.pr_authorize(p_shop);
  if p_day is null or not isfinite(p_day) then raise invalid_parameter_value; end if;
  select * into target from reserveflow_private.line_targets t where t.id=p_group and t.owner_scope=p_shop::text
    and t.target_type='group' and reserveflow_private.line_target_is_current(t);
  if not found then raise exception 'PR_INVALID_REMINDER_GROUP'; end if;
  select timezone,name into strict zone,shop_name from public.shops where id=p_shop;
  if p_day>((now() at time zone zone)-interval '6 hours')::date then raise invalid_parameter_value; end if;
  select coalesce(jsonb_agg(jsonb_build_object('name',p.name,'hours',x.hours) order by p.name,p.id),'[]'::jsonb)
  into totals from reserveflow_private.pr_people p
  cross join lateral (
    select coalesce(sum(reserveflow_private.pr_credit_hours(r.started_at,r.stopped_at,r.first_multiplier)),0) hours
    from reserveflow_private.pr_resources link
    join public.bookings b on (b.shop_id,b.category_code,b.resource_code)=(link.shop_id,link.category_code,link.resource_code)
    join reserveflow_private.pr_rounds r on r.booking_id=b.id
    where link.person_id=p.id and b.status<>'cancelled' and r.stopped_at is not null
      and ((r.started_at at time zone zone)-interval '6 hours')::date=p_day
  ) x
  where p.shop_id=p_shop and p.reminder_target_id=p_group and (p.retired_at is null or x.hours>0);
  for batch in 0..greatest(0,(jsonb_array_length(totals)-1)/20) loop
    insert into reserveflow_private.line_outbox(kind,target_id,sender_bot_id,payload)
    select 'pr_round',target.id,target.bot_id,jsonb_build_object('event','hours_report','shop',shop_name,'date',p_day,
      'totals',coalesce(jsonb_agg(person order by position),'[]'::jsonb))
    from jsonb_array_elements(totals) with ordinality as rows(person,position)
    where position>batch*20 and position<=(batch+1)*20;
  end loop;
end;
$$;

create function public.list_pr_booking_locations(p_shop uuid,p_day date)
returns jsonb language plpgsql stable security definer set search_path='' as $$
declare zone text;
begin
  if not exists(select 1 from public.shop_members where shop_id=p_shop and user_id=auth.uid()
    and role in ('owner','admin','cashier')) then raise insufficient_privilege; end if;
  select timezone into strict zone from public.shops where id=p_shop;
  return coalesce((select jsonb_agg(jsonb_build_object('id',b.id,'name',r.name,
    'start',to_char(b.starts_at at time zone zone,'HH24:MI')) order by b.starts_at,r.name)
    from public.bookings b join public.categories c on (c.shop_id,c.code)=(b.shop_id,b.category_code)
    join public.resources r on (r.shop_id,r.category_code,r.code)=(b.shop_id,b.category_code,b.resource_code)
    where b.shop_id=p_shop and c.template in ('table','seat','vip') and b.status<>'cancelled'
      and b.starts_at<((p_day+1+time '06:00') at time zone zone)
      and b.ends_at>((p_day+time '06:00') at time zone zone)),'[]');
end;
$$;

create function public.get_pr_booking_photo(p_token uuid)
returns text language sql stable security definer set search_path='' as $$
  select r.display->>'photo'
  from reserveflow_private.booking_passes p join public.bookings b on b.id=p.booking_id
  join public.categories c on (c.shop_id,c.code)=(b.shop_id,b.category_code)
  join public.resources r on (r.shop_id,r.category_code,r.code)=(b.shop_id,b.category_code,b.resource_code)
  where p.view_token=p_token and c.template='staff' and b.status in ('confirmed','checked_in','completed')
    and b.ends_at+interval '30 days'>now();
$$;

revoke all on function public.create_pr_merchant_booking(uuid,jsonb,boolean,boolean,text,uuid,integer),
  public.cancel_pr_booking(uuid,uuid,text),public.send_pr_hours_report(uuid,date,uuid),public.get_pr_booking_photo(uuid),public.list_pr_booking_locations(uuid,date)
from public,anon,authenticated;
grant execute on function public.create_pr_merchant_booking(uuid,jsonb,boolean,boolean,text,uuid,integer),
  public.cancel_pr_booking(uuid,uuid,text),public.send_pr_hours_report(uuid,date,uuid),public.list_pr_booking_locations(uuid,date) to authenticated;
grant execute on function public.get_pr_booking_photo(uuid) to anon,authenticated;

notify pgrst,'reload schema';
commit;
