begin;

create or replace function reserveflow_private.pr_booking_changed() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.categories where (shop_id,code)=(new.shop_id,new.category_code) and template='staff') then return new; end if;
  perform reserveflow_private.pr_lock(new.shop_id);
  if tg_op='INSERT' then
    insert into reserveflow_private.pr_rounds(booking_id,created_by,mode,started_at,planned_end,operator_id)
    select new.id,actor.id,case when new.status='checked_in' then 'timed' end,
      case when new.status='checked_in' then new.starts_at end,
      case when new.status='checked_in' then new.ends_at end,
      case when new.status='checked_in' then actor.id end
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
-- Catch up open cash check-ins that already have a booking, without replaying start notifications.
insert into reserveflow_private.pr_rounds(booking_id,created_by,mode,started_at,planned_end,operator_id)
select b.id,p.received_by,'timed',b.starts_at,b.ends_at,p.received_by
from public.bookings b join reserveflow_private.merchant_cash_payments p on p.booking_id=b.id
join reserveflow_private.pr_resources link on (link.shop_id,link.category_code,link.resource_code)=(b.shop_id,b.category_code,b.resource_code)
where b.status='checked_in' and b.starts_at<=now() and b.ends_at>now()
on conflict(booking_id) do update set mode='timed',started_at=excluded.started_at,planned_end=excluded.planned_end,
  operator_id=excluded.operator_id,created_by=coalesce(pr_rounds.created_by,excluded.created_by)
where pr_rounds.started_at is null;

do $$
declare shop uuid;
begin
  for shop in select distinct b.shop_id from reserveflow_private.pr_rounds r
    join public.bookings b on b.id=r.booking_id
    where r.started_at is not null and r.stopped_at is null
  loop
    perform reserveflow_private.pr_lock(shop);
    perform reserveflow_private.pr_reschedule(shop);
  end loop;
end;
$$;

commit;
