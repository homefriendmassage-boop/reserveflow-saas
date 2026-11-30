begin;

-- All accepted booking statuses share one deduplicated confirmation receipt.
drop trigger if exists booking_confirmed_pass on public.bookings;
create trigger booking_confirmed_pass after update of status on public.bookings
for each row
when (new.status in ('confirmed','checked_in','completed') and old.status is distinct from new.status)
execute function reserveflow_private.booking_confirmed_pass();

create function reserveflow_private.wake_booking_line_worker()
returns trigger language plpgsql security definer set search_path='' as $$
declare worker_secret text;
begin
  if not exists(select 1 from new_line_jobs where kind='booking_pass') then return null; end if;
  if to_regnamespace('net') is null or to_regclass('vault.decrypted_secrets') is null then return null; end if;
  select decrypted_secret into worker_secret from vault.decrypted_secrets where name='reserveflow_line_worker_secret';
  if nullif(btrim(worker_secret),'') is null then return null; end if;

  perform net.http_post(
    url := 'https://zotgxsimkrofqxkhjjak.supabase.co/functions/v1/line-notification-worker',
    headers := jsonb_build_object('Content-Type','application/json','x-rf-worker-secret',worker_secret),
    body := '{}'::jsonb,
    timeout_milliseconds := 30000
  );
  return null;
exception when others then
  -- A transport failure leaves the receipt in the outbox for Cron.
  return null;
end;
$$;

revoke all on function reserveflow_private.wake_booking_line_worker() from public,anon,authenticated;

create trigger wake_booking_line_worker after insert on reserveflow_private.line_outbox
referencing new table as new_line_jobs
for each statement execute function reserveflow_private.wake_booking_line_worker();

create or replace function public.get_customer_booking_pass(p_token uuid)
returns jsonb language sql stable security definer set search_path=''
as $$
  select reserveflow_private.booking_pass_details(b.id) || jsonb_build_object(
    'scan_token',case when b.status in ('pending_payment','pending_confirm','slip_review','confirmed')
      and now()<b.ends_at then t.scan_token end,
    'line_code',case when c.bot_id is not null and (t.line_user is null or t.line_bot is distinct from c.bot_id)
      and (b.status in ('pending_payment','pending_confirm','slip_review') and b.ends_at>now()
      or b.status in ('confirmed','checked_in','completed') and b.ends_at+interval '24 hours'>now()) then t.line_token end,
    'line_linked',t.line_user is not null and t.line_bot=c.bot_id,
    'line_delivery',case when delivery.delivered_at is not null then 'accepted'
      when delivery.attempts>=8 then 'failed' when delivery.attempts is not null then 'queued' end,
    'bot_name',c.bot_name,'line_friend_id',c.friend_basic_id,'expired',now()>=b.ends_at)
  from reserveflow_private.booking_passes t join public.bookings b on b.id=t.booking_id
  left join reserveflow_private.shop_line_channels c on c.shop_id=b.shop_id
  left join lateral (
    select q.delivered_at,q.attempts from reserveflow_private.line_outbox q
    where q.customer_booking_id=t.booking_id and q.kind='booking_pass' and q.sender_bot_id=c.bot_id
      and coalesce(q.payload->>'notification_stage'='pending',false)
        = (b.status in ('pending_confirm','slip_review'))
    order by q.next_at desc limit 1
  ) delivery on true
  where t.view_token=p_token and now()<=b.ends_at+interval '30 days';
$$;

notify pgrst,'reload schema';
commit;
