begin;

alter table reserveflow_private.pr_people
  add column reminder_target_id uuid references reserveflow_private.line_targets(id) on delete set null;

create function reserveflow_private.enroll_pr_resource(p_shop uuid,p_category text,p_resource text,p_name text)
returns uuid language plpgsql set search_path='' as $$
declare person uuid;
begin
  perform reserveflow_private.pr_lock(p_shop);
  select person_id into person from reserveflow_private.pr_resources
    where (shop_id,category_code,resource_code)=(p_shop,p_category,p_resource);
  if found then
    update reserveflow_private.pr_people p set name=p_name where p.id=person and p.name is distinct from p_name
      and (select count(*) from reserveflow_private.pr_resources where person_id=person)=1;
    return person;
  end if;
  insert into reserveflow_private.pr_people(shop_id,name) values(p_shop,p_name) returning id into person;
  insert into reserveflow_private.pr_resources values(p_shop,p_category,p_resource,person);
  insert into reserveflow_private.pr_rounds(booking_id)
    select id from public.bookings where (shop_id,category_code,resource_code)=(p_shop,p_category,p_resource)
    on conflict do nothing;
  return person;
end;
$$;

create function reserveflow_private.pr_resource_enroll_trigger()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if not (new.display @> '{"archived":true}') and exists(select 1 from public.categories c
    where (c.shop_id,c.code)=(new.shop_id,new.category_code) and c.template='staff') then
    perform reserveflow_private.enroll_pr_resource(new.shop_id,new.category_code,new.code,new.name);
  end if;
  return new;
end;
$$;
create trigger pr_resource_enroll after insert or update of name,display on public.resources
for each row execute function reserveflow_private.pr_resource_enroll_trigger();

create or replace function public.save_pr_person(p_shop uuid,p_person uuid,p_name text,p_category text,p_resource text)
returns uuid language plpgsql security definer set search_path='' as $$
declare resource_name text;
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  select r.name into strict resource_name from public.resources r
  join public.categories c on (c.shop_id,c.code)=(r.shop_id,r.category_code)
  where (r.shop_id,r.category_code,r.code)=(p_shop,p_category,p_resource)
    and c.template='staff' and not (r.display @> '{"archived":true}');
  if p_person is not null and not exists(select 1 from reserveflow_private.pr_resources
    where (shop_id,category_code,resource_code,person_id)=(p_shop,p_category,p_resource,p_person))
  then raise exception 'PR_RESOURCE_ALREADY_LINKED'; end if;
  return reserveflow_private.enroll_pr_resource(p_shop,p_category,p_resource,resource_name);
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
    'round_minutes',floor(extract(epoch from round.stopped_at-round.started_at)/60),
    'day_minutes',coalesce(total.minutes,0)),p_due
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
    select floor(sum(extract(epoch from pr.stopped_at-pr.started_at))/60) minutes
    from reserveflow_private.pr_rounds pr join public.bookings pb on pb.id=pr.booking_id
    join reserveflow_private.pr_resources pl on (pl.shop_id,pl.category_code,pl.resource_code)=(pb.shop_id,pb.category_code,pb.resource_code)
    where pl.person_id=person.id and pr.stopped_at is not null
      and ((pr.started_at at time zone s.timezone)-interval '6 hours')::date =
          ((round.started_at at time zone s.timezone)-interval '6 hours')::date
  ) total on true
  join reserveflow_private.line_targets target on
    ((not p_group and target.id=person.line_target_id) or
     (p_group and target.id=person.reminder_target_id and target.target_type='group'))
    and target.owner_scope=b.shop_id::text
  join reserveflow_private.shop_line_channels channel on channel.shop_id=b.shop_id and channel.bot_id=target.bot_id
  where b.id=p_booking;
$$;

create or replace function reserveflow_private.pr_reschedule(p_shop uuid) returns void
language plpgsql set search_path='' as $$
declare item record;
begin
  delete from reserveflow_private.line_outbox q using public.bookings b
  where q.kind='pr_round' and q.delivered_at is null and q.attempts=0
    and q.payload->>'event' in ('near_end','next_queue') and q.payload->>'booking'=b.id::text and b.shop_id=p_shop;
  for item in
    select b.id,r.planned_end,n.id next_id,n.starts_at next_at,coalesce(settings.reminder_minutes,15) minutes,
      person.reminder_target_id
    from reserveflow_private.pr_rounds r join public.bookings b on b.id=r.booking_id
    join reserveflow_private.pr_resources pl on (pl.shop_id,pl.category_code,pl.resource_code)=(b.shop_id,b.category_code,b.resource_code)
    join reserveflow_private.pr_people person on person.id=pl.person_id
    left join reserveflow_private.pr_settings settings on settings.shop_id=b.shop_id
    left join lateral (
      select candidate.id,candidate.starts_at from public.bookings candidate
      join reserveflow_private.pr_resources link on (link.shop_id,link.category_code,link.resource_code)=
        (candidate.shop_id,candidate.category_code,candidate.resource_code)
      where link.person_id=pl.person_id and candidate.id<>b.id and candidate.status in ('confirmed','checked_in')
        and candidate.starts_at>=r.started_at
      order by candidate.starts_at,candidate.id limit 1
    ) n on true
    where b.shop_id=p_shop and r.started_at is not null and r.stopped_at is null
  loop
    if item.planned_end>now() and not exists(select 1 from reserveflow_private.line_outbox q
      where q.kind='pr_round' and q.payload->>'booking'=item.id::text and q.payload->>'event'='near_end'
        and q.target_id=item.reminder_target_id
        and (q.payload->>'end_key')::timestamptz=item.planned_end) then
      perform reserveflow_private.pr_queue(item.id,'near_end',greatest(now(),item.planned_end-make_interval(mins=>item.minutes)),true);
      update reserveflow_private.line_outbox set payload=payload||jsonb_build_object('end_key',item.planned_end)
      where kind='pr_round' and payload->>'booking'=item.id::text and payload->>'event'='near_end' and not (payload?'end_key');
    end if;
    if item.next_id is not null and not exists(select 1 from reserveflow_private.line_outbox q
      where q.kind='pr_round' and q.payload->>'booking'=item.id::text and q.payload->>'event'='next_queue'
        and q.target_id=item.reminder_target_id
        and q.payload->>'next_booking'=item.next_id::text
        and (q.payload->>'next_key')::timestamptz=item.next_at) then
      perform reserveflow_private.pr_queue(item.id,'next_queue',greatest(now(),item.next_at-make_interval(mins=>item.minutes)),true,item.next_id);
    end if;
  end loop;
end;
$$;

create or replace function reserveflow_private.pr_notice_is_current(p_payload jsonb,p_target uuid)
returns boolean language sql stable set search_path='' as $$
  select case p_payload->>'event'
    when 'near_end' then exists(select 1 from reserveflow_private.pr_rounds r
      join public.bookings b on b.id=r.booking_id
      join reserveflow_private.pr_resources link on (link.shop_id,link.category_code,link.resource_code)=(b.shop_id,b.category_code,b.resource_code)
      join reserveflow_private.pr_people person on person.id=link.person_id
      where person.reminder_target_id=p_target and r.booking_id=(p_payload->>'booking')::uuid and r.stopped_at is null
        and r.planned_end=(p_payload->>'end_key')::timestamptz and r.planned_end>now())
    when 'next_queue' then exists(select 1 from reserveflow_private.pr_rounds r
      join public.bookings n on n.id=(p_payload->>'next_booking')::uuid
      join public.bookings b on b.id=r.booking_id
      join reserveflow_private.pr_resources link on (link.shop_id,link.category_code,link.resource_code)=(b.shop_id,b.category_code,b.resource_code)
      join reserveflow_private.pr_people person on person.id=link.person_id
      where r.booking_id=(p_payload->>'booking')::uuid and r.stopped_at is null and n.status in ('confirmed','checked_in')
        and person.reminder_target_id=p_target and n.starts_at=(p_payload->>'next_key')::timestamptz)
    else true end;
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
      'mode',r.mode,'started',r.started_at,'planned',r.planned_end,'stopped',r.stopped_at,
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

create function public.save_pr_person_reminder_group(p_shop uuid,p_person uuid,p_group uuid)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  perform reserveflow_private.pr_lock(p_shop);
  if p_group is not null and not exists(select 1 from reserveflow_private.line_targets t
    where t.id=p_group and t.owner_scope=p_shop::text and t.target_type='group'
      and reserveflow_private.line_target_is_current(t))
  then raise exception 'PR_INVALID_REMINDER_GROUP'; end if;
  update reserveflow_private.pr_people set reminder_target_id=p_group
    where shop_id=p_shop and id=p_person and retired_at is null;
  if not found then raise no_data_found; end if;
  perform reserveflow_private.pr_reschedule(p_shop);
end;
$$;

revoke all on function public.save_pr_person_reminder_group(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function public.save_pr_person_reminder_group(uuid,uuid,uuid) to authenticated;

-- Give existing staff listings a row in the shared schedule without touching their prices or bookings.
do $$
declare item record; shop uuid;
begin
  for item in select r.* from public.resources r join public.categories c
    on (c.shop_id,c.code)=(r.shop_id,r.category_code)
    where c.template='staff' and not (r.display @> '{"archived":true}')
      and not exists(select 1 from reserveflow_private.pr_resources link
        where (link.shop_id,link.category_code,link.resource_code)=(r.shop_id,r.category_code,r.code))
    order by r.shop_id,r.category_code,r.code
  loop
    perform reserveflow_private.enroll_pr_resource(item.shop_id,item.category_code,item.code,item.name);
  end loop;

  -- Do not carry the shared group over, as its membership may not match each employee.
  for shop in select s.id from public.shops s where exists(select 1 from reserveflow_private.pr_people p where p.shop_id=s.id)
  loop
    perform reserveflow_private.pr_lock(shop);
    perform reserveflow_private.pr_reschedule(shop);
  end loop;
end;
$$;

notify pgrst,'reload schema';
commit;
