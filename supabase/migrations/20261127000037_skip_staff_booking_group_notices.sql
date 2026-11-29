begin;

create or replace function reserveflow_private.queue_line_booking()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
  insert into reserveflow_private.line_outbox(target_id,kind,payload)
  select t.id,'booking',jsonb_build_object(
    'name',s.name,'resource',coalesce(r.name,new.resource_code),'category',c.name,
    'date',to_char(new.starts_at at time zone s.timezone,'DD/MM/YYYY HH24:MI'),
    'time_zone',s.timezone,'booking_id',new.id,'amount',new.amount)
  from public.shops s join reserveflow_private.line_targets t on t.owner_scope=s.id::text
  join public.categories c on (c.shop_id,c.code)=(new.shop_id,new.category_code)
  left join public.resources r on (r.shop_id,r.category_code,r.code)=(new.shop_id,new.category_code,new.resource_code)
  where s.id=new.shop_id and reserveflow_private.line_target_is_current(t)
    and (c.template<>'staff' or t.target_type<>'group');
  return new;
end;
$$;

delete from reserveflow_private.line_outbox q
using reserveflow_private.line_targets t, public.bookings b, public.categories c
where q.kind='booking' and q.delivered_at is null and q.target_id=t.id and t.target_type='group'
  and t.owner_scope=b.shop_id::text and q.payload->>'booking_id'=b.id::text
  and (c.shop_id,c.code)=(b.shop_id,b.category_code) and c.template='staff';

commit;
