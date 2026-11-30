import { test, before } from 'node:test';
import assert from 'node:assert/strict';
import { createDb, ids } from './harness.mjs';

let db, I, admin, family, husband, wife;
const parish = "public.default_parish_id()";

before(async () => {
  db = await createDb();
  I = await ids(db);
  admin = await db.user('family-check@t.local', { parishRole: 'parish_admin' });
  const jumuiya = I['org:jumuiya:Clara'];
  db.asAdmin();
  family = await db.val(`insert into public.families (parish_id,family_name,jumuiya_id) values (${parish},'Familia ya Majaribio',$1) returning id`, [jumuiya]);
  husband = await db.val(`insert into public.parishioners (parish_id,full_name,gender,family_id,jumuiya_id,relationship) values (${parish},'Baba wa Majaribio','male',$1,$2,'BABA') returning id`, [family,jumuiya]);
  wife = await db.val(`insert into public.parishioners (parish_id,full_name,gender,family_id,jumuiya_id,relationship) values (${parish},'Mama wa Majaribio','female',$1,$2,'MAMA') returning id`, [family,jumuiya]);
  await db.asAdmin().q('update public.families set head_parishioner_id=$1 where id=$2',[husband,family]);
});

test('marriage requires both named spouses and each spouse to have all three sacraments', async () => {
  const updateMarriage = () => db.as(admin).q(`update public.families set catholic_marriage_status='yes',catholic_marriage_husband_id=$1,catholic_marriage_wife_id=$2,catholic_marriage_on='2026-05-10' where id=$3`,[husband,wife,family]);
  await assert.rejects(updateMarriage(),/Rekodi kwanza Ubatizo/);
  for (const person of [husband,wife]) {
    for (const code of ['baptism','first_communion','confirmation']) {
      await db.as(admin).q(`insert into public.parishioner_sacraments(parishioner_id,sacrament_code,received_on) values($1,$2,'2010-05-10')`,[person,code]);
    }
  }
  await updateMarriage();
  const saved=await db.asAdmin().one("select catholic_marriage_status,catholic_marriage_husband_id,catholic_marriage_wife_id,catholic_marriage_on::text as catholic_marriage_on from public.families where id=$1",[family]);
  assert.deepEqual(saved,{catholic_marriage_status:'yes',catholic_marriage_husband_id:husband,catholic_marriage_wife_id:wife,catholic_marriage_on:'2026-05-10'});
});

test('jumuiya family and member allocations create scoped pledges and refresh their total', async () => {
  const jumuiya=I['org:jumuiya:Clara'], campaign=I['camp:RADIO_MARIA:2026'];
  const target=(source)=>({org_unit_id:jumuiya,campaign_id:campaign,target_source:source,amount:0,starts_on:'2026-01-01',due_on:'2026-12-31'});
  const save=(source,allocations)=>db.as(admin).q('select public.set_jumuiya_target_allocations($1::jsonb,$2,$3::jsonb)',[JSON.stringify(target(source)),source,JSON.stringify(allocations)]);
  await save('families',[{payer_id:family,amount:12500}]);
  let row=await db.asAdmin().one('select ct.target_source,ct.fixed_amount from public.campaign_targets ct where campaign_id=$1 and org_unit_id=$2',[campaign,jumuiya]);
  assert.equal(row.target_source,'families'); assert.equal(Number(row.fixed_amount),12500);
  await save('parishioners',[{payer_id:husband,amount:4000},{payer_id:wife,amount:6000}]);
  row=await db.asAdmin().one('select ct.target_source,ct.fixed_amount from public.campaign_targets ct where campaign_id=$1 and org_unit_id=$2',[campaign,jumuiya]);
  assert.equal(row.target_source,'parishioners'); assert.equal(Number(row.fixed_amount),10000);
  assert.equal(Number(await db.asAdmin().val("select count(*) from public.pledges where campaign_id=$1 and parishioner_id in ($2,$3) and status='active'",[campaign,husband,wife])),2);
  await assert.rejects(save('parishioners',[{payer_id:'00000000-0000-4000-8000-000000000001',amount:10}]),/si hai au hayupo kwenye jumuiya hii/);
});
