begin;

create function reserveflow_private.bind_pr_line_target(p_shop uuid,person uuid,p_bot text,p_user text)
returns void language plpgsql set search_path='' as $$
declare v_target uuid;
begin
  if not exists(select 1 from reserveflow_private.pr_people where id=person and shop_id=p_shop)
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

create or replace function public.redeem_pr_line_code(p_code uuid,p_shop uuid,p_bot text,p_user text)
returns void language plpgsql security definer set search_path='' as $$
declare person uuid;
begin
  if p_user is null or p_user !~ '^U[0-9a-f]{32}$' then return; end if;
  perform reserveflow_private.pr_lock(p_shop);
  delete from reserveflow_private.pr_line_codes c using reserveflow_private.pr_people p,reserveflow_private.shop_line_channels channel
  where c.person_id=p.id and p.shop_id=p_shop and p.shop_id=channel.shop_id
    and c.code=p_code and c.bot_id=p_bot and channel.bot_id=p_bot and c.expires_at>now()
  returning c.person_id into person;
  if person is null then return; end if;
  perform reserveflow_private.bind_pr_line_target(p_shop,person,p_bot,p_user);
end;
$$;

create function public.save_pr_line_user(p_shop uuid,p_person uuid,p_user text)
returns void language plpgsql security definer set search_path='' as $$
declare bot text; target_user text := btrim(p_user);
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  if target_user is null or target_user !~ '^U[0-9a-f]{32}$' then raise exception 'PR_LINE_INVALID_USER'; end if;
  perform reserveflow_private.pr_lock(p_shop);
  select bot_id into bot from reserveflow_private.shop_line_channels where shop_id=p_shop;
  if bot is null then raise exception 'PR_LINE_NOT_CONFIGURED'; end if;
  perform reserveflow_private.bind_pr_line_target(p_shop,p_person,bot,target_user);
  delete from reserveflow_private.pr_line_codes where person_id=p_person;
end;
$$;

create function public.send_pr_line_test(p_shop uuid,p_person uuid)
returns void language plpgsql security definer set search_path='' as $$
declare recipient record;
begin
  perform reserveflow_private.pr_authorize(p_shop,true);
  perform reserveflow_private.pr_lock(p_shop);
  select t.id,t.bot_id,p.name,s.name shop into recipient
  from reserveflow_private.pr_people p
  join public.shops s on s.id=p.shop_id
  join reserveflow_private.shop_line_channels c on c.shop_id=p.shop_id
  join reserveflow_private.line_targets t on t.id=p.line_target_id and t.bot_id=c.bot_id
    and t.owner_scope=p_shop::text and t.target_type='user'
  where p.id=p_person and p.shop_id=p_shop;
  if not found then raise exception 'PR_LINE_NOT_CONFIGURED'; end if;
  if exists(select 1 from reserveflow_private.line_outbox q where q.kind='pr_round'
    and q.payload->>'event'='test' and q.payload->>'person_id'=p_person::text
    and (q.payload->>'queued_at')::timestamptz>now()-interval '30 seconds')
  then raise exception 'PR_LINE_TEST_RATE_LIMIT'; end if;
  insert into reserveflow_private.line_outbox(kind,target_id,sender_bot_id,payload)
  values('pr_round',recipient.id,recipient.bot_id,jsonb_build_object('event','test',
    'person_id',p_person,'person',recipient.name,'shop',recipient.shop,'queued_at',now()));
end;
$$;

revoke all on function public.save_pr_line_user(uuid,uuid,text),public.send_pr_line_test(uuid,uuid)
from public,anon,authenticated;
grant execute on function public.save_pr_line_user(uuid,uuid,text),public.send_pr_line_test(uuid,uuid) to authenticated;

notify pgrst,'reload schema';
commit;
