begin;

-- Receipts use the same idempotent queue for both online and counter slips.
create trigger booking_pending_slip_pass after update of status on public.bookings
for each row
when (new.status in ('pending_confirm','slip_review') and old.status is distinct from new.status)
execute function reserveflow_private.booking_confirmed_pass();

create function public.create_counter_booking_payment_for_line(
  p_shop_id uuid,p_request jsonb,p_line_user text,p_pr_multiplier integer default null
)
returns uuid language plpgsql security definer set search_path=''
as $$
declare
  booking uuid := (p_request->>'p_request_id')::uuid;
  token uuid;
  bot text;
begin
  if not reserveflow_private.can_read_shop_reports(p_shop_id) then raise insufficient_privilege; end if;
  select bot_id into bot from reserveflow_private.shop_line_channels where shop_id=p_shop_id for share;
  if bot is null or not exists(select 1 from reserveflow_private.shop_line_customer_directory(p_shop_id) c
    where c.line_user=p_line_user) then
    raise exception using errcode='22023',message='LINE_CUSTOMER_UNAVAILABLE';
  end if;

  if p_pr_multiplier is null then
    token := public.create_counter_booking_payment(p_shop_id,p_request);
  else
    token := public.create_pr_merchant_booking(p_shop_id,p_request,false,true,null,null,p_pr_multiplier);
  end if;
  update reserveflow_private.booking_passes p set line_user=p_line_user,line_bot=bot
    where p.booking_id=booking and p.view_token=token and p.line_user is null;
  if not exists(select 1 from reserveflow_private.booking_passes p
    join public.bookings b on b.id=p.booking_id
    where p.booking_id=booking and b.shop_id=p_shop_id and p.view_token=token
      and p.line_user=p_line_user and p.line_bot=bot) then
    raise exception using errcode='22023',message='LINE_CUSTOMER_UNAVAILABLE';
  end if;
  perform reserveflow_private.queue_customer_booking_pass(booking);
  return token;
end;
$$;

revoke all on function public.create_counter_booking_payment_for_line(uuid,jsonb,text,integer) from public,anon,authenticated;
grant execute on function public.create_counter_booking_payment_for_line(uuid,jsonb,text,integer) to authenticated;

-- Pick up still-pending slips with a LINE recipient that never received a queue entry.
do $$
declare booking uuid;
begin
  for booking in
    select b.id from public.bookings b
    join reserveflow_private.booking_passes p on p.booking_id=b.id
    join reserveflow_private.shop_line_channels c on c.shop_id=b.shop_id and c.bot_id=p.line_bot
    where b.status in ('pending_confirm','slip_review') and b.ends_at>now()
      and p.line_user is not null and p.pending_line_queued_at is null
  loop
    perform reserveflow_private.queue_customer_booking_pass(booking);
  end loop;
end;
$$;

notify pgrst,'reload schema';
commit;
