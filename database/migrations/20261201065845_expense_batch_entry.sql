-- Record several expense categories together using one date and one form.
-- Each expense remains its own ledger row and approval request; the SQL call is
-- atomic, so either all lines are saved or none are.
create or replace function public.record_expense_batch(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_batch uuid := nullif(p->>'idempotency_key','')::uuid;
  v_lines jsonb := p->'lines';
  v_line jsonb;
  v_idx bigint;
  v_amount numeric(14,2);
  v_total numeric(14,2) := 0;
  v_result jsonb;
  v_results jsonb := '[]'::jsonb;
  v_parish uuid := public.default_parish_id();
  v_date date := coalesce(nullif(p->>'txn_date','')::date,current_date);
  v_description text;
  v_cat_name text;
begin
  if not public.has_perm('finance.expense.record',null) then
    raise exception 'Huna ruhusa ya kurekodi matumizi' using errcode='42501';
  end if;
  if v_batch is null then raise exception 'Namba ya kundi inahitajika' using errcode='P0001'; end if;
  if jsonb_typeof(v_lines) is distinct from 'array' or coalesce(jsonb_array_length(v_lines),0)<1 or jsonb_array_length(v_lines)>20 then
    raise exception 'Weka angalau matumizi moja, yasiyozidi 20' using errcode='P0001';
  end if;
  if coalesce(nullif(p->>'payment_method',''),'cash') not in ('cash','cheque','bank_transfer','mobile_money') then
    raise exception 'Njia ya malipo si sahihi' using errcode='P0001';
  end if;

  for v_line,v_idx in select value,ordinality from jsonb_array_elements(v_lines) with ordinality loop
    v_amount := round(nullif(v_line->>'amount','')::numeric,2);
    if v_amount is null or v_amount<=0 then raise exception 'Kila matumizi yawe na kiasi zaidi ya sifuri' using errcode='P0001'; end if;
    if nullif(v_line->>'category_id','') is null or not exists(
      select 1 from public.contribution_categories c
      where c.id=(v_line->>'category_id')::uuid and c.parish_id=v_parish and c.kind='expense' and c.is_active
    ) then raise exception 'Chagua aina halali ya matumizi kwa kila mstari' using errcode='P0001'; end if;
    v_total := v_total+v_amount;
  end loop;
  if v_total>1000000000 then raise exception 'Jumla ya matumizi imezidi kiwango kinachoruhusiwa' using errcode='P0001'; end if;
  perform public.assert_period_open(v_parish,v_date);

  for v_line,v_idx in select value,ordinality from jsonb_array_elements(v_lines) with ordinality loop
    select c.name_sw into v_cat_name from public.contribution_categories c where c.id=(v_line->>'category_id')::uuid;
    v_description:=coalesce(nullif(btrim(v_line->>'description'),''),nullif(btrim(p->>'description'),''),v_cat_name);
    v_result:=public.record_expense(jsonb_build_object(
      'parish_id',v_parish,
      'idempotency_key',md5(v_batch::text||':'||v_idx)::uuid,
      'category_id',v_line->>'category_id',
      'amount',v_line->>'amount',
      'txn_date',v_date,
      'description',v_description,
      'payee',p->>'payee',
      'payment_method',coalesce(nullif(p->>'payment_method',''),'cash'),
      'reference_no',p->>'reference_no'
    ));
    v_results:=v_results||jsonb_build_array(v_result);
  end loop;
  return jsonb_build_object('status','pending_approval','batch_id',v_batch,'count',jsonb_array_length(v_lines),'total',v_total,'items',v_results);
end $$;
revoke all on function public.record_expense_batch(jsonb) from public,anon;
grant execute on function public.record_expense_batch(jsonb) to authenticated;

notify pgrst,'reload schema';
