begin;

create table reserveflow_private.category_line_groups (
  shop_id uuid not null,
  category_code text not null,
  target_id uuid references reserveflow_private.line_targets(id) on delete set null,
  primary key (shop_id,category_code),
  foreign key (shop_id,category_code) references public.categories(shop_id,code) on delete cascade
);

create function public.list_category_line_groups(p_shop_id uuid)
returns table(code text,name text,template text,mode text,target_id uuid)
language plpgsql stable security definer set search_path=''
as $$
begin
  if not reserveflow_private.is_shop_owner(p_shop_id) then raise insufficient_privilege; end if;
  return query
  select c.code,c.name,c.template,
    case when g.category_code is null then 'default' when t.id is null then 'off' else 'group' end,t.id
  from public.categories c
  left join reserveflow_private.category_line_groups g on (g.shop_id,g.category_code)=(c.shop_id,c.code)
  left join reserveflow_private.line_targets t on t.id=g.target_id
    and t.owner_scope=c.shop_id::text and t.target_type='group' and reserveflow_private.line_target_is_current(t)
  where c.shop_id=p_shop_id order by c.sort_order,c.code;
end;
$$;

create function public.save_category_line_group(p_shop_id uuid,p_category_code text,p_mode text,p_target_id uuid)
returns void language plpgsql security definer set search_path=''
as $$
declare category_template text;
begin
  if not reserveflow_private.is_shop_owner(p_shop_id) then raise insufficient_privilege; end if;
  select template into strict category_template from public.categories
    where shop_id=p_shop_id and code=p_category_code for key share;
  perform pg_advisory_xact_lock(hashtextextended('category-line:'||p_shop_id::text||':'||p_category_code,0));
  if p_mode is null or p_mode not in ('default','off','group')
    or (p_mode='group') is distinct from (p_target_id is not null) then
    raise invalid_parameter_value;
  end if;
  if p_mode='group' and not exists(select 1 from reserveflow_private.line_targets t
    where t.id=p_target_id and t.owner_scope=p_shop_id::text and t.target_type='group'
      and reserveflow_private.line_target_is_current(t)) then
    raise exception 'INVALID_CATEGORY_LINE_GROUP';
  end if;
  if p_mode='default' then
    delete from reserveflow_private.category_line_groups where shop_id=p_shop_id and category_code=p_category_code;
  else
    insert into reserveflow_private.category_line_groups values (p_shop_id,p_category_code,p_target_id)
    on conflict (shop_id,category_code) do update set target_id=excluded.target_id;
  end if;
  delete from reserveflow_private.line_outbox q
  using reserveflow_private.line_targets t,public.bookings b
  where q.kind='booking' and q.delivered_at is null and q.target_id=t.id and t.target_type='group'
    and b.shop_id=p_shop_id and b.category_code=p_category_code and q.payload->>'booking_id'=b.id::text
    and not case
      when p_mode='default' then category_template<>'staff'
      when p_mode='group' then t.id=p_target_id
      else false
    end;
end;
$$;

revoke all on function public.list_category_line_groups(uuid),public.save_category_line_group(uuid,text,text,uuid) from public,anon,authenticated;
grant execute on function public.list_category_line_groups(uuid),public.save_category_line_group(uuid,text,text,uuid) to authenticated;

create or replace function reserveflow_private.queue_line_booking()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('category-line:'||new.shop_id::text||':'||new.category_code,0));
  insert into reserveflow_private.line_outbox(target_id,kind,payload)
  select t.id,'booking',jsonb_build_object(
    'name',s.name,'resource',coalesce(r.name,new.resource_code),'category',c.name,
    'date',to_char(new.starts_at at time zone s.timezone,'DD/MM/YYYY HH24:MI'),
    'time_zone',s.timezone,'booking_id',new.id,'amount',new.amount)
  from public.shops s join reserveflow_private.line_targets t on t.owner_scope=s.id::text
  join public.categories c on (c.shop_id,c.code)=(new.shop_id,new.category_code)
  left join reserveflow_private.category_line_groups g on (g.shop_id,g.category_code)=(c.shop_id,c.code)
  left join public.resources r on (r.shop_id,r.category_code,r.code)=(new.shop_id,new.category_code,new.resource_code)
  where s.id=new.shop_id and reserveflow_private.line_target_is_current(t)
    and (t.target_type<>'group' or case when g.category_code is null then c.template<>'staff'
      else t.id=g.target_id end);
  return new;
end;
$$;

notify pgrst,'reload schema';
commit;
