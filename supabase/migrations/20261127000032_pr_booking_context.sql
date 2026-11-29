begin;

alter table reserveflow_private.pr_rounds add column location_resource jsonb;
alter table reserveflow_private.shop_line_customers add column last_chat_at timestamptz;

create function public.note_shop_line_chat(p_shop_id uuid,p_bot text,p_user text,p_at timestamptz)
returns boolean language sql security definer set search_path='' as $$
  insert into reserveflow_private.shop_line_customers(shop_id,bot_id,line_user,last_chat_at)
  select c.shop_id,c.bot_id,p_user,least(coalesce(p_at,now()),now())
  from reserveflow_private.shop_line_channels c where c.shop_id=p_shop_id and c.bot_id=p_bot
    and p_user ~ '^U[0-9a-f]{32}$'
  on conflict(shop_id,bot_id,line_user) do update
    set last_chat_at=greatest(shop_line_customers.last_chat_at,excluded.last_chat_at)
  returning display_name is null;
$$;

create function public.recent_shop_line_customers(p_shop_id uuid)
returns table(line_user text,display_name text,picture_url text)
language plpgsql stable security definer set search_path='' as $$
begin
  if not reserveflow_private.can_read_shop_reports(p_shop_id) then raise insufficient_privilege; end if;
  return query select d.line_user,d.display_name,d.picture_url
  from reserveflow_private.shop_line_customer_directory(p_shop_id) d
  left join reserveflow_private.shop_line_channels channel on channel.shop_id=p_shop_id
  left join reserveflow_private.shop_line_customers c on c.shop_id=p_shop_id and c.bot_id=channel.bot_id
    and c.line_user=d.line_user
  order by c.last_chat_at desc nulls last,d.display_name,d.line_user limit 40;
end;
$$;

revoke all on function public.note_shop_line_chat(uuid,text,text,timestamptz),
  public.recent_shop_line_customers(uuid) from public,anon,authenticated;
grant execute on function public.note_shop_line_chat(uuid,text,text,timestamptz) to service_role;
grant execute on function public.recent_shop_line_customers(uuid) to authenticated;

create or replace function reserveflow_private.pr_booking_changed() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.categories where (shop_id,code)=(new.shop_id,new.category_code) and template='staff') then return new; end if;
  perform reserveflow_private.pr_lock(new.shop_id);
  if tg_op='INSERT' then
    insert into reserveflow_private.pr_rounds(booking_id,created_by,mode,started_at,planned_end,operator_id,location_booking_id,first_multiplier,location_resource)
    select new.id,actor.id,case when new.status='checked_in' then 'timed' end,
      case when new.status='checked_in' then new.starts_at end,
      case when new.status='checked_in' then new.ends_at end,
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
    'location',coalesce(round.location_resource->>'name',room.name,'รอระบุห้อง/โต๊ะ'),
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
        (coalesce(r.started_at,b.starts_at)<day_end and coalesce(r.stopped_at,r.planned_end,
          case when r.started_at is not null then now() else b.ends_at end)>day_start)
        or (r.started_at>=day_start and r.started_at<day_end)
      )),'[]'));
end;
$$;


create or replace function public.create_pr_merchant_booking(p_shop_id uuid,p_request jsonb,p_actual boolean,p_transfer boolean,
  p_line_user text,p_location uuid,p_multiplier integer)
returns uuid language plpgsql security definer set search_path='' as $$
declare booking uuid := (p_request->>'p_request_id')::uuid; result uuid; room jsonb;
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


create or replace function public.cancel_pr_booking(p_shop uuid,p_booking uuid,p_reason text)
returns void language plpgsql security definer set search_path='' as $$
declare reason text := btrim(p_reason); previous text;
begin
  if not exists(select 1 from public.shop_members where shop_id=p_shop and user_id=auth.uid()
    and role in ('owner','admin','cashier')) then raise insufficient_privilege; end if;
  if reason is null or length(reason) not between 1 and 300 then raise exception 'PR_CANCELLATION_REASON'; end if;
  select b.status into previous from public.bookings b join public.categories c on (c.shop_id,c.code)=(b.shop_id,b.category_code)
    where b.id=p_booking and b.shop_id=p_shop and c.template='staff' and b.status<>'cancelled'
    for update of b;
  if not found then raise exception 'INVALID_BOOKING_STATUS'; end if;
  if previous='completed' then
    perform reserveflow_private.pr_authorize(p_shop);
  end if;
  perform reserveflow_private.pr_lock(p_shop);
  update reserveflow_private.pr_rounds set cancellation_reason=reason,
    stopped_at=case when started_at is not null then coalesce(stopped_at,greatest(clock_timestamp(),started_at)) else stopped_at end,
    operator_id=auth.uid() where booking_id=p_booking;
  if previous='completed' then
    update public.bookings set status='cancelled' where id=p_booking and shop_id=p_shop;
  else
    perform public.change_merchant_table_booking_status(p_shop,p_booking,'cancelled');
  end if;
  delete from reserveflow_private.line_outbox where kind='pr_round' and payload->>'booking'=p_booking::text
    and delivered_at is null;
  perform reserveflow_private.pr_queue(p_booking,'cancelled');
  update reserveflow_private.line_outbox set payload=payload||jsonb_build_object('reason',reason)
    where kind='pr_round' and payload->>'booking'=p_booking::text and payload->>'event'='cancelled' and delivered_at is null;
end;
$$;


notify pgrst,'reload schema';
commit;
