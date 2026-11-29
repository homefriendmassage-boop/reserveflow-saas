begin;

create function public.save_connected_line_group_name(p_shop_id uuid,p_group_id text,p_name text)
returns void language plpgsql security definer set search_path='' as $$
declare target_id uuid;
begin
  perform reserveflow_private.pr_authorize(p_shop_id,true);
  if p_group_id is null or p_group_id !~ '^C[0-9a-f]{32}$' then raise invalid_parameter_value; end if;
  select t.id into target_id from reserveflow_private.line_targets t
  where t.owner_scope=p_shop_id::text and t.target=p_group_id and t.target_type='group'
    and reserveflow_private.line_target_is_current(t);
  if target_id is null then raise no_data_found; end if;
  perform public.rename_pr_line_group(p_shop_id,target_id,p_name);
end;
$$;

create function public.list_connected_line_group_names(p_shop_id uuid)
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  perform reserveflow_private.pr_authorize(p_shop_id,true);
  return coalesce((select jsonb_object_agg(t.id::text,t.pr_label)
    from reserveflow_private.line_targets t
    where t.owner_scope=p_shop_id::text and t.target_type='group' and t.pr_label is not null
      and reserveflow_private.line_target_is_current(t)),'{}'::jsonb);
end;
$$;

revoke all on function public.save_connected_line_group_name(uuid,text,text),
  public.list_connected_line_group_names(uuid) from public,anon,authenticated;
grant execute on function public.save_connected_line_group_name(uuid,text,text),
  public.list_connected_line_group_names(uuid) to authenticated;

notify pgrst,'reload schema';
commit;
