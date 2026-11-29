begin;

create or replace function reserveflow_private.pr_queue(p_booking uuid,p_event text,p_due timestamptz default now(),
  p_group boolean default false,p_next uuid default null)
returns void language sql set search_path='' as $$
  insert into reserveflow_private.line_outbox(kind,target_id,sender_bot_id,payload,next_at)
  select 'pr_round',target.id,target.bot_id,jsonb_build_object(
    'booking',b.id,'event',p_event,'next_booking',p_next,'shop',s.name,'person',person.name,'position',nullif(btrim(booked_resource.display->>'position'),''),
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


commit;
