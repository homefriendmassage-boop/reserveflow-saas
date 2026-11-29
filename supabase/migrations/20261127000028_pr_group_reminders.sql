begin;

create or replace function reserveflow_private.pr_reschedule(p_shop uuid) returns void
language plpgsql set search_path='' as $$
declare item record;
begin
  delete from reserveflow_private.line_outbox q using public.bookings b
  where q.kind='pr_round' and q.delivered_at is null and q.attempts=0
    and q.payload->>'event' in ('near_end','next_queue') and q.payload->>'booking'=b.id::text and b.shop_id=p_shop;
  for item in
    select b.id,r.planned_end,n.id next_id,n.starts_at next_at,coalesce(settings.reminder_minutes,15) minutes,
      settings.admin_target_id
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
        and q.target_id=item.admin_target_id
        and (q.payload->>'end_key')::timestamptz=item.planned_end) then
      perform reserveflow_private.pr_queue(item.id,'near_end',greatest(now(),item.planned_end-make_interval(mins=>item.minutes)),true);
      update reserveflow_private.line_outbox set payload=payload||jsonb_build_object('end_key',item.planned_end)
      where kind='pr_round' and payload->>'booking'=item.id::text and payload->>'event'='near_end' and not (payload?'end_key');
    end if;
    if item.next_id is not null and not exists(select 1 from reserveflow_private.line_outbox q
      where q.kind='pr_round' and q.payload->>'booking'=item.id::text and q.payload->>'event'='next_queue'
        and q.target_id=item.admin_target_id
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
      join reserveflow_private.pr_settings settings on settings.shop_id=b.shop_id
      where settings.admin_target_id=p_target and r.booking_id=(p_payload->>'booking')::uuid and r.stopped_at is null
        and r.planned_end=(p_payload->>'end_key')::timestamptz and r.planned_end>now())
    when 'next_queue' then exists(select 1 from reserveflow_private.pr_rounds r
      join public.bookings n on n.id=(p_payload->>'next_booking')::uuid
      join reserveflow_private.pr_settings settings on settings.shop_id=n.shop_id
      where r.booking_id=(p_payload->>'booking')::uuid and r.stopped_at is null and n.status in ('confirmed','checked_in')
        and settings.admin_target_id=p_target and n.starts_at=(p_payload->>'next_key')::timestamptz)
    else true end;
$$;

-- Rebuild pending reminders using the group's current settings, including rounds already in progress.
do $$
declare shop uuid;
begin
  for shop in select distinct b.shop_id from reserveflow_private.pr_rounds r
    join public.bookings b on b.id=r.booking_id where r.started_at is not null and r.stopped_at is null
  loop
    perform reserveflow_private.pr_lock(shop);
    perform reserveflow_private.pr_reschedule(shop);
  end loop;
end;
$$;

commit;
