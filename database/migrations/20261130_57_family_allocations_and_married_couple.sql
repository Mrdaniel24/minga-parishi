-- Explicit lower-level allocations for jumuiya contributions and couple-aware
-- church marriage records.

alter table public.families add column if not exists catholic_marriage_husband_id uuid;
alter table public.families add column if not exists catholic_marriage_wife_id uuid;
do $$ begin
  if not exists (select 1 from pg_constraint where conrelid='public.families'::regclass and conname='families_marriage_husband_fk') then
    alter table public.families add constraint families_marriage_husband_fk
      foreign key(catholic_marriage_husband_id) references public.parishioners(id);
  end if;
  if not exists (select 1 from pg_constraint where conrelid='public.families'::regclass and conname='families_marriage_wife_fk') then
    alter table public.families add constraint families_marriage_wife_fk
      foreign key(catholic_marriage_wife_id) references public.parishioners(id);
  end if;
end $$;

create or replace function public.guard_family_marriage_sequence()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_husband public.parishioners; v_wife public.parishioners;
begin
  if new.catholic_marriage_status='yes' then
    if new.catholic_marriage_husband_id is null or new.catholic_marriage_wife_id is null
       or new.catholic_marriage_husband_id=new.catholic_marriage_wife_id then
      raise exception 'Chagua mume na mke kutoka kwenye familia hii' using errcode='23514';
    end if;
    select * into v_husband from public.parishioners p
      where p.id=new.catholic_marriage_husband_id and p.family_id=new.id and p.membership_status='active' and p.gender='male';
    if v_husband.id is null then raise exception 'Mume lazima awe mwanaume hai wa familia hii' using errcode='23514'; end if;
    select * into v_wife from public.parishioners p
      where p.id=new.catholic_marriage_wife_id and p.family_id=new.id and p.membership_status='active' and p.gender='female';
    if v_wife.id is null then raise exception 'Mke lazima awe mwanamke hai wa familia hii' using errcode='23514'; end if;
    if exists (
      select person_id from (values (v_husband.id),(v_wife.id)) spouses(person_id)
      where not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=spouses.person_id and s.sacrament_code='baptism')
         or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=spouses.person_id and s.sacrament_code='first_communion')
         or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=spouses.person_id and s.sacrament_code='confirmation')
    ) then
      raise exception 'Rekodi kwanza Ubatizo, Komunio ya Kwanza na Kipaimara vya mume na mke' using errcode='23514';
    end if;
  end if;
  return new;
end $$;
revoke all on function public.guard_family_marriage_sequence() from public,anon,authenticated;
drop trigger if exists families_marriage_sequence_guard on public.families;
create trigger families_marriage_sequence_guard before insert or update of catholic_marriage_status,catholic_marriage_husband_id,catholic_marriage_wife_id on public.families
  for each row execute function public.guard_family_marriage_sequence();

create or replace function public.set_jumuiya_target_allocations(
  p_target jsonb,
  p_source text,
  p_allocations jsonb
)
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  v_unit public.org_units; v_campaign public.campaigns; v_target public.campaign_targets;
  v_old_source text; v_result jsonb; v_item record; v_old public.pledges; v_received numeric;
  v_total numeric:=0; v_count integer:=0; v_id uuid; v_name text;
begin
  if auth.uid() is null then raise exception 'Ingia kwenye mfumo kwanza' using errcode='42501'; end if;
  if p_source is null or p_source not in ('manual','families','parishioners') then raise exception 'Chagua chanzo cha mgao' using errcode='22023'; end if;
  if p_allocations is null or jsonb_typeof(p_allocations) is distinct from 'array' then raise exception 'Orodha ya mgao si sahihi' using errcode='22023'; end if;
  select * into v_unit from public.org_units where id=(p_target->>'org_unit_id')::uuid and unit_type='jumuiya' and is_active for update;
  if v_unit.id is null then raise exception 'Chagua jumuiya hai' using errcode='22023'; end if;
  if not public.has_perm('finance.pledge',v_unit.id) then raise exception 'Huna ruhusa ya kupanga mchango kwenye jumuiya hii' using errcode='42501'; end if;
  if coalesce(p_target->>'target_source','manual')<>p_source then raise exception 'Chanzo cha jumla hakilingani na mgao' using errcode='22023'; end if;
  if p_source='manual' and jsonb_array_length(p_allocations)>0 then raise exception 'Mgao wa orodha hauhitajiki kwa kiasi cha jumla' using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements(p_allocations) as items(item)
    where nullif(item->>'payer_id','') is null or coalesce(item->>'amount','') !~ '^[0-9]+([.][0-9]{1,2})?$') then
    raise exception 'Kagua majina na kiasi cha mgao' using errcode='22023';
  end if;
  if exists(select 1 from jsonb_array_elements(p_allocations) as items(item) group by item->>'payer_id' having count(*)>1) then
    raise exception 'Mlipaji amejirudia kwenye orodha ya mgao' using errcode='22023';
  end if;
  select target_source into v_old_source from public.campaign_targets
    where campaign_id=nullif(p_target->>'campaign_id','')::uuid and org_unit_id=v_unit.id for update;

  v_result:=public.set_unit_target(p_target);
  v_id:=nullif(v_result->>'campaign_id','')::uuid;
  if v_id is null then raise exception 'Mchango haukuhifadhiwa' using errcode='22023'; end if;
  select * into v_campaign from public.campaigns where id=v_id and parish_id=v_unit.parish_id and status<>'closed' for update;
  if v_campaign.id is null then raise exception 'Mchango haupo au umefungwa' using errcode='22023'; end if;
  select * into v_target from public.campaign_targets where campaign_id=v_id and org_unit_id=v_unit.id for update;
  if v_target.id is not null and v_target.target_source<>p_source then raise exception 'Chanzo cha jumla hakikuhifadhiwa' using errcode='22023'; end if;

  if v_old_source in ('families','parishioners') and v_old_source<>p_source then
    if exists(
      select 1 from public.pledges pl
      left join lateral (select coalesce(sum(a.amount*t.sign),0) received from public.payment_allocations a join public.finance_transactions t on t.id=a.transaction_id and t.status='posted' where a.pledge_id=pl.id) x on true
      where pl.campaign_id=v_id and pl.status='active' and coalesce(pl.jumuiya_id,pl.org_unit_id)=v_unit.id
        and x.received>0 and ((v_old_source='families' and pl.family_id is not null) or (v_old_source='parishioners' and pl.parishioner_id is not null))
    ) then raise exception 'Kuna mgao uliolipiwa; chanzo hakiwezi kubadilishwa mpaka mgao huo ushughulikiwe' using errcode='23514'; end if;
    update public.pledges pl set status='cancelled',status_reason='Chanzo cha mgao wa jumuiya kimebadilishwa'
      where pl.campaign_id=v_id and pl.status='active' and coalesce(pl.jumuiya_id,pl.org_unit_id)=v_unit.id
        and ((v_old_source='families' and pl.family_id is not null) or (v_old_source='parishioners' and pl.parishioner_id is not null));
  end if;

  if p_source in ('families','parishioners') then
    for v_item in select (item->>'payer_id')::uuid as payer_id,(item->>'amount')::numeric as amount
      from jsonb_array_elements(p_allocations) as items(item) loop
      if v_item.amount<0 then raise exception 'Kiasi cha mgao hakiwezi kuwa hasi' using errcode='22023'; end if;
      if p_source='families' then
        select family_name into v_name from public.families where id=v_item.payer_id and jumuiya_id=v_unit.id and status='active';
        if v_name is null then raise exception 'Familia si hai au haipo kwenye jumuiya hii' using errcode='22023'; end if;
        select * into v_old from public.pledges where campaign_id=v_id and family_id=v_item.payer_id and status='active' for update;
      else
        select p.full_name into v_name from public.parishioners p left join public.families f on f.id=p.family_id
          where p.id=v_item.payer_id and p.membership_status='active' and coalesce(f.jumuiya_id,p.jumuiya_id)=v_unit.id;
        if v_name is null then raise exception 'Muumini si hai au hayupo kwenye jumuiya hii' using errcode='22023'; end if;
        select * into v_old from public.pledges where campaign_id=v_id and parishioner_id=v_item.payer_id and status='active' for update;
      end if;
      if v_old.id is not null then
        select coalesce(sum(a.amount*t.sign),0) into v_received from public.payment_allocations a join public.finance_transactions t on t.id=a.transaction_id and t.status='posted' where a.pledge_id=v_old.id;
        if v_item.amount=0 then
          if v_received>0 then raise exception '% tayari ametoa TZS %. Weka mgao usiopungua kiasi kilicholipwa.',v_name,v_received using errcode='23514'; end if;
          update public.pledges set status='cancelled',status_reason='Mgao wa jumuiya umeondolewa' where id=v_old.id;
        else
          if v_item.amount<v_received then raise exception 'Mgao wa % hauwezi kuwa chini ya TZS % zilizolipwa.',v_name,v_received using errcode='23514'; end if;
          update public.pledges set amount=v_item.amount,pledged_on=coalesce(nullif(p_target->>'starts_on','')::date,current_date),due_on=nullif(p_target->>'due_on','')::date,source='assigned',status_reason='Mgao wa jumuiya umesasishwa' where id=v_old.id;
          v_total:=v_total+v_item.amount; v_count:=v_count+1;
        end if;
      elsif v_item.amount>0 then
        insert into public.pledges(parish_id,campaign_id,family_id,parishioner_id,amount,pledged_on,due_on,jumuiya_id,kigango_id,created_by,source)
        values(v_unit.parish_id,v_id,case when p_source='families' then v_item.payer_id end,case when p_source='parishioners' then v_item.payer_id end,
          v_item.amount,coalesce(nullif(p_target->>'starts_on','')::date,current_date),nullif(p_target->>'due_on','')::date,v_unit.id,v_unit.parent_id,auth.uid(),'assigned');
        v_total:=v_total+v_item.amount; v_count:=v_count+1;
      end if;
    end loop;
    if v_target.id is not null then perform public.refresh_campaign_target_source(v_id,v_unit.id); end if;
  end if;
  return jsonb_build_object('status','saved','campaign_id',v_id,'payer_count',v_count,'allocated_total',v_total,
    'target_total',case when p_source in ('families','parishioners') then public.campaign_target_source_sum(v_id,v_unit.id,p_source) else coalesce(v_target.fixed_amount,0) end);
end $$;
revoke all on function public.set_jumuiya_target_allocations(jsonb,text,jsonb) from public,anon;
grant execute on function public.set_jumuiya_target_allocations(jsonb,text,jsonb) to authenticated;

notify pgrst,'reload schema';
