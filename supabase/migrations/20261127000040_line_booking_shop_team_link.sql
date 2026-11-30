begin;

create or replace function public.lookup_verified_line_booking_admin_shop(p_line_user text, p_shop_slug text)
returns text
language sql stable security definer set search_path = ''
as $$
  select s.slug
  from auth.identities i
  join public.shop_members m on m.user_id = i.user_id
  join public.shops s on s.id = m.shop_id
  where i.provider in ('custom:line-manual', 'custom:line')
    and (
      i.provider_id = p_line_user
      or i.identity_data->>'sub' = p_line_user
    )
    and p_line_user ~ '^U[0-9a-f]{32}$'
    and (m.role in ('owner', 'admin') or (s.slug = p_shop_slug and m.role in ('staff', 'cashier')))
    and s.slug is not null
  order by (s.slug = p_shop_slug) desc, (m.role = 'owner') desc, s.name, s.slug
  limit 1
$$;

revoke all on function public.lookup_verified_line_booking_admin_shop(text, text) from public, anon, authenticated;
grant execute on function public.lookup_verified_line_booking_admin_shop(text, text) to service_role;

notify pgrst, 'reload schema';
commit;
