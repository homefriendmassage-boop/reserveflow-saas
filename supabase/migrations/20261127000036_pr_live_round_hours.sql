begin;

alter table reserveflow_private.pr_rounds add column if not exists credited_until timestamptz;

create or replace function reserveflow_private.pr_booking_changed() returns trigger
language plpgsql security definer set search_path='' as $$
declare live_auto boolean := current_setting('reserveflow.pr_request',true)=new.id::text;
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
  if r.started_at is null and p_action in ('add_hour','subtract_hour','stop')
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
      where link.person_id=person and other.started_at is not null and other.stopped_at is null) then raise exception 'PR_SLOT_UNAVAILABLE'; end if;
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
    if r.started_at is null then raise invalid_parameter_value; end if;
    if r.stopped_at is not null then return; end if;
    update reserveflow_private.pr_rounds set stopped_at=greatest(instant,r.started_at),credited_until=r.planned_end,operator_id=actor where booking_id=b.id;
    update public.bookings set status='completed' where id=b.id and status in ('confirmed','checked_in');
    perform reserveflow_private.pr_queue(b.id,'done');
  else raise invalid_parameter_value;
  end if;
  perform reserveflow_private.pr_reschedule(p_shop);
end;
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
    'start',day_start,'end',day_end,'live_hours',true,'owner',exists(select 1 from public.shop_members where shop_id=p_shop and user_id=auth.uid() and role='owner'),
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
      'category',b.category_code,'resource',b.resource_code,'multiplier',coalesce(r.first_multiplier,1),'mode',r.mode,'started',r.started_at,'planned',r.planned_end,'stopped',r.stopped_at,'credited',r.credited_until,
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
      when round.mode='timed' then coalesce(settings.timed_color,'#E62C78') end),p_due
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
    select sum(reserveflow_private.pr_credit_hours(pr.started_at,coalesce(pr.credited_until,pr.stopped_at),pr.first_multiplier)) hours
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
    select coalesce(sum(reserveflow_private.pr_credit_hours(r.started_at,coalesce(r.credited_until,r.stopped_at),r.first_multiplier)),0) hours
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

-- Convert open cash rounds created at the counter. Preserve a selected
-- multi-hour duration or a previously extended target.
update reserveflow_private.pr_rounds r
set mode='auto',planned_end=case when r.planned_end>r.started_at+interval '1 hour' then r.planned_end end
from public.bookings b, reserveflow_private.merchant_cash_payments p
where b.id=r.booking_id and p.booking_id=b.id and b.status='checked_in'
  and r.mode='timed' and r.started_at=b.starts_at and r.stopped_at is null;

do $$
declare shop uuid;
begin
  for shop in select distinct b.shop_id from public.bookings b
    join reserveflow_private.pr_rounds r on r.booking_id=b.id
    where r.mode='auto' and r.stopped_at is null
  loop
    perform reserveflow_private.pr_reschedule(shop);
  end loop;
end;
$$;

notify pgrst,'reload schema';

commit;
