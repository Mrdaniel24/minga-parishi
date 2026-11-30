-- Allow a jumuiya contribution total to be distributed across its families.
-- Family amounts are stored as assigned pledges, so existing payment reporting
-- and the dynamic target total continue to use the same ledger records.

create or replace function public.set_jumuiya_family_allocations(
  p_campaign uuid,
  p_jumuiya uuid,
  p_allocations jsonb,
  p_pledged_on date default current_date,
  p_due_on date default null
)
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  v_unit public.org_units;
  v_campaign public.campaigns;
  v_target public.campaign_targets;
  v_item record;
  v_old public.pledges;
  v_received numeric;
  v_total numeric := 0;
  v_count integer := 0;
begin
  if auth.uid() is null then raise exception 'Ingia kwenye mfumo kwanza' using errcode='42501'; end if;
  select * into v_unit from public.org_units where id=p_jumuiya and unit_type='jumuiya' and is_active for update;
  if v_unit.id is null then raise exception 'Chagua jumuiya hai' using errcode='22023'; end if;
  if not public.has_perm('finance.pledge',v_unit.id) then raise exception 'Huna ruhusa ya kupanga michango kwenye jumuiya hii' using errcode='42501'; end if;
  select * into v_campaign from public.campaigns where id=p_campaign and parish_id=v_unit.parish_id and status<>'closed' for update;
  if v_campaign.id is null then raise exception 'Mchango haupo au umefungwa' using errcode='22023'; end if;
  select * into v_target from public.campaign_targets where campaign_id=p_campaign and org_unit_id=p_jumuiya for update;
  if v_target.id is null or v_target.target_source<>'families' then raise exception 'Chagua jumla itokane na mgao wa familia kwanza' using errcode='22023'; end if;
  if jsonb_typeof(p_allocations) is distinct from 'array' then raise exception 'Orodha ya mgao wa familia si sahihi' using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements(p_allocations) as items(item) where nullif(item->>'family_id','') is null or coalesce(item->>'amount','') !~ '^[0-9]+([.][0-9]{1,2})?$') then
    raise exception 'Kagua majina ya familia na kiasi cha mgao' using errcode='22023';
  end if;
  if exists(select 1 from jsonb_array_elements(p_allocations) as items(item) group by item->>'family_id' having count(*)>1) then
    raise exception 'Familia imejirudia kwenye orodha ya mgao' using errcode='22023';
  end if;
  if exists(
    select 1 from jsonb_array_elements(p_allocations) as items(item)
     where not exists(select 1 from public.families f where f.id=(item->>'family_id')::uuid and f.jumuiya_id=p_jumuiya and f.status='active')
  ) then raise exception 'Kuna familia isiyo hai au isiyo kwenye jumuiya hii' using errcode='22023'; end if;

  for v_item in
    select f.id as family_id, f.family_name, (item->>'amount')::numeric as amount
      from jsonb_array_elements(p_allocations) as items(item)
      join public.families f on f.id=(item->>'family_id')::uuid
     where f.jumuiya_id=p_jumuiya and f.status='active'
  loop
    if v_item.amount<0 then raise exception 'Kiasi cha mgao hakiwezi kuwa hasi' using errcode='22023'; end if;
    select * into v_old from public.pledges where campaign_id=p_campaign and family_id=v_item.family_id and status='active' for update;
    if v_old.id is not null then
      select coalesce(sum(a.amount*t.sign),0) into v_received
        from public.payment_allocations a join public.finance_transactions t on t.id=a.transaction_id and t.status='posted'
       where a.pledge_id=v_old.id;
      if v_item.amount=0 then
        if v_received>0 then raise exception 'Familia ya % tayari imelipa TZS %. Weka kiasi kisichopungua kilicholipwa.',v_item.family_name,v_received using errcode='23514'; end if;
        update public.pledges set status='cancelled',status_reason='Mgao wa familia umeondolewa' where id=v_old.id;
      else
        if v_item.amount<v_received then raise exception 'Mgao wa familia ya % hauwezi kuwa chini ya TZS % zilizolipwa.',v_item.family_name,v_received using errcode='23514'; end if;
        update public.pledges set amount=v_item.amount,pledged_on=coalesce(p_pledged_on,current_date),due_on=p_due_on,source='assigned',status_reason='Mgao wa familia umesasishwa' where id=v_old.id;
        v_total:=v_total+v_item.amount; v_count:=v_count+1;
      end if;
    elsif v_item.amount>0 then
      insert into public.pledges(parish_id,campaign_id,family_id,amount,pledged_on,due_on,jumuiya_id,kigango_id,created_by,source)
      values(v_unit.parish_id,p_campaign,v_item.family_id,v_item.amount,coalesce(p_pledged_on,current_date),p_due_on,p_jumuiya,v_unit.parent_id,auth.uid(),'assigned');
      v_total:=v_total+v_item.amount; v_count:=v_count+1;
    end if;
  end loop;

  perform public.refresh_campaign_target_source(p_campaign,p_jumuiya);
  return jsonb_build_object('status','saved','family_count',v_count,'allocated_total',v_total,
    'target_total',public.campaign_target_source_sum(p_campaign,p_jumuiya,'families'));
end $$;
revoke all on function public.set_jumuiya_family_allocations(uuid,uuid,jsonb,date,date) from public,anon;
grant execute on function public.set_jumuiya_family_allocations(uuid,uuid,jsonb,date,date) to authenticated;

notify pgrst,'reload schema';
