-- Family numbering, explicit membership states, attendance groups and sacraments.
-- Family identifiers and financial history remain attached to stable family IDs.

-- Distinguish a person who left the Catholic church from other inactive states.
alter table public.parishioners drop constraint if exists parishioners_membership_status_check;
alter table public.parishioners add constraint parishioners_membership_status_check
  check (membership_status in ('active','inactive','moved','deceased','removed','left_church'));

-- Families keep stable codes; new codes are sequential within each jumuiya.
-- Backfill only blank codes, starting after the highest existing numeric code.
with existing as (
  select parish_id,jumuiya_id,coalesce(max(family_code::numeric) filter(where family_code ~ '^[0-9]+$'),0) as max_code
  from public.families group by parish_id,jumuiya_id
), missing as (
  select f.id,e.max_code + row_number() over(partition by f.parish_id,f.jumuiya_id order by f.created_at,f.id) as next_code
  from public.families f join existing e on e.parish_id=f.parish_id and e.jumuiya_id is not distinct from f.jumuiya_id
  where nullif(btrim(f.family_code),'') is null
)
update public.families f set family_code=case when length(m.next_code::text)<2 then lpad(m.next_code::text,2,'0') else m.next_code::text end
from missing m where m.id=f.id;

create or replace function public.assign_family_code()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_next bigint;
begin
  if nullif(btrim(new.family_code),'') is not null then
    new.family_code:=btrim(new.family_code);
    return new;
  end if;
  perform pg_advisory_xact_lock(hashtextextended(new.parish_id::text||':'||coalesce(new.jumuiya_id::text,'parish'),0));
  select coalesce(max(family_code::numeric),0)+1 into v_next
  from public.families
  where parish_id=new.parish_id and jumuiya_id is not distinct from new.jumuiya_id
    and family_code ~ '^[0-9]+$';
  new.family_code:=case when length(v_next::text)<2 then lpad(v_next::text,2,'0') else v_next::text end;
  return new;
end $$;
revoke all on function public.assign_family_code() from public,anon,authenticated;
drop trigger if exists families_assign_code on public.families;
create trigger families_assign_code before insert on public.families
  for each row execute function public.assign_family_code();

-- Keep visible numeric family numbers compact after a family is removed.
-- Reordering codes does not change family IDs or their linked financial history.
create or replace function public.resequence_family_codes_after_delete()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_family record; v_next bigint:=0;
begin
  perform pg_advisory_xact_lock(hashtextextended(old.parish_id::text||':'||coalesce(old.jumuiya_id::text,'parish'),0));
  update public.families f set family_code='__reseq__'||f.id::text
  where f.parish_id=old.parish_id and f.jumuiya_id is not distinct from old.jumuiya_id
    and f.family_code ~ '^[0-9]+$';
  for v_family in
    select f.id from public.families f
    where f.parish_id=old.parish_id and f.jumuiya_id is not distinct from old.jumuiya_id
      and left(f.family_code,9)='__reseq__'
    order by f.created_at,f.id
  loop
    v_next:=v_next+1;
    update public.families set family_code=case when length(v_next::text)<2 then lpad(v_next::text,2,'0') else v_next::text end where id=v_family.id;
  end loop;
  return old;
end $$;
revoke all on function public.resequence_family_codes_after_delete() from public,anon,authenticated;
drop trigger if exists families_resequence_after_delete on public.families;
create trigger families_resequence_after_delete after delete on public.families
  for each row execute function public.resequence_family_codes_after_delete();

-- Parish-level record of a family church marriage.
alter table public.families add column if not exists catholic_marriage_status text not null default 'unknown'
  check (catholic_marriage_status in ('unknown','yes','no'));
alter table public.families add column if not exists catholic_marriage_on date;
alter table public.families add column if not exists catholic_marriage_parish text;

-- One current record per person and sacrament; absent rows mean not yet recorded.
create table if not exists public.parishioner_sacraments (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null references public.parishes(id) on delete cascade,
  jumuiya_id uuid references public.org_units(id) on delete set null,
  parishioner_id uuid not null references public.parishioners(id) on delete cascade,
  sacrament_code text not null check (sacrament_code in ('baptism','first_communion','confirmation')),
  received_on date,
  celebration_parish text,
  certificate_no text,
  notes text,
  recorded_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(parishioner_id,sacrament_code)
);
create index if not exists parishioner_sacraments_scope_idx
  on public.parishioner_sacraments(parish_id,jumuiya_id,sacrament_code);
create index if not exists parishioner_sacraments_person_idx
  on public.parishioner_sacraments(parishioner_id);
alter table public.parishioner_sacraments enable row level security;
revoke all on public.parishioner_sacraments from anon;
grant select,insert,update,delete on public.parishioner_sacraments to authenticated;

create or replace function public.guard_parishioner_sacrament()
returns trigger language plpgsql security definer set search_path=public,auth as $$
declare v_person public.parishioners;
begin
  if auth.uid() is null then raise exception 'Ingia kwenye mfumo kwanza' using errcode='42501'; end if;
  select * into v_person from public.parishioners where id=new.parishioner_id and membership_status='active';
  if v_person.id is null then raise exception 'Chagua muumini hai kwenye rejista' using errcode='22023'; end if;
  if not public.has_perm('registry.write',coalesce(v_person.jumuiya_id,(select f.jumuiya_id from public.families f where f.id=v_person.family_id))) then
    raise exception 'Huna ruhusa ya kurekodi sakramenti katika eneo hili' using errcode='42501';
  end if;
  new.parish_id:=v_person.parish_id;
  new.jumuiya_id:=coalesce(v_person.jumuiya_id,(select f.jumuiya_id from public.families f where f.id=v_person.family_id));
  new.recorded_by:=auth.uid();
  new.updated_at:=now();
  return new;
end $$;
revoke all on function public.guard_parishioner_sacrament() from public,anon,authenticated;
drop trigger if exists parishioner_sacraments_guard on public.parishioner_sacraments;
create trigger parishioner_sacraments_guard before insert or update on public.parishioner_sacraments
  for each row execute function public.guard_parishioner_sacrament();
drop trigger if exists parishioner_sacraments_touch on public.parishioner_sacraments;
create trigger parishioner_sacraments_touch before update on public.parishioner_sacraments
  for each row execute function public.touch_updated_at();

drop policy if exists parishioner_sacraments_read on public.parishioner_sacraments;
create policy parishioner_sacraments_read on public.parishioner_sacraments for select to authenticated
  using (public.has_perm('registry.read') or public.has_perm('registry.read',jumuiya_id)
    or public.has_perm('registry.write',jumuiya_id));
drop policy if exists parishioner_sacraments_insert on public.parishioner_sacraments;
create policy parishioner_sacraments_insert on public.parishioner_sacraments for insert to authenticated
  with check (public.has_perm('registry.write',jumuiya_id));
drop policy if exists parishioner_sacraments_update on public.parishioner_sacraments;
create policy parishioner_sacraments_update on public.parishioner_sacraments for update to authenticated
  using (public.has_perm('registry.write',jumuiya_id))
  with check (public.has_perm('registry.write',jumuiya_id));
drop policy if exists parishioner_sacraments_delete on public.parishioner_sacraments;
create policy parishioner_sacraments_delete on public.parishioner_sacraments for delete to authenticated
  using (public.has_perm('registry.write',jumuiya_id));

-- Extend the existing attendance summary with fields used to group the roster.
drop function if exists public.attendance_summary(uuid,int);
create function public.attendance_summary(p_unit uuid,p_year int)
returns table (parishioner_id uuid,full_name text,family_id uuid,gender text,birth_year int,relationship text,
  sessions int,present int,excused int,absent int,rate numeric)
language sql stable security invoker set search_path=public as $$
  with s as (
    select id from public.attendance_sessions
    where org_unit_id=p_unit and extract(year from held_on)=p_year
  )
  select p.id,p.full_name,p.family_id,p.gender,p.birth_year,p.relationship,
    (select count(*) from s)::int,
    count(*) filter(where m.status='present')::int,
    count(*) filter(where m.status='excused')::int,
    ((select count(*) from s)-count(*) filter(where m.status in ('present','excused')))::int,
    case when (select count(*) from s)=0 then null
      else round(100.0*count(*) filter(where m.status='present')/(select count(*) from s),0) end
  from public.parishioners p
  left join public.attendance_marks m on m.parishioner_id=p.id and m.session_id in(select id from s)
  where p.jumuiya_id=p_unit and p.membership_status='active'
  group by p.id order by p.full_name
$$;
revoke execute on function public.attendance_summary(uuid,int) from public,anon;
grant execute on function public.attendance_summary(uuid,int) to authenticated;

notify pgrst,'reload schema';
