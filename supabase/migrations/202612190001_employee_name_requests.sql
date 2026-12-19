-- Public employee-name requests with administrator approval.
begin;

create table if not exists public.employee_name_requests (
  id uuid primary key default gen_random_uuid(),
  round_id uuid not null references public.rounds(id) on delete cascade,
  created_by uuid not null references auth.users(id) on delete cascade,
  requested_name text not null check (length(trim(requested_name)) between 1 and 100),
  normalized_name text not null,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  reviewed_at timestamptz
);

create unique index if not exists employee_name_requests_one_pending_uidx
  on public.employee_name_requests(created_by, normalized_name)
  where status='pending';
create index if not exists employee_name_requests_owner_status_idx
  on public.employee_name_requests(created_by, status, created_at);

alter table public.employee_name_requests enable row level security;
drop policy if exists "admin reads own employee name requests" on public.employee_name_requests;
create policy "admin reads own employee name requests"
  on public.employee_name_requests for select to authenticated
  using (created_by=auth.uid());

grant select on public.employee_name_requests to authenticated;
revoke all on public.employee_name_requests from anon, public;

create or replace function public.request_employee_name(p_token uuid, p_employee_name text)
returns uuid
language plpgsql security definer set search_path=public as $$
declare
  v_round public.rounds%rowtype;
  v_name text := trim(regexp_replace(coalesce(p_employee_name,''), '[[:space:]]+', ' ', 'g'));
  v_normalized text;
  v_id uuid;
begin
  select * into v_round from public.rounds
  where public_token=p_token and status='open' and (deadline is null or deadline>now());
  if not found then raise exception 'ROUND_CLOSED_OR_NOT_FOUND'; end if;

  if not public.forksup_is_two_part_employee_name(v_name) then
    raise exception 'INVALID_EMPLOYEE_NAME';
  end if;
  v_normalized := lower(v_name);

  if exists(select 1 from public.employee_directory ed
    where ed.created_by=v_round.created_by and ed.normalized_name=v_normalized) then
    raise exception 'EMPLOYEE_NAME_ALREADY_EXISTS';
  end if;

  insert into public.employee_name_requests(round_id,created_by,requested_name,normalized_name)
  values(v_round.id,v_round.created_by,v_name,v_normalized)
  on conflict (created_by,normalized_name) where status='pending'
  do update set requested_name=excluded.requested_name
  returning id into v_id;
  return v_id;
end;
$$;

create or replace function public.approve_employee_name_request(p_request_id uuid)
returns void
language plpgsql security definer set search_path=public as $$
declare
  v_request public.employee_name_requests%rowtype;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  select * into v_request from public.employee_name_requests
  where id=p_request_id and created_by=auth.uid() and status='pending'
  for update;
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;

  if exists(select 1 from public.employee_directory ed
    where ed.created_by=auth.uid() and ed.normalized_name=v_request.normalized_name) then
    raise exception 'EMPLOYEE_NAME_ALREADY_EXISTS';
  end if;

  insert into public.employee_directory(created_by,employee_name,normalized_name,category,sort_order,is_active)
  values(auth.uid(),v_request.requested_name,v_request.normalized_name,'',
    coalesce((select max(sort_order)+1 from public.employee_directory where created_by=auth.uid()),0),true);

  update public.employee_name_requests set status='approved',reviewed_at=now() where id=p_request_id;
end;
$$;

create or replace function public.dismiss_employee_name_request(p_request_id uuid)
returns void
language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  update public.employee_name_requests set status='rejected',reviewed_at=now()
  where id=p_request_id and created_by=auth.uid() and status='pending';
  if not found then raise exception 'REQUEST_NOT_FOUND'; end if;
end;
$$;

revoke all on function public.request_employee_name(uuid,text) from public;
revoke all on function public.approve_employee_name_request(uuid) from public;
revoke all on function public.dismiss_employee_name_request(uuid) from public;
grant execute on function public.request_employee_name(uuid,text) to anon,authenticated;
grant execute on function public.approve_employee_name_request(uuid) to authenticated;
grant execute on function public.dismiss_employee_name_request(uuid) to authenticated;

commit;
