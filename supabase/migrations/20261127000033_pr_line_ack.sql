begin;

alter table reserveflow_private.pr_rounds add column acknowledged_at timestamptz;

create function public.acknowledge_pr_booking(p_shop uuid,p_bot text,p_user text,p_booking uuid)
returns text language plpgsql security definer set search_path='' as $$
declare booking_status text; acknowledged timestamptz;
begin
  select b.status,r.acknowledged_at into booking_status,acknowledged
  from public.bookings b
  join reserveflow_private.pr_rounds r on r.booking_id=b.id
  join reserveflow_private.pr_resources resource
    on (resource.shop_id,resource.category_code,resource.resource_code)=(b.shop_id,b.category_code,b.resource_code)
  join reserveflow_private.pr_people person on person.id=resource.person_id and person.retired_at is null
  join reserveflow_private.line_targets target on target.id=person.line_target_id
  join reserveflow_private.shop_line_channels channel on channel.shop_id=b.shop_id and channel.bot_id=p_bot
  where b.shop_id=p_shop and b.id=p_booking and target.owner_scope=p_shop::text
    and target.target_type='user' and target.target=p_user and target.bot_id=p_bot
  for update of b,r,person;
  if not found or booking_status='cancelled' then return 'unavailable'; end if;
  if acknowledged is not null then return 'already'; end if;
  if booking_status not in ('confirmed','checked_in') then return 'unavailable'; end if;
  update reserveflow_private.pr_rounds set acknowledged_at=now() where booking_id=p_booking;
  return 'acknowledged';
end;
$$;

revoke all on function public.acknowledge_pr_booking(uuid,text,text,uuid) from public,anon,authenticated;
grant execute on function public.acknowledge_pr_booking(uuid,text,text,uuid) to service_role;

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
    'resources',coalesce((select jsonb_agg(jsonb_build_object('category',c.code,'code',r.code,'name',r.name,'label',c.name,'person',link.person_id,'position',nullif(r.display->>'position',''))
      order by c.sort_order,c.code,r.name,r.code) from public.resources r join public.categories c on (c.shop_id,c.code)=(r.shop_id,r.category_code)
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
      'location_id',r.location_booking_id,'location',coalesce(r.location_resource->>'name',room.name),'cancellation_reason',r.cancellation_reason,'acknowledged_at',r.acknowledged_at,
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



notify pgrst,'reload schema';
commit;
