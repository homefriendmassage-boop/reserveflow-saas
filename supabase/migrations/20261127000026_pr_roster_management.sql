begin;

alter table reserveflow_private.pr_people add column retired_at timestamptz;
alter table reserveflow_private.line_targets add column pr_label text check(length(pr_label) between 1 and 80);

create function public.rename_pr_line_group(p_shop uuid,p_group uuid,p_name text)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  update reserveflow_private.line_targets t set pr_label=nullif(btrim(p_name),'')
  where t.id=p_group and t.owner_scope=p_shop::text and t.target_type='group'
    and reserveflow_private.line_target_is_current(t);
  if not found then raise no_data_found; end if;
end;
$$;

create function public.remove_pr_person_link(p_shop uuid,p_person uuid,p_retire boolean default false)
returns void language plpgsql security definer set search_path='' as $$
declare target uuid;
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  if p_retire then
    perform 1 from public.resources r join reserveflow_private.pr_resources link
      on (link.shop_id,link.category_code,link.resource_code)=(r.shop_id,r.category_code,r.code)
      where link.shop_id=p_shop and link.person_id=p_person for update of r;
  end if;
  perform reserveflow_private.pr_lock(p_shop);
  select line_target_id into target from reserveflow_private.pr_people where shop_id=p_shop and id=p_person;
  if not found then raise no_data_found; end if;
  if p_retire then
    if exists(select 1 from reserveflow_private.pr_resources link
      join public.bookings b on (link.shop_id,link.category_code,link.resource_code)=(b.shop_id,b.category_code,b.resource_code)
      left join reserveflow_private.pr_rounds r on r.booking_id=b.id
      where link.shop_id=p_shop and link.person_id=p_person and
        (r.started_at is not null and r.stopped_at is null
          or b.status not in ('completed','cancelled') and b.ends_at>now()))
    then raise exception 'PR_HAS_OPEN_BOOKINGS'; end if;
    update public.resources r set display=r.display||'{"archived":true}'::jsonb
    from reserveflow_private.pr_resources link
    where (link.shop_id,link.category_code,link.resource_code)=(r.shop_id,r.category_code,r.code)
      and link.shop_id=p_shop and link.person_id=p_person;
  end if;
  delete from reserveflow_private.pr_line_codes where person_id=p_person;
  delete from reserveflow_private.line_outbox q
    where q.kind='pr_round' and q.target_id=target and q.delivered_at is null;
  update reserveflow_private.pr_people set line_target_id=null,
    retired_at=case when p_retire then coalesce(retired_at,now()) else retired_at end
    where id=p_person and shop_id=p_shop;
end;
$$;

create or replace function reserveflow_private.pr_booking_guard() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.categories
    where (shop_id,code)=(new.shop_id,new.category_code) and template='staff') then return new; end if;
  perform reserveflow_private.pr_lock(new.shop_id);
  if new.status not in ('cancelled','completed')
    and (tg_op='INSERT' or old.status in ('cancelled','completed') or
      (new.starts_at,new.ends_at,new.category_code,new.resource_code) is distinct from
      (old.starts_at,old.ends_at,old.category_code,old.resource_code))
    and (exists(select 1 from reserveflow_private.pr_resources link
      join reserveflow_private.pr_people p on p.id=link.person_id
      where (link.shop_id,link.category_code,link.resource_code)=(new.shop_id,new.category_code,new.resource_code)
        and p.retired_at is not null)
      or not reserveflow_private.pr_available(new.shop_id,new.category_code,new.resource_code,new.starts_at,new.ends_at,new.id))
  then raise exception 'PR_SLOT_UNAVAILABLE'; end if;
  return new;
end;
$$;
create or replace function public.save_pr_person(p_shop uuid,p_person uuid,p_name text,p_category text,p_resource text)
returns uuid language plpgsql security definer set search_path='' as $$
declare person uuid := p_person;
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  perform reserveflow_private.pr_lock(p_shop);
  if not exists(select 1 from public.resources r join public.categories c on (c.shop_id,c.code)=(r.shop_id,r.category_code)
    where (r.shop_id,r.category_code,r.code)=(p_shop,p_category,p_resource) and c.template='staff')
  then raise invalid_parameter_value; end if;
  if person is null then
    insert into reserveflow_private.pr_people(shop_id,name) values(p_shop,btrim(p_name)) returning id into person;
  elsif not exists(select 1 from reserveflow_private.pr_people where id=person and shop_id=p_shop and retired_at is null) then
    raise insufficient_privilege;
  end if;
  if exists(select 1 from reserveflow_private.pr_resources
    where (shop_id,category_code,resource_code)=(p_shop,p_category,p_resource) and person_id<>person)
  then raise exception 'PR_RESOURCE_ALREADY_LINKED'; end if;
  insert into reserveflow_private.pr_resources values(p_shop,p_category,p_resource,person) on conflict do nothing;
  if exists(select 1 from public.bookings b where (b.shop_id,b.category_code,b.resource_code)=(p_shop,p_category,p_resource)
    and b.status not in ('completed','cancelled') and b.ends_at>now() and not
    reserveflow_private.pr_available(p_shop,p_category,p_resource,b.starts_at,b.ends_at,b.id))
  then raise exception 'PR_SLOT_UNAVAILABLE'; end if;
  insert into reserveflow_private.pr_rounds(booking_id)
  select id from public.bookings where (shop_id,category_code,resource_code)=(p_shop,p_category,p_resource)
  on conflict do nothing;
  return person;
end;
$$;

create or replace function public.issue_pr_line_code(p_shop uuid,p_person uuid)
returns uuid language plpgsql security definer set search_path='' as $$
declare result uuid;
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  insert into reserveflow_private.pr_line_codes(person_id,bot_id)
  select p.id,c.bot_id from reserveflow_private.pr_people p join reserveflow_private.shop_line_channels c using(shop_id)
  where p.id=p_person and p.shop_id=p_shop and p.retired_at is null
  on conflict(person_id) do update set code=gen_random_uuid(),bot_id=excluded.bot_id,expires_at=now()+interval '15 minutes'
  returning code into result;
  if result is null then raise exception 'PR_LINE_NOT_CONFIGURED'; end if;
  return result;
end;
$$;

create or replace function reserveflow_private.bind_pr_line_target(p_shop uuid,person uuid,p_bot text,p_user text)
returns void language plpgsql set search_path='' as $$
declare v_target uuid;
begin
  if not exists(select 1 from reserveflow_private.pr_people where id=person and shop_id=p_shop and retired_at is null)
  then raise no_data_found; end if;
  insert into reserveflow_private.line_targets(owner_scope,target,target_type,bot_id,pr_only)
  values(p_shop::text,p_user,'user',p_bot,true)
  on conflict(owner_scope,target) do update set bot_id=excluded.bot_id
  returning id into v_target;
  if exists(select 1 from reserveflow_private.pr_people where shop_id=p_shop and line_target_id=v_target and id<>person)
  then raise exception 'PR_LINE_ALREADY_LINKED'; end if;
  delete from reserveflow_private.line_outbox q using public.bookings b,reserveflow_private.pr_resources r
  where q.kind='pr_round' and q.delivered_at is null and q.target_id is distinct from v_target
    and q.payload->>'event'<>'next_queue' and q.payload->>'booking'=b.id::text
    and (r.shop_id,r.category_code,r.resource_code)=(b.shop_id,b.category_code,b.resource_code) and r.person_id=person;
  delete from reserveflow_private.line_outbox q
    where q.kind='pr_round' and q.delivered_at is null and q.target_id is distinct from v_target
      and q.payload->>'event'='test' and q.payload->>'person_id'=person::text;
  update reserveflow_private.pr_people set line_target_id=v_target where id=person;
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
    'start',day_start,'end',day_end,'owner',exists(select 1 from public.shop_members where shop_id=p_shop and user_id=auth.uid() and role='owner'),
    'group_ready',exists(select 1 from reserveflow_private.pr_settings settings
      join reserveflow_private.line_targets t on t.id=settings.admin_target_id
      where settings.shop_id=p_shop and reserveflow_private.line_target_is_current(t)),
    'groups',coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'connected',t.created_at,'name',t.pr_label) order by t.created_at,t.id)
      from reserveflow_private.line_targets t where t.owner_scope=p_shop::text and t.target_type='group'
        and reserveflow_private.line_target_is_current(t)),'[]'),
    'settings',coalesce((select to_jsonb(s)-'shop_id' from reserveflow_private.pr_settings s where s.shop_id=p_shop),
      '{"reminder_minutes":15,"auto_color":"#FFAD00","timed_color":"#E62C78","done_color":"#149F79"}'::jsonb),
    'people',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'retired',p.retired_at is not null,'has_link',p.line_target_id is not null,'linked',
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

revoke all on function public.rename_pr_line_group(uuid,uuid,text),public.remove_pr_person_link(uuid,uuid,boolean) from public,anon,authenticated;
grant execute on function public.rename_pr_line_group(uuid,uuid,text),public.remove_pr_person_link(uuid,uuid,boolean) to authenticated;

notify pgrst,'reload schema';
commit;
