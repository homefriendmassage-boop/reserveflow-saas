begin;

create or replace function public.require_distinct_resource_name()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if exists(select 1 from public.categories c where (c.shop_id,c.code)=(new.shop_id,new.category_code) and c.template='staff') then
    return new;
  end if;
  if tg_op = 'UPDATE' and (old.shop_id,old.category_code,lower(btrim(old.name)))
    is not distinct from (new.shop_id,new.category_code,lower(btrim(new.name))) then
    return new;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('resource-name:' || new.shop_id::text || ':' || new.category_code, 0));
  if exists (select 1 from public.resources r where r.shop_id = new.shop_id and r.category_code = new.category_code
    and r.code <> new.code and lower(btrim(r.name)) = lower(btrim(new.name))) then
    raise exception using errcode = '23505', message = 'RESOURCE_NAME_EXISTS';
  end if;
  return new;
end;
$$;

create or replace function public.delete_archived_staff_resource(p_shop_id uuid,p_category_code text,p_code text)
returns void language plpgsql security definer set search_path='' as $$
declare person uuid;
begin
  perform reserveflow_private.pr_authorize(p_shop_id);
  perform reserveflow_private.pr_lock(p_shop_id);
  perform 1 from public.resources r join public.categories c on (c.shop_id,c.code)=(r.shop_id,r.category_code)
  where (r.shop_id,r.category_code,r.code)=(p_shop_id,p_category_code,p_code)
    and c.template='staff' and r.display @> '{"archived":true}' for update of r;
  if not found then raise exception 'INVALID_RESOURCE'; end if;
  if exists(select 1 from public.bookings b where
    (b.shop_id,b.category_code,b.resource_code)=(p_shop_id,p_category_code,p_code))
  then raise exception 'PR_RESOURCE_HAS_BOOKINGS'; end if;
  select person_id into person from reserveflow_private.pr_resources
    where (shop_id,category_code,resource_code)=(p_shop_id,p_category_code,p_code);
  delete from public.resources where (shop_id,category_code,code)=(p_shop_id,p_category_code,p_code);
  if person is not null and not exists(select 1 from reserveflow_private.pr_resources where person_id=person) then
    delete from reserveflow_private.line_outbox where kind='pr_round' and delivered_at is null
      and payload->>'event'='test' and payload->>'person_id'=person::text;
    delete from reserveflow_private.pr_people where shop_id=p_shop_id and id=person;
  end if;
end;
$$;

revoke all on function public.delete_archived_staff_resource(uuid,text,text) from public,anon,authenticated;
grant execute on function public.delete_archived_staff_resource(uuid,text,text) to authenticated;

notify pgrst,'reload schema';
commit;
