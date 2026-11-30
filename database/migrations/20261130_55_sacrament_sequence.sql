-- Require the agreed sacrament sequence and connect family marriage status to
-- the current family head's completed sacrament record.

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

create or replace function public.guard_sacrament_delete_sequence()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if old.sacrament_code='baptism' and exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=old.parishioner_id and s.sacrament_code in ('first_communion','confirmation')
  ) then raise exception 'Ondoa kwanza Komunio ya Kwanza na Kipaimara kabla ya Ubatizo' using errcode='23514'; end if;
  if old.sacrament_code='first_communion' and exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=old.parishioner_id and s.sacrament_code='confirmation'
  ) then raise exception 'Ondoa kwanza Kipaimara kabla ya Komunio ya Kwanza' using errcode='23514'; end if;
  if old.sacrament_code='baptism' and exists(
    select 1 from public.families f where f.head_parishioner_id=old.parishioner_id and f.catholic_marriage_status='yes'
  ) then raise exception 'Badili kwanza hali ya ndoa ya familia kabla ya kuondoa Ubatizo wa mkuu wa familia' using errcode='23514'; end if;
  return old;
end $$;
revoke all on function public.guard_sacrament_delete_sequence() from public,anon,authenticated;
drop trigger if exists parishioner_sacrament_delete_sequence on public.parishioner_sacraments;
create trigger parishioner_sacrament_delete_sequence before delete on public.parishioner_sacraments
  for each row execute function public.guard_sacrament_delete_sequence();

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
