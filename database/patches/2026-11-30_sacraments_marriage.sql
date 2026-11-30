-- Ensure family church-marriage details and sacrament records are available.
-- Recording a church marriage requires the selected family head to have
-- Baptism, First Communion, and Confirmation recorded first.

alter table public.families add column if not exists catholic_marriage_status text not null default 'unknown';
alter table public.families add column if not exists catholic_marriage_on date;
alter table public.families add column if not exists catholic_marriage_parish text;

do $$ begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.families'::regclass and conname='families_catholic_marriage_status_check'
  ) then
    alter table public.families add constraint families_catholic_marriage_status_check
      check (catholic_marriage_status in ('unknown','yes','no'));
  end if;
end $$;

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
declare v_person public.parishioners; v_jumuiya uuid;
begin
  if auth.uid() is null then raise exception 'Ingia kwenye mfumo kwanza' using errcode='42501'; end if;
  select * into v_person from public.parishioners where id=new.parishioner_id and membership_status='active';
  if v_person.id is null then raise exception 'Chagua muumini hai kwenye rejista' using errcode='22023'; end if;
  select coalesce(v_person.jumuiya_id,f.jumuiya_id) into v_jumuiya
    from public.families f where f.id=v_person.family_id;
  v_jumuiya:=coalesce(v_jumuiya,v_person.jumuiya_id);
  if not public.has_perm('registry.write',v_jumuiya) then
    raise exception 'Huna ruhusa ya kurekodi sakramenti katika eneo hili' using errcode='42501';
  end if;
  if new.sacrament_code='first_communion' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='baptism'
  ) then raise exception 'Rekodi kwanza Ubatizo kabla ya Komunio ya Kwanza' using errcode='23514'; end if;
  if new.sacrament_code='confirmation' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='first_communion'
  ) then raise exception 'Rekodi kwanza Komunio ya Kwanza kabla ya Kipaimara' using errcode='23514'; end if;
  if new.sacrament_code='confirmation' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='baptism'
  ) then raise exception 'Rekodi kwanza Ubatizo kabla ya Kipaimara' using errcode='23514'; end if;
  new.parish_id:=v_person.parish_id;
  new.jumuiya_id:=v_jumuiya;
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

create or replace function public.guard_family_marriage_sequence()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.catholic_marriage_status='yes' then
    if new.head_parishioner_id is null then
      raise exception 'Chagua mkuu wa familia kabla ya kurekodi ndoa ya Kanisa' using errcode='23514';
    end if;
    if not exists(select 1 from public.parishioners p where p.id=new.head_parishioner_id and p.family_id=new.id and p.membership_status='active') then
      raise exception 'Mkuu wa familia aliyechaguliwa hayupo kwenye familia hii' using errcode='23514';
    end if;
    if not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='baptism')
      or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='first_communion')
      or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='confirmation') then
      raise exception 'Rekodi kwanza Ubatizo, Komunio ya Kwanza na Kipaimara vya mkuu wa familia kabla ya ndoa ya Kanisa' using errcode='23514';
    end if;
  end if;
  return new;
end $$;
revoke all on function public.guard_family_marriage_sequence() from public,anon,authenticated;
drop trigger if exists families_marriage_sequence_guard on public.families;
create trigger families_marriage_sequence_guard before insert or update of catholic_marriage_status,head_parishioner_id on public.families
  for each row execute function public.guard_family_marriage_sequence();

notify pgrst,'reload schema';
