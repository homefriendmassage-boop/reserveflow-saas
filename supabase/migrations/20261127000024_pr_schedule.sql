begin;

alter table reserveflow_private.line_targets add column pr_only boolean not null default false;

create or replace function reserveflow_private.line_target_is_current(p_target reserveflow_private.line_targets)
returns boolean language sql stable security definer set search_path='' as $$
  select not p_target.pr_only and (p_target.owner_scope='platform' or exists(
    select 1 from reserveflow_private.shop_line_channels s
    where s.shop_id::text=p_target.owner_scope and s.bot_id=p_target.bot_id));
$$;

create table reserveflow_private.pr_people (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  name text not null check (length(name) between 1 and 100),
  line_target_id uuid references reserveflow_private.line_targets(id) on delete set null,
  unique(shop_id,id)
);

create table reserveflow_private.pr_resources (
  shop_id uuid not null,
  category_code text not null,
  resource_code text not null,
  person_id uuid not null,
  primary key(shop_id,category_code,resource_code),
  foreign key(shop_id,category_code,resource_code) references public.resources(shop_id,category_code,code) on delete cascade,
  foreign key(shop_id,person_id) references reserveflow_private.pr_people(shop_id,id) on delete cascade
);
create index on reserveflow_private.pr_resources(shop_id,person_id);

create table reserveflow_private.pr_rounds (
  booking_id uuid primary key references public.bookings(id) on delete cascade,
  created_by uuid references auth.users(id) on delete set null,
  location_booking_id uuid references public.bookings(id) on delete set null,
  mode text check(mode in ('auto','timed')),
  started_at timestamptz,
  planned_end timestamptz,
  stopped_at timestamptz,
  operator_id uuid references auth.users(id) on delete set null
);

create table reserveflow_private.pr_settings (
  shop_id uuid primary key references public.shops(id) on delete cascade,
  admin_target_id uuid references reserveflow_private.line_targets(id) on delete set null,
  reminder_minutes integer not null default 15 check(reminder_minutes between 1 and 1440),
  auto_color text not null default '#FFAD00' check(auto_color ~ '^#[0-9A-Fa-f]{6}$'),
  timed_color text not null default '#E62C78' check(timed_color ~ '^#[0-9A-Fa-f]{6}$'),
  done_color text not null default '#149F79' check(done_color ~ '^#[0-9A-Fa-f]{6}$')
);

create table reserveflow_private.pr_line_codes (
  code uuid primary key default gen_random_uuid(),
  person_id uuid not null unique references reserveflow_private.pr_people(id) on delete cascade,
  bot_id text not null,
  expires_at timestamptz not null default now()+interval '15 minutes'
);

alter table reserveflow_private.line_outbox drop constraint line_outbox_kind_check;
alter table reserveflow_private.line_outbox add constraint line_outbox_kind_check
  check(kind in ('shop','booking','referral','daily_report','booking_pass','pr_round'));

create index pr_outbox_booking_event on reserveflow_private.line_outbox
  ((payload->>'booking'),(payload->>'event')) where kind='pr_round';

create function reserveflow_private.pr_lock(p_shop uuid) returns void
language sql set search_path='' as $$
  select pg_advisory_xact_lock(hashtextextended('pr-shop:'||p_shop::text,0));
$$;

create function reserveflow_private.pr_authorize(p_shop uuid, p_owner boolean default false) returns void
language plpgsql stable set search_path='' as $$
begin
  if not exists(select 1 from public.shop_members
    where shop_id=p_shop and user_id=auth.uid() and (role='owner' or (not p_owner and role='admin')))
  then raise insufficient_privilege; end if;
end;
$$;

create function reserveflow_private.pr_available(p_shop uuid,p_category text,p_resource text,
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
          and (r.planned_end is null or r.planned_end<=statement_timestamp() or r.planned_end>p_start))
      )
  );
$$;

create function reserveflow_private.pr_booking_guard() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.categories
    where (shop_id,code)=(new.shop_id,new.category_code) and template='staff') then return new; end if;
  perform reserveflow_private.pr_lock(new.shop_id);
  if new.status not in ('cancelled','completed')
    and (tg_op='INSERT' or old.status in ('cancelled','completed') or
      (new.starts_at,new.ends_at,new.category_code,new.resource_code) is distinct from
      (old.starts_at,old.ends_at,old.category_code,old.resource_code))
    and not reserveflow_private.pr_available(new.shop_id,new.category_code,new.resource_code,new.starts_at,new.ends_at,new.id)
  then raise exception 'PR_SLOT_UNAVAILABLE'; end if;
  return new;
end;
$$;
create trigger pr_booking_guard before insert or update of starts_at,ends_at,category_code,resource_code,status on public.bookings
  for each row execute function reserveflow_private.pr_booking_guard();

create function public.pr_available_resources(p_shop_slug text,p_category_code text,p_date date,
  p_hour integer,p_minute integer,p_hours integer)
returns text[] language sql stable security definer set search_path='' as $$
  select coalesce(array_agg(r.code),array[]::text[])
  from public.shops s
  join public.categories c on c.shop_id=s.id and c.code=p_category_code and c.visible and c.template='staff'
  join public.resources r on (r.shop_id,r.category_code)=(s.id,c.code)
  cross join lateral (select (p_date+make_time(p_hour,p_minute,0)) at time zone s.timezone as start_at) x
  where s.slug=p_shop_slug and s.public_booking_enabled and p_hours between 1 and 5
    and not (r.display @> '{"archived":true}')
    and reserveflow_private.pr_available(s.id,c.code,r.code,x.start_at,x.start_at+make_interval(hours=>p_hours),null);
$$;

create function reserveflow_private.pr_queue(p_booking uuid,p_event text,p_due timestamptz default now(),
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
  left join reserveflow_private.pr_settings settings on settings.shop_id=b.shop_id
  join reserveflow_private.line_targets target on
    ((not p_group and target.id=person.line_target_id) or
     (p_group and target.id=settings.admin_target_id and target.target_type='group'))
    and target.owner_scope=b.shop_id::text
  join reserveflow_private.shop_line_channels channel on channel.shop_id=b.shop_id and channel.bot_id=target.bot_id
  where b.id=p_booking;
$$;

create function reserveflow_private.pr_reschedule(p_shop uuid) returns void
language plpgsql set search_path='' as $$
declare item record;
begin
  delete from reserveflow_private.line_outbox q using public.bookings b
  where q.kind='pr_round' and q.delivered_at is null and q.attempts=0
    and q.payload->>'event' in ('near_end','next_queue') and q.payload->>'booking'=b.id::text and b.shop_id=p_shop;
  for item in
    select b.id,r.planned_end,n.id next_id,n.starts_at next_at,coalesce(settings.reminder_minutes,15) minutes
    from reserveflow_private.pr_rounds r join public.bookings b on b.id=r.booking_id
    join reserveflow_private.pr_resources pl on (pl.shop_id,pl.category_code,pl.resource_code)=(b.shop_id,b.category_code,b.resource_code)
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
        and (q.payload->>'end_key')::timestamptz=item.planned_end) then
      perform reserveflow_private.pr_queue(item.id,'near_end',greatest(now(),item.planned_end-make_interval(mins=>item.minutes)));
      update reserveflow_private.line_outbox set payload=payload||jsonb_build_object('end_key',item.planned_end)
      where kind='pr_round' and payload->>'booking'=item.id::text and payload->>'event'='near_end' and not (payload?'end_key');
    end if;
    if item.next_id is not null and not exists(select 1 from reserveflow_private.line_outbox q
      where q.kind='pr_round' and q.payload->>'booking'=item.id::text and q.payload->>'event'='next_queue'
        and q.payload->>'next_booking'=item.next_id::text
        and (q.payload->>'next_key')::timestamptz=item.next_at) then
      perform reserveflow_private.pr_queue(item.id,'next_queue',greatest(now(),item.next_at-make_interval(mins=>item.minutes)),true,item.next_id);
    end if;
  end loop;
end;
$$;

create function reserveflow_private.pr_booking_changed() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.categories where (shop_id,code)=(new.shop_id,new.category_code) and template='staff') then return new; end if;
  perform reserveflow_private.pr_lock(new.shop_id);
  if tg_op='INSERT' then
    insert into reserveflow_private.pr_rounds(booking_id,created_by)
    values(new.id,case when exists(select 1 from public.shop_members
      where shop_id=new.shop_id and user_id=auth.uid() and role in ('owner','admin','cashier','staff')) then auth.uid() end);
  end if;
  if new.status='confirmed' and (tg_op='INSERT' or old.status is distinct from 'confirmed') then
    perform reserveflow_private.pr_queue(new.id,'confirmed');
  end if;
  if (tg_op='INSERT' and new.status='confirmed') or (tg_op='UPDATE' and
    (new.status is distinct from old.status or new.starts_at is distinct from old.starts_at)) then
    perform reserveflow_private.pr_reschedule(new.shop_id);
  end if;
  return new;
end;
$$;
create trigger pr_booking_changed after insert or update of status,starts_at on public.bookings
for each row execute function reserveflow_private.pr_booking_changed();

create function public.save_pr_person(p_shop uuid,p_person uuid,p_name text,p_category text,p_resource text)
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
  elsif not exists(select 1 from reserveflow_private.pr_people where id=person and shop_id=p_shop) then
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

create function public.save_pr_settings(p_shop uuid,p_minutes integer,p_auto text,p_timed text,p_done text,p_group uuid default null)
returns void language plpgsql security definer set search_path='' as $$
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  perform reserveflow_private.pr_lock(p_shop);
  if p_group is not null and not exists(select 1 from reserveflow_private.line_targets t
    where t.id=p_group and t.owner_scope=p_shop::text and t.target_type='group'
      and reserveflow_private.line_target_is_current(t)) then raise invalid_parameter_value; end if;
  insert into reserveflow_private.pr_settings values(p_shop,p_group,p_minutes,p_auto,p_timed,p_done)
  on conflict(shop_id) do update set admin_target_id=excluded.admin_target_id, reminder_minutes=excluded.reminder_minutes,
    auto_color=excluded.auto_color,timed_color=excluded.timed_color,done_color=excluded.done_color;
  perform reserveflow_private.pr_reschedule(p_shop);
end;
$$;

create function public.issue_pr_line_code(p_shop uuid,p_person uuid)
returns uuid language plpgsql security definer set search_path='' as $$
declare result uuid;
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  insert into reserveflow_private.pr_line_codes(person_id,bot_id)
  select p.id,c.bot_id from reserveflow_private.pr_people p join reserveflow_private.shop_line_channels c using(shop_id)
  where p.id=p_person and p.shop_id=p_shop
  on conflict(person_id) do update set code=gen_random_uuid(),bot_id=excluded.bot_id,expires_at=now()+interval '15 minutes'
  returning code into result;
  if result is null then raise exception 'PR_LINE_NOT_CONFIGURED'; end if;
  return result;
end;
$$;

create function public.redeem_pr_line_code(p_code uuid,p_shop uuid,p_bot text,p_user text)
returns void language plpgsql security definer set search_path='' as $$
declare person uuid; v_target uuid;
begin
  if p_user is null or p_user !~ '^U[0-9a-f]{32}$' then return; end if;
  perform reserveflow_private.pr_lock(p_shop);
  delete from reserveflow_private.pr_line_codes c using reserveflow_private.pr_people p,reserveflow_private.shop_line_channels channel
  where c.person_id=p.id and p.shop_id=p_shop and p.shop_id=channel.shop_id
    and c.code=p_code and c.bot_id=p_bot and channel.bot_id=p_bot and c.expires_at>now()
  returning c.person_id into person;
  if person is null then return; end if;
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
  update reserveflow_private.pr_people set line_target_id=v_target where id=person;
  perform reserveflow_private.pr_reschedule(p_shop);
end;
$$;

create function public.update_pr_round(p_shop uuid,p_booking uuid,p_action text,
  p_location uuid default null,p_end timestamptz default null)
returns void language plpgsql security definer set search_path='' as $$
declare b public.bookings%rowtype; r reserveflow_private.pr_rounds%rowtype; instant timestamptz := clock_timestamp();
  person uuid; actor uuid := auth.uid();
begin
  perform reserveflow_private.pr_authorize(p_shop);
  select * into b from public.bookings where id=p_booking and shop_id=p_shop for update;
  if not found then raise no_data_found; end if;
  perform reserveflow_private.pr_lock(p_shop);
  select person_id into person from reserveflow_private.pr_resources
    where (shop_id,category_code,resource_code)=(b.shop_id,b.category_code,b.resource_code);
  if not found then raise exception 'PR_PERSON_NOT_LINKED'; end if;
  select * into strict r from reserveflow_private.pr_rounds where booking_id=b.id for update;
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
  elsif p_action='stop' then
    if r.started_at is null then raise invalid_parameter_value; end if;
    if r.stopped_at is not null then return; end if;
    update reserveflow_private.pr_rounds set stopped_at=instant,operator_id=actor where booking_id=b.id;
    update public.bookings set status='completed' where id=b.id and status in ('confirmed','checked_in');
    perform reserveflow_private.pr_queue(b.id,'done');
  else raise invalid_parameter_value;
  end if;
  perform reserveflow_private.pr_reschedule(p_shop);
end;
$$;

create function public.get_pr_schedule(p_shop uuid,p_day date)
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
    'groups',coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'connected',t.created_at) order by t.created_at,t.id)
      from reserveflow_private.line_targets t where t.owner_scope=p_shop::text and t.target_type='group'
        and reserveflow_private.line_target_is_current(t)),'[]'),
    'settings',coalesce((select to_jsonb(s)-'shop_id' from reserveflow_private.pr_settings s where s.shop_id=p_shop),
      '{"reminder_minutes":15,"auto_color":"#FFAD00","timed_color":"#E62C78","done_color":"#149F79"}'::jsonb),
    'people',coalesce((select jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'linked',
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

create function reserveflow_private.pr_notice_is_current(p_payload jsonb,p_target uuid)
returns boolean language sql stable set search_path='' as $$
  select case p_payload->>'event'
    when 'near_end' then exists(select 1 from reserveflow_private.pr_rounds r
      where r.booking_id=(p_payload->>'booking')::uuid and r.stopped_at is null
        and r.planned_end=(p_payload->>'end_key')::timestamptz and r.planned_end>now())
    when 'next_queue' then exists(select 1 from reserveflow_private.pr_rounds r
      join public.bookings n on n.id=(p_payload->>'next_booking')::uuid
      join reserveflow_private.pr_settings settings on settings.shop_id=n.shop_id
      where r.booking_id=(p_payload->>'booking')::uuid and r.stopped_at is null and n.status in ('confirmed','checked_in')
        and settings.admin_target_id=p_target and n.starts_at=(p_payload->>'next_key')::timestamptz)
    else true end;
$$;

create or replace function public.claim_line_notifications_scoped(p_platform_enabled boolean)
returns table (id uuid,target text,kind text,payload jsonb,lease_id uuid,owner_scope text,access_token text)
language sql security definer set search_path=''
as $$
  with ready as (
    select q.id,coalesce(t.target,p.line_user) target,coalesce(t.owner_scope,b.shop_id::text) scope,
      s.secret_id
    from reserveflow_private.line_outbox q
    left join reserveflow_private.line_targets t on t.id=q.target_id
    left join reserveflow_private.booking_passes p on p.booking_id=q.customer_booking_id
    left join public.bookings b on b.id=p.booking_id
    left join reserveflow_private.shop_line_channels s
      on s.shop_id::text=coalesce(t.owner_scope,b.shop_id::text) and s.bot_id=q.sender_bot_id
    where (
      (t.id is not null and (reserveflow_private.line_target_is_current(t) or (q.kind='pr_round' and s.bot_id=t.bot_id))
        and q.sender_bot_id is not distinct from t.bot_id and (t.owner_scope<>'platform' or p_platform_enabled))
      or (q.kind='booking_pass' and p.line_user is not null and p.line_bot=s.bot_id
        and (
          (q.payload->>'notification_stage'='pending' and b.status in ('pending_confirm','slip_review') and b.ends_at>now())
          or (q.payload->>'notification_stage' is distinct from 'pending'
            and b.status in ('confirmed','checked_in','completed') and b.ends_at+interval '24 hours'>now())
        ))
    ) and (q.kind<>'pr_round' or reserveflow_private.pr_notice_is_current(q.payload,q.target_id))
    and q.delivered_at is null and q.next_at<=now() and q.attempts<8
    order by q.next_at,q.id limit 20 for update of q skip locked
  ), claimed as (
    update reserveflow_private.line_outbox q set attempts=q.attempts+1,
      next_at=now()+interval '5 minutes',lease_id=gen_random_uuid()
    from ready where q.id=ready.id returning q.*,ready.target,ready.scope,ready.secret_id
  )
  select c.id,c.target,c.kind,c.payload,c.lease_id,c.scope,(v.decrypted_secret::jsonb)->>'token'
  from claimed c left join vault.decrypted_secrets v on v.id=c.secret_id;
$$;

revoke all on function public.pr_available_resources(text,text,date,integer,integer,integer),
  public.save_pr_person(uuid,uuid,text,text,text),public.save_pr_settings(uuid,integer,text,text,text,uuid),
  public.issue_pr_line_code(uuid,uuid),public.redeem_pr_line_code(uuid,uuid,text,text),
  public.update_pr_round(uuid,uuid,text,uuid,timestamptz),public.get_pr_schedule(uuid,date)
from public,anon,authenticated;
grant execute on function public.pr_available_resources(text,text,date,integer,integer,integer) to anon,authenticated;
grant execute on function public.save_pr_person(uuid,uuid,text,text,text),public.save_pr_settings(uuid,integer,text,text,text,uuid),
  public.issue_pr_line_code(uuid,uuid),public.update_pr_round(uuid,uuid,text,uuid,timestamptz),public.get_pr_schedule(uuid,date) to authenticated;
grant execute on function public.redeem_pr_line_code(uuid,uuid,text,text) to service_role;

revoke all on function public.claim_line_notifications_scoped(boolean) from public,anon,authenticated;
grant execute on function public.claim_line_notifications_scoped(boolean) to service_role;

notify pgrst,'reload schema';
commit;
