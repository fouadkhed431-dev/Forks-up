-- Allow administrators to maintain legacy orders after a round closes.
-- New employee registrations and new/changed order names remain strictly two-part.
begin;

create or replace function public.forksup_validate_two_part_employee_name()
returns trigger
language plpgsql
set search_path=public
as $$
begin
  if tg_table_name='orders'
     and tg_op='UPDATE'
     and new.employee_name is not distinct from old.employee_name then
    return new;
  end if;

  -- The admin order-edit RPC temporarily enables this only while rebuilding
  -- historical order rows and their participant links.
  if tg_table_name='employee_directory'
     and current_setting('forksup.allow_legacy_employee_sync', true)='on' then
    return new;
  end if;

  new.employee_name := trim(regexp_replace(coalesce(new.employee_name,''), '[[:space:]]+', ' ', 'g'));
  if not public.forksup_is_two_part_employee_name(new.employee_name) then
    raise exception 'INVALID_EMPLOYEE_NAME';
  end if;
  return new;
end;
$$;

create or replace function public.admin_save_order(p_order_id uuid, p_employee_name text, p_items jsonb)
returns void
language plpgsql
security definer
set search_path=public
as $$
declare
  v_order public.orders%rowtype;
  v_round public.rounds%rowtype;
  v_before jsonb;
  v_name text := trim(regexp_replace(coalesce(p_employee_name,''), '[[:space:]]+', ' ', 'g'));
  v_item jsonb;
  v_kind text;
  v_qty integer;
  v_participants text[];
begin
  select * into v_order from public.orders where id=p_order_id for update;
  if not found then raise exception 'ORDER_NOT_FOUND'; end if;

  select * into v_round from public.rounds where id=v_order.round_id for update;
  if v_round.created_by <> auth.uid() then raise exception 'NOT_ALLOWED'; end if;

  if length(v_name)<2 or length(v_name)>100 then raise exception 'INVALID_EMPLOYEE_NAME'; end if;
  if v_name is distinct from v_order.employee_name
     and not public.forksup_is_two_part_employee_name(v_name) then
    raise exception 'INVALID_EMPLOYEE_NAME';
  end if;

  if p_items is null or jsonb_typeof(p_items) is distinct from 'array'
     or jsonb_array_length(p_items)<1 or jsonb_array_length(p_items)>30 then
    raise exception 'INVALID_ITEMS';
  end if;

  select jsonb_build_object(
    'employee_name',v_order.employee_name,
    'items',coalesce((select jsonb_agg(to_jsonb(i)) from public.order_items i where i.order_id=p_order_id),'[]'::jsonb)
  ) into v_before;

  perform set_config('forksup.allow_legacy_employee_sync','on',true);

  if v_name is distinct from v_order.employee_name then
    update public.orders set employee_name=v_name where id=p_order_id;
  end if;

  delete from public.order_items where order_id=p_order_id;

  for v_item in select value from jsonb_array_elements(p_items) loop
    if length(trim(coalesce(v_item->>'description','')))<1
       or length(trim(v_item->>'description'))>180 then
      raise exception 'INVALID_ITEM_DESCRIPTION';
    end if;

    v_qty := greatest(1,least(99,coalesce((v_item->>'quantity')::integer,1)));
    v_kind := case when v_item->>'kind'='shared' then 'shared' else 'individual' end;

    select array_agg(distinct trim(x)) into v_participants
    from unnest(array[v_name] || coalesce(
      array(select jsonb_array_elements_text(coalesce(v_item->'participants','[]'::jsonb))),
      '{}'
    )) x
    where length(trim(x)) between 2 and 100;

    if v_kind='individual' then
      v_participants := '{}';
    elsif coalesce(array_length(v_participants,1),0)<2 then
      raise exception 'SHARED_ITEM_NEEDS_PARTICIPANTS';
    elsif array_length(v_participants,1)>20 then
      raise exception 'TOO_MANY_PARTICIPANTS';
    end if;

    insert into public.order_items(order_id,description,quantity,kind,participants)
    values(p_order_id,trim(v_item->>'description'),v_qty,v_kind,coalesce(v_participants,'{}'));
  end loop;

  insert into public.edit_logs(round_id,order_id,actor_id,action,before_data,after_data)
  values(v_round.id,p_order_id,auth.uid(),'order_updated',v_before,
    jsonb_build_object('employee_name',v_name,'items',p_items));
end;
$$;

revoke all on function public.admin_save_order(uuid,text,jsonb) from public;
grant execute on function public.admin_save_order(uuid,text,jsonb) to authenticated;

commit;
