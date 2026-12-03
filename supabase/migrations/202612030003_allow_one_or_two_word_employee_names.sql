-- Employee names may contain one or two words; one-word names are valid.
begin;

create or replace function public.forksup_is_two_part_employee_name(p_name text)
returns boolean
language sql
immutable
set search_path=public
as $$
  select
    length(trim(regexp_replace(coalesce(p_name,''), '[[:space:]]+', ' ', 'g'))) between 1 and 100
    and cardinality(regexp_split_to_array(trim(regexp_replace(coalesce(p_name,''), '[[:space:]]+', ' ', 'g')), ' ')) between 1 and 2
    and position('@' in coalesce(p_name,'')) = 0;
$$;

commit;
