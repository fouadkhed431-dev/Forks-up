-- Employee directory controls: active/archive state, approved names, and strict two-part names.
begin;

alter table public.employee_directory
  add column if not exists is_active boolean not null default true;

update public.employee_directory set is_active=true where is_active is null;

create or replace function public.forksup_is_two_part_employee_name(p_name text)
returns boolean
language sql
immutable
set search_path=public
as $$
  select
    cardinality(regexp_split_to_array(trim(regexp_replace(coalesce(p_name,''), '[[:space:]]+', ' ', 'g')), ' ')) = 2
    and length(split_part(trim(regexp_replace(coalesce(p_name,''), '[[:space:]]+', ' ', 'g')), ' ', 1)) >= 2
    and length(split_part(trim(regexp_replace(coalesce(p_name,''), '[[:space:]]+', ' ', 'g')), ' ', 2)) >= 2
    and position('@' in coalesce(p_name,'')) = 0;
$$;

create or replace function public.forksup_validate_two_part_employee_name()
returns trigger
language plpgsql
set search_path=public
as $$
begin
  new.employee_name := trim(regexp_replace(coalesce(new.employee_name,''), '[[:space:]]+', ' ', 'g'));
  if not public.forksup_is_two_part_employee_name(new.employee_name) then
    raise exception 'INVALID_EMPLOYEE_NAME';
  end if;
  return new;
end;
$$;

drop trigger if exists forksup_employee_directory_two_part_name on public.employee_directory;
create trigger forksup_employee_directory_two_part_name
before insert or update of employee_name on public.employee_directory
for each row execute function public.forksup_validate_two_part_employee_name();

drop trigger if exists forksup_orders_two_part_name on public.orders;
create trigger forksup_orders_two_part_name
before insert or update of employee_name on public.orders
for each row execute function public.forksup_validate_two_part_employee_name();

-- Enforce one order per employee per round even if case or whitespace differs.
create or replace function public.forksup_prevent_duplicate_round_employee_order()
returns trigger
language plpgsql
set search_path=public
as $$
declare
  v_normalized text := lower(regexp_replace(trim(coalesce(new.employee_name,'')), '[[:space:]]+', ' ', 'g'));
begin
  if exists (
    select 1 from public.orders o
    where o.round_id=new.round_id
      and o.id is distinct from new.id
      and lower(regexp_replace(trim(o.employee_name), '[[:space:]]+', ' ', 'g'))=v_normalized
  ) then
    raise exception 'DUPLICATE_EMPLOYEE_ORDER';
  end if;
  return new;
end;
$$;

drop trigger if exists forksup_orders_unique_employee_per_round on public.orders;
create trigger forksup_orders_unique_employee_per_round
before insert or update of employee_name,round_id on public.orders
for each row execute function public.forksup_prevent_duplicate_round_employee_order();

-- Keep the existing employee ID and historical invoices; name edits update linked history.
create or replace function public.admin_update_employee(
  p_employee_id uuid,
  p_employee_name text,
  p_category text default '',
  p_sort_order integer default 0
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_old_name text;
  v_new_name text := trim(regexp_replace(coalesce(p_employee_name, ''), '[[:space:]]+', ' ', 'g'));
  v_new_normalized text;
  v_owner uuid := auth.uid();
begin
  if v_owner is null then raise exception 'AUTH_REQUIRED'; end if;
  if not public.forksup_is_two_part_employee_name(v_new_name) or length(v_new_name) > 100 then
    raise exception 'INVALID_EMPLOYEE_NAME';
  end if;
  if length(trim(coalesce(p_category, ''))) > 60 then raise exception 'INVALID_EMPLOYEE_CATEGORY'; end if;

  v_new_normalized := lower(regexp_replace(v_new_name, '[[:space:]]+', ' ', 'g'));

  select employee_name into v_old_name
  from public.employee_directory
  where id = p_employee_id and created_by = v_owner
  for update;

  if not found then raise exception 'EMPLOYEE_NOT_FOUND'; end if;

  if exists (
    select 1 from public.employee_directory
    where created_by = v_owner and id <> p_employee_id and normalized_name = v_new_normalized
  ) then raise exception 'EMPLOYEE_NAME_EXISTS'; end if;

  update public.employee_directory
  set employee_name = v_new_name,
      normalized_name = v_new_normalized,
      category = trim(coalesce(p_category, '')),
      sort_order = greatest(0, coalesce(p_sort_order, 0))
  where id = p_employee_id and created_by = v_owner;

  update public.orders
  set employee_name = v_new_name
  where employee_id = p_employee_id
    and round_id in (select id from public.rounds where created_by = v_owner);

  update public.order_items oi
  set participants = array_replace(oi.participants, v_old_name, v_new_name)
  where oi.kind = 'shared'
    and oi.participant_ids @> array[p_employee_id]::uuid[]
    and v_old_name = any(oi.participants)
    and oi.order_id in (
      select o.id from public.orders o
      join public.rounds r on r.id = o.round_id
      where r.created_by = v_owner
    );
end;
$$;

revoke all on function public.admin_update_employee(uuid, text, text, integer) from public;
grant execute on function public.admin_update_employee(uuid, text, text, integer) to authenticated;

-- Only active, approved, two-part employee names are exposed to public order pages.
create or replace function public.get_public_round(p_token uuid)
returns jsonb
language sql
stable
security definer
set search_path=public
as $get_public_round$
  select jsonb_build_object(
    'id',r.id,
    'token',r.public_token,
    'title',r.title,
    'food_type',r.food_type,
    'deadline',r.deadline,
    'status',r.status,
    'theme_key',coalesce(r.theme_key,'auto'),
    'menu_path',r.menu_path,
    'menu_paths',coalesce(r.menu_paths, case when r.menu_path is not null then array[r.menu_path] else '{}'::text[] end),
    'restaurant_id',r.restaurant_id,
    'restaurant_name',coalesce(rest.name,''),
    'menu_id',r.menu_id,
    'menu_name',coalesce(m.name,''),
    'menu_categories',coalesce((
      select jsonb_agg(jsonb_build_object('id',c.id,'name',c.name,'sort_order',c.sort_order) order by c.sort_order,c.name)
      from public.restaurant_menu_categories c where c.menu_id=r.menu_id
    ),'[]'::jsonb),
    'menu_items',coalesce((
      select jsonb_agg(jsonb_build_object(
        'id',mi.id,'name',mi.name,'category',mi.category,'subcategory',mi.subcategory,
        'preparation',mi.preparation,'weight_options',mi.weight_options,
        'default_price',mi.default_price,'single_price',mi.single_price,'double_price',mi.double_price
      ) order by mi.category,mi.sort_order,mi.name)
      from public.restaurant_menu_items mi where mi.menu_id=r.menu_id and mi.active=true
    ),'[]'::jsonb),
    'employee_names',coalesce((
      select jsonb_agg(ed.employee_name order by lower(coalesce(ed.category,'')),ed.sort_order,ed.employee_name)
      from public.employee_directory ed
      where ed.created_by=r.created_by
        and ed.is_active=true
        and public.forksup_is_two_part_employee_name(ed.employee_name)
    ),'[]'::jsonb)
  )
  from public.rounds r
  left join public.restaurants rest on rest.id=r.restaurant_id
  left join public.restaurant_menus m on m.id=r.menu_id
  where r.public_token=p_token
    and r.status='open'
    and (r.deadline is null or r.deadline>now())
  limit 1;
$get_public_round$;

-- Public submissions must use a name already approved by the administrator.
create or replace function public.submit_public_order(p_token uuid, p_employee_name text, p_items jsonb)
returns uuid
language plpgsql
security definer
set search_path=public
as $$
declare
  v_round public.rounds%rowtype;
  v_order_id uuid;
  v_item jsonb;
  v_name text := trim(regexp_replace(coalesce(p_employee_name,''), '[[:space:]]+', ' ', 'g'));
  v_normalized text;
  v_kind text;
  v_qty integer;
  v_participants text[];
begin
  select * into v_round
  from public.rounds
  where public_token=p_token and status='open' and (deadline is null or deadline>now())
  for update;
  if not found then raise exception 'ROUND_CLOSED_OR_NOT_FOUND'; end if;

  if not public.forksup_is_two_part_employee_name(v_name) or length(v_name)>100 then
    raise exception 'INVALID_EMPLOYEE_NAME';
  end if;

  v_normalized := lower(regexp_replace(v_name, '[[:space:]]+', ' ', 'g'));
  if not exists (
    select 1 from public.employee_directory ed
    where ed.created_by=v_round.created_by
      and ed.is_active=true
      and ed.normalized_name=v_normalized
  ) then
    raise exception 'EMPLOYEE_NOT_APPROVED';
  end if;

  if p_items is null or jsonb_typeof(p_items) is distinct from 'array'
     or jsonb_array_length(p_items)<1 or jsonb_array_length(p_items)>30 then
    raise exception 'INVALID_ITEMS';
  end if;

  if exists (
    select 1 from public.orders o
    where o.round_id=v_round.id
      and lower(regexp_replace(trim(o.employee_name), '[[:space:]]+', ' ', 'g'))=v_normalized
  ) then
    raise exception 'DUPLICATE_EMPLOYEE_ORDER';
  end if;

  insert into public.orders(round_id,employee_name) values(v_round.id,v_name) returning id into v_order_id;

  for v_item in select value from jsonb_array_elements(p_items) loop
    if length(trim(coalesce(v_item->>'description','')))<1 or length(trim(v_item->>'description'))>180 then
      raise exception 'INVALID_ITEM_DESCRIPTION';
    end if;
    v_qty := greatest(1,least(99,coalesce((v_item->>'quantity')::integer,1)));
    v_kind := case when v_item->>'kind'='shared' then 'shared' else 'individual' end;
    select array_agg(distinct trim(x)) into v_participants
    from unnest(array[v_name] || coalesce(array(select jsonb_array_elements_text(coalesce(v_item->'participants','[]'::jsonb))),'{}')) x
    where length(trim(x)) between 2 and 100;
    if v_kind='individual' then v_participants := '{}';
    elsif coalesce(array_length(v_participants,1),0)<2 then raise exception 'SHARED_ITEM_NEEDS_PARTICIPANTS';
    elsif array_length(v_participants,1)>20 then raise exception 'TOO_MANY_PARTICIPANTS';
    end if;
    insert into public.order_items(order_id,description,quantity,kind,participants)
    values(v_order_id,trim(v_item->>'description'),v_qty,v_kind,coalesce(v_participants,'{}'));
  end loop;

  return v_order_id;
end;
$$;

revoke all on function public.get_public_round(uuid) from public;
revoke all on function public.submit_public_order(uuid,text,jsonb) from public;
grant execute on function public.get_public_round(uuid) to anon,authenticated;
grant execute on function public.submit_public_order(uuid,text,jsonb) to anon,authenticated;

commit;
