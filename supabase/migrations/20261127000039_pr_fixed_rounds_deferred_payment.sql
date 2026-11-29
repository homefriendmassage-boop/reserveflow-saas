begin;

create or replace function reserveflow_private.pr_available(p_shop uuid,p_category text,p_resource text,
  p_start timestamptz,p_end timestamptz,p_booking uuid)
returns boolean language sql stable set search_path='' as $$
  select not exists (
    select 1 from public.bookings b
    left join reserveflow_private.pr_rounds r on r.booking_id=b.id
    where b.shop_id=p_shop and (
      (b.category_code,b.resource_code)=(p_category,p_resource)
      or exists(select 1 from reserveflow_private.pr_resources wanted
        join reserveflow_private.pr_resources other using(shop_id,person_id)
        where (wanted.shop_id,wanted.category_code,wanted.resource_code)=(p_shop,p_category,p_resource)
          and (other.category_code,other.resource_code)=(b.category_code,b.resource_code))
    ) and b.id is distinct from p_booking and (
        (b.status not in ('cancelled','completed') and b.starts_at<p_end and b.ends_at>p_start)
        or (r.started_at is not null and r.stopped_at is null and r.started_at<p_end
          and (r.planned_end is null or (r.mode='auto' and r.planned_end<=statement_timestamp()) or r.planned_end>p_start))
      )
  );
$$;

create function reserveflow_private.pr_merchant_duration(p_id uuid,p_hours integer)
returns interval language sql stable set search_path='' as $$
  select case when current_setting('reserveflow.pr_request',true)=p_id::text
    then coalesce(make_interval(mins=>nullif(current_setting('reserveflow.pr_duration_minutes',true),'')::integer),
      make_interval(hours=>p_hours))
    else make_interval(hours=>p_hours) end;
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
      or existing.ends_at <> existing.starts_at + reserveflow_private.pr_merchant_duration(p_request_id,duration_hours)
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
    p_request_id, p_shop_id, p_category_code, p_resource_code, start_at, start_at + reserveflow_private.pr_merchant_duration(p_request_id,duration_hours),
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
      or existing.ends_at <> existing.starts_at + reserveflow_private.pr_merchant_duration(p_request_id,duration_hours)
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
    p_request_id, p_shop_id, p_category_code, p_resource_code, start_at, start_at + reserveflow_private.pr_merchant_duration(p_request_id,duration_hours),
    guest_name, normalized_phone, p_guests, p_tickets, total, 'checked_in'
  );
  return p_request_id;
exception when exclusion_violation then
  raise exception using errcode = '23P01', message = 'BOOKING_SLOT_TAKEN';
end;
$$;

create or replace function public.create_pr_merchant_booking(p_shop_id uuid,p_request jsonb,p_actual boolean,p_transfer boolean,
  p_line_user text,p_location uuid,p_multiplier integer)
returns uuid language plpgsql security definer set search_path='' as $$
declare booking uuid := (p_request->>'p_request_id')::uuid; result uuid; room jsonb; minutes integer := (p_request->>'p_pr_duration_minutes')::integer;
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
  if p_request->'p_pr_room' is not null and p_request->'p_pr_room'<>'null'::jsonb then
    if p_location is not null then raise exception 'PR_INVALID_LOCATION'; end if;
    select jsonb_build_object('category',r.category_code,'code',r.code,'name',r.name) into room
    from public.resources r join public.categories c on (c.shop_id,c.code)=(r.shop_id,r.category_code)
    where r.shop_id=p_shop_id and c.template in ('table','seat','vip') and not (r.display @> '{"archived":true}')
      and r.category_code=p_request->'p_pr_room'->>'category' and r.code=p_request->'p_pr_room'->>'code';
    if not found then raise exception 'PR_INVALID_LOCATION'; end if;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('booking-request:'||booking::text,0));
  if exists(select 1 from public.bookings b join reserveflow_private.pr_rounds r on r.booking_id=b.id
    where b.shop_id=p_shop_id and b.id=booking
      and ((r.location_booking_id,r.first_multiplier) is distinct from (p_location,p_multiplier)
        or (r.location_resource-'name') is distinct from (room-'name')))
  then raise exception 'BOOKING_REQUEST_MISMATCH'; end if;
  if minutes is not null and (minutes not between 15 and 300 or minutes%15<>0
    or ceil(minutes/60.0) is distinct from (p_request->>'p_hours')::numeric or p_request->>'p_date' is null)
  then raise exception 'INVALID_PR_END'; end if;
  perform set_config('reserveflow.pr_duration_minutes',coalesce(minutes::text,''),true);
  perform set_config('reserveflow.pr_request',booking::text,true);
  perform set_config('reserveflow.pr_location',coalesce(p_location::text,''),true);
  perform set_config('reserveflow.pr_room',coalesce(room::text,''),true);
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

create or replace function reserveflow_private.pr_booking_changed() returns trigger
language plpgsql security definer set search_path='' as $$
declare live_auto boolean := current_setting('reserveflow.pr_request',true)=new.id::text
  and nullif(current_setting('reserveflow.pr_duration_minutes',true),'') is null;
begin
  if not exists(select 1 from public.categories where (shop_id,code)=(new.shop_id,new.category_code) and template='staff') then return new; end if;
  perform reserveflow_private.pr_lock(new.shop_id);
  if tg_op='INSERT' then
    insert into reserveflow_private.pr_rounds(booking_id,created_by,mode,started_at,planned_end,operator_id,location_booking_id,first_multiplier,location_resource)
    select new.id,actor.id,case when new.status='checked_in' then case when live_auto then 'auto' else 'timed' end end,
      case when new.status='checked_in' then new.starts_at end,
      case when new.status='checked_in' and (not coalesce(live_auto,false) or new.ends_at-new.starts_at>interval '1 hour') then new.ends_at end,
      case when new.status='checked_in' then actor.id end,
      case when current_setting('reserveflow.pr_request',true)=new.id::text
        then nullif(current_setting('reserveflow.pr_location',true),'')::uuid end,
      reserveflow_private.pr_first_multiplier(new.id),
      case when current_setting('reserveflow.pr_request',true)=new.id::text
        then nullif(current_setting('reserveflow.pr_room',true),'')::jsonb end
    from (select case when exists(select 1 from public.shop_members
      where shop_id=new.shop_id and user_id=auth.uid() and role in ('owner','admin','cashier','staff')) then auth.uid() end id) actor;
    if new.status='checked_in' then
      perform reserveflow_private.pr_queue(new.id,'started');
    end if;
  elsif new.status='checked_in' and old.status is distinct from 'checked_in' and exists(
    select 1 from reserveflow_private.counter_booking_payments p where p.booking_id=new.id and p.walk_in
  ) then
    update reserveflow_private.pr_rounds set mode='auto',started_at=new.starts_at,
      planned_end=case when new.ends_at-new.starts_at>interval '1 hour' then new.ends_at end,
      operator_id=auth.uid()
    where booking_id=new.id and started_at is null;
    if found then perform reserveflow_private.pr_queue(new.id,'started'); end if;
  elsif new.status='completed' and old.status is distinct from 'completed' then
    update reserveflow_private.pr_rounds set stopped_at=greatest(clock_timestamp(),started_at),credited_until=planned_end,operator_id=auth.uid()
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

create or replace function public.update_pr_round(p_shop uuid,p_booking uuid,p_action text,
  p_location uuid default null,p_end timestamptz default null)
returns void language plpgsql security definer set search_path='' as $$
declare b public.bookings%rowtype; r reserveflow_private.pr_rounds%rowtype; instant timestamptz := clock_timestamp();
  person uuid; actor uuid := auth.uid(); target_end timestamptz;
begin
  perform reserveflow_private.pr_authorize(p_shop);
  select * into b from public.bookings where id=p_booking and shop_id=p_shop for update;
  if not found then raise no_data_found; end if;
  perform reserveflow_private.pr_lock(p_shop);
  select person_id into person from reserveflow_private.pr_resources
    where (shop_id,category_code,resource_code)=(b.shop_id,b.category_code,b.resource_code);
  if not found then raise exception 'PR_PERSON_NOT_LINKED'; end if;
  select * into strict r from reserveflow_private.pr_rounds where booking_id=b.id for update;
  if r.started_at is null and p_action in ('add_hour','subtract_hour')
    and b.status in ('confirmed','checked_in') and b.starts_at<=instant then
    update reserveflow_private.pr_rounds set mode='timed',started_at=b.starts_at,planned_end=b.ends_at,operator_id=actor
    where booking_id=b.id returning * into r;
  end if;
  if p_action='location' then
    if p_location is not null and not exists(select 1 from public.bookings location join public.categories c
      on (c.shop_id,c.code)=(location.shop_id,location.category_code)
      where location.id=p_location and location.shop_id=p_shop and c.template in ('table','seat','vip')
      and location.status<>'cancelled') then raise invalid_parameter_value; end if;
    update reserveflow_private.pr_rounds set location_booking_id=p_location where booking_id=b.id;
    if r.location_booking_id is distinct from p_location and b.status in ('confirmed','checked_in') then
      perform reserveflow_private.pr_queue(b.id,'location');
    end if;
  elsif p_action in ('auto','timed') then
    if b.status not in ('confirmed','checked_in') or r.started_at is not null then raise invalid_parameter_value; end if;
    if p_action='timed' and (p_end is null or p_end<=instant or not isfinite(p_end)) then raise invalid_parameter_value; end if;
    if exists(select 1 from reserveflow_private.pr_rounds other join public.bookings ob on ob.id=other.booking_id
      join reserveflow_private.pr_resources link on (link.shop_id,link.category_code,link.resource_code)=(ob.shop_id,ob.category_code,ob.resource_code)
      where link.person_id=person and other.started_at is not null and other.stopped_at is null
        and (other.mode='auto' or other.planned_end>instant)) then raise exception 'PR_SLOT_UNAVAILABLE'; end if;
    if not reserveflow_private.pr_available(p_shop,b.category_code,b.resource_code,instant,coalesce(p_end,instant+interval '1 second'),b.id)
    then raise exception 'PR_SLOT_UNAVAILABLE'; end if;
    update reserveflow_private.pr_rounds set mode=p_action,started_at=instant,planned_end=p_end,operator_id=actor where booking_id=b.id;
    perform reserveflow_private.pr_queue(b.id,'started');
  elsif p_action='extend' then
    if r.started_at is null or r.stopped_at is not null or p_end is null or not isfinite(p_end)
      or p_end<=greatest(instant,r.planned_end) then raise invalid_parameter_value; end if;
    if not reserveflow_private.pr_available(p_shop,b.category_code,b.resource_code,greatest(instant,r.planned_end),p_end,b.id)
    then raise exception 'PR_SLOT_UNAVAILABLE'; end if;
    update reserveflow_private.pr_rounds set planned_end=p_end,operator_id=actor where booking_id=b.id;
    perform reserveflow_private.pr_queue(b.id,'extended');
  elsif p_action in ('add_hour','subtract_hour') then
    if r.started_at is null or r.stopped_at is not null or b.status not in ('confirmed','checked_in')
      then raise invalid_parameter_value; end if;
    target_end := coalesce(r.planned_end,r.started_at + greatest(1,
      ceil(extract(epoch from (instant-r.started_at))/3600)::integer)*interval '1 hour')
      + case when p_action='add_hour' then interval '1 hour' else interval '-1 hour' end;
    if target_end < r.started_at+interval '1 hour' then raise exception 'PR_MINIMUM_HOUR'; end if;
    if p_action='add_hour' and not reserveflow_private.pr_available(p_shop,b.category_code,b.resource_code,
      target_end-interval '1 hour',target_end,b.id) then raise exception 'PR_SLOT_UNAVAILABLE'; end if;
    update reserveflow_private.pr_rounds set planned_end=target_end,operator_id=actor where booking_id=b.id;
    perform reserveflow_private.pr_queue(b.id,'extended');
  elsif p_action='stop' then
    if r.stopped_at is not null then return; end if;
    if r.mode is distinct from 'auto' then raise exception 'PR_FIXED_ROUND'; end if;
    if r.started_at is null then raise invalid_parameter_value; end if;
    update reserveflow_private.pr_rounds set stopped_at=greatest(instant,r.started_at),credited_until=r.planned_end,operator_id=actor where booking_id=b.id;
    update public.bookings set status='completed' where id=b.id and status in ('confirmed','checked_in');
    perform reserveflow_private.pr_queue(b.id,'done');
  else raise invalid_parameter_value;
  end if;
  perform reserveflow_private.pr_reschedule(p_shop);
end;
$$;

create table reserveflow_private.merchant_deferred_payments (
  booking_id uuid primary key references public.bookings(id) on delete cascade,
  recorded_at timestamptz not null default now(),
  recorded_by uuid references auth.users(id) on delete set null
);

create or replace function public.create_merchant_cash_booking(
  p_shop_id uuid,p_request jsonb,p_actual boolean,p_line_user text default null
)
returns uuid language plpgsql security definer set search_path=''
as $$
declare
  request record;
  booking_id_value uuid;
  received_amount numeric;
  deferred boolean := coalesce((p_request->>'p_pay_later')::boolean,false);
begin
  if not exists(select 1 from public.shop_members where shop_id=p_shop_id and user_id=auth.uid()
    and role in ('owner','admin','cashier','staff')) then raise insufficient_privilege; end if;
  select * into request from jsonb_to_record(p_request) as fields(
    p_request_id uuid,p_category_code text,p_resource_code text,p_date date,p_hour integer,p_minute integer,
    p_guests integer,p_hours integer,p_tickets integer,p_name text,p_phone text);
  if request.p_request_id is null or p_actual is null then raise invalid_parameter_value; end if;

  perform pg_advisory_xact_lock(hashtextextended('booking-request:'||request.p_request_id::text,0));
  if exists(select 1 from public.bookings where id=request.p_request_id)
    and not (case when deferred then exists(select 1 from reserveflow_private.merchant_deferred_payments where booking_id=request.p_request_id)
      else exists(select 1 from reserveflow_private.merchant_cash_payments where booking_id=request.p_request_id) end) then
    raise exception using errcode='22023',message='BOOKING_REQUEST_MISMATCH';
  end if;

  if p_line_user is not null then
    booking_id_value := public.create_merchant_booking_for_line(p_shop_id,p_request,p_line_user,p_actual);
  elsif p_actual then
    booking_id_value := public.create_merchant_actual_booking(p_shop_id,request.p_request_id,
      request.p_category_code,request.p_resource_code,request.p_date,request.p_hour,request.p_minute,
      request.p_guests,request.p_hours,request.p_tickets,request.p_name,request.p_phone);
  else
    booking_id_value := public.create_merchant_booking(p_shop_id,request.p_request_id,
      request.p_category_code,request.p_resource_code,request.p_date,request.p_hour,request.p_minute,
      request.p_guests,request.p_hours,request.p_tickets,request.p_name,request.p_phone);
  end if;

  select amount into strict received_amount from public.bookings where id=booking_id_value and shop_id=p_shop_id;
  if p_request->>'p_expected_amount' is not null
    and received_amount is distinct from (p_request->>'p_expected_amount')::numeric then
    raise exception using errcode='22023',message='BOOKING_PRICE_CHANGED';
  end if;
  if deferred then
    insert into reserveflow_private.merchant_deferred_payments(booking_id,recorded_by)
      values(booking_id_value,auth.uid()) on conflict(booking_id) do nothing;
  else
    insert into reserveflow_private.merchant_cash_payments(booking_id,amount,received_by)
      values(booking_id_value,received_amount,auth.uid()) on conflict(booking_id) do nothing;
  end if;
  return booking_id_value;
end;
$$;

create function public.merchant_deferred_booking_ids(p_shop_id uuid)
returns uuid[] language sql stable security definer set search_path=''
as $$
  select coalesce(array_agg(b.id),'{}'::uuid[])
  from reserveflow_private.merchant_deferred_payments p join public.bookings b on b.id=p.booking_id
  join public.shop_members m on m.shop_id=b.shop_id and m.user_id=auth.uid()
  where b.shop_id=p_shop_id and b.status<>'cancelled';
$$;
revoke all on function public.merchant_deferred_booking_ids(uuid) from public,anon,authenticated;
grant execute on function public.merchant_deferred_booking_ids(uuid) to authenticated;

create function reserveflow_private.pr_effective_credit_end(p_mode text,p_status text,p_planned timestamptz,p_booking_end timestamptz,
  p_stopped timestamptz,p_credited timestamptz)
returns timestamptz language sql stable set search_path='' as $$
  select coalesce(p_credited,p_stopped,case when p_mode is distinct from 'auto'
    and p_status in ('confirmed','checked_in','completed')
    and coalesce(p_planned,p_booking_end)<=statement_timestamp()
    then coalesce(p_planned,p_booking_end) end);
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
    'start',day_start,'end',day_end,'live_hours',true,'fixed_rounds',true,'owner',exists(select 1 from public.shop_members where shop_id=p_shop and user_id=auth.uid() and role='owner'),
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
      'category',b.category_code,'resource',b.resource_code,'multiplier',coalesce(r.first_multiplier,1),'mode',r.mode,'started',r.started_at,'planned',r.planned_end,'stopped',r.stopped_at,'credited',reserveflow_private.pr_effective_credit_end(r.mode,b.status,r.planned_end,b.ends_at,r.stopped_at,r.credited_until),
      'location_id',r.location_booking_id,'location',coalesce(r.location_resource->>'name',room.name),'cancellation_reason',r.cancellation_reason,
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
        (coalesce(r.started_at,b.starts_at)<day_end and coalesce(r.credited_until,r.stopped_at,case when r.mode<>'auto' then r.planned_end end,
          case when r.started_at is not null then now() else b.ends_at end)>day_start)
        or (r.started_at>=day_start and r.started_at<day_end)
      )),'[]'));
end;
$$;

create or replace function reserveflow_private.pr_queue(p_booking uuid,p_event text,p_due timestamptz default now(),
  p_group boolean default false,p_next uuid default null)
returns void language sql set search_path='' as $$
  insert into reserveflow_private.line_outbox(kind,target_id,sender_bot_id,payload,next_at)
  select 'pr_round',target.id,target.bot_id,jsonb_build_object(
    'booking',b.id,'event',p_event,'next_booking',p_next,'shop',s.name,'person',person.name,'position',nullif(btrim(booked_resource.display->>'position'),''),
    'location',coalesce(round.location_resource->>'name',room.name,'รอระบุห้อง/โต๊ะ'),
    'start',to_char(coalesce(round.started_at,b.starts_at) at time zone s.timezone,'DD/MM HH24:MI'),
    'end',coalesce(to_char((case when p_event='confirmed' then b.ends_at
      else coalesce(round.credited_until,round.stopped_at,round.planned_end) end) at time zone s.timezone,'DD/MM HH24:MI'),'รอแอดมินกดจบ'),
    'next_start',to_char(n.starts_at at time zone s.timezone,'DD/MM HH24:MI'),'next_key',n.starts_at,
    'operator',coalesce(actor.display_name,round.operator_id::text,''),
    'creator',coalesce(creator.display_name,round.created_by::text,case when b.booking_channel='online' then 'จองออนไลน์' else '' end),
    'round_hours',reserveflow_private.pr_credit_hours(round.started_at,coalesce(round.credited_until,round.stopped_at),round.first_multiplier),
    'day_hours',coalesce(total.hours,0),'mode',round.mode,
    'accent',case when p_event='done' then coalesce(settings.done_color,'#149F79')
      when round.mode='auto' then coalesce(settings.auto_color,'#FFAD00')
      when round.mode='timed' or p_event='confirmed' then coalesce(settings.done_color,'#149F79') end),p_due
  from public.bookings b join public.shops s on s.id=b.shop_id
  join reserveflow_private.pr_resources link on (link.shop_id,link.category_code,link.resource_code)=(b.shop_id,b.category_code,b.resource_code)
  join reserveflow_private.pr_people person on person.id=link.person_id
  join public.resources booked_resource
    on (booked_resource.shop_id,booked_resource.category_code,booked_resource.code)=(b.shop_id,b.category_code,b.resource_code)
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
    select sum(reserveflow_private.pr_credit_hours(coalesce(pr.started_at,pb.starts_at),reserveflow_private.pr_effective_credit_end(pr.mode,pb.status,pr.planned_end,pb.ends_at,pr.stopped_at,pr.credited_until),pr.first_multiplier)) hours
    from reserveflow_private.pr_rounds pr join public.bookings pb on pb.id=pr.booking_id
    join reserveflow_private.pr_resources pl on (pl.shop_id,pl.category_code,pl.resource_code)=(pb.shop_id,pb.category_code,pb.resource_code)
    where pl.person_id=person.id and pb.status<>'cancelled'
      and ((coalesce(pr.started_at,pb.starts_at) at time zone s.timezone)-interval '6 hours')::date =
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

create or replace function public.send_pr_hours_report(p_shop uuid,p_day date,p_group uuid)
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
    select coalesce(sum(reserveflow_private.pr_credit_hours(coalesce(r.started_at,b.starts_at),reserveflow_private.pr_effective_credit_end(r.mode,b.status,r.planned_end,b.ends_at,r.stopped_at,r.credited_until),r.first_multiplier)),0) hours
    from reserveflow_private.pr_resources link
    join public.bookings b on (b.shop_id,b.category_code,b.resource_code)=(link.shop_id,link.category_code,link.resource_code)
    join reserveflow_private.pr_rounds r on r.booking_id=b.id
    where link.person_id=p.id and b.status<>'cancelled'
      and ((coalesce(r.started_at,b.starts_at) at time zone zone)-interval '6 hours')::date=p_day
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

notify pgrst,'reload schema';

commit;
