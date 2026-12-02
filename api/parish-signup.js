'use strict';

const crypto = require('node:crypto');
const { getAuthPool } = require('./db');
const auth = require('./auth');

const attempts = new Map();
const json = (res, status, data) => {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(data));
};
const clean = (value, max = 160) => String(value || '').trim().replace(/\s+/g, ' ').slice(0, max);
const canonical = value => clean(value, 160).toLocaleLowerCase('sw-TZ');
const normalizePhone = value => {
  let digits = String(value || '').replace(/\D/g, '');
  if (/^0[67]\d{8}$/.test(digits)) digits = `255${digits.slice(1)}`;
  else if (/^[67]\d{8}$/.test(digits)) digits = `255${digits}`;
  return /^255[67]\d{8}$/.test(digits) ? `+${digits}` : null;
};
const validEmail = value => !value || /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value);

function limited(req) {
  const now = Date.now();
  const forwarded = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
  const ip = String(req.headers['x-real-ip'] || forwarded || req.socket?.remoteAddress || 'unknown').slice(0, 80);
  const previous = (attempts.get(ip) || []).filter(at => now - at < 60 * 60 * 1000);
  if (previous.length >= 6) return true;
  previous.push(now);
  attempts.set(ip, previous);
  if (attempts.size > 4000) {
    for (const [key, values] of attempts) if (!values.some(at => now - at < 60 * 60 * 1000)) attempts.delete(key);
  }
  return false;
}

module.exports = async (req, res) => {
  const url = new URL(req.url || '/', 'https://parokia.focustec.co.tz');
  if (req.method === 'GET') {
    const name = clean(url.searchParams.get('name'), 160);
    if (name.length < 3) return json(res, 200, { available: false, message: 'Andika jina la parokia.' });
    try {
      const { rows } = await getAuthPool().query(
        `select exists(select 1 from public.parishes where lower(regexp_replace(btrim(official_name),'\\s+',' ','g'))=$1) as exists`,
        [canonical(name)],
      );
      const available = !rows[0].exists;
      return json(res, 200, { available, message: available ? 'Jina linapatikana.' : 'Parokia yenye jina hili tayari imesajiliwa.' });
    } catch {
      return json(res, 503, { error: 'Ukaguzi wa jina haukupatikana. Jaribu tena.' });
    }
  }
  if (req.method !== 'POST') { res.setHeader('Allow', 'GET, POST'); return json(res, 405, { error: 'Njia hii haipatikani.' }); }
  if (limited(req)) return json(res, 429, { error: 'Majaribio mengi ya usajili. Subiri kidogo kisha jaribu tena.' });

  const body = req.body && typeof req.body === 'object' ? req.body : {};
  const parishName = clean(body.parish_name, 160);
  const adminName = clean(body.admin_name, 120);
  const phone = normalizePhone(body.phone);
  const password = String(body.password || '');
  const plan = String(body.plan || '');
  const cycle = body.billing_cycle === 'yearly' ? 'yearly' : 'monthly';
  const parishPhone = body.parish_phone ? normalizePhone(body.parish_phone) : phone;
  const email = clean(body.email, 180).toLowerCase();
  const diocese = clean(body.diocese, 120);
  const region = clean(body.region, 100);
  const district = clean(body.district, 100);
  const postalAddress = clean(body.postal_address, 180);
  const physicalAddress = clean(body.physical_address, 220);
  const units = Array.isArray(body.kigangos) ? body.kigangos : [];

  if (parishName.length < 3) return json(res, 400, { error: 'Andika jina kamili la parokia.' });
  if (!adminName) return json(res, 400, { error: 'Andika jina lako kamili.' });
  if (!phone) return json(res, 400, { error: 'Andika namba ya simu ya Tanzania inayoanza 06 au 07.' });
  if (body.parish_phone && !parishPhone) return json(res, 400, { error: 'Namba ya simu ya parokia si sahihi.' });
  if (!validEmail(email)) return json(res, 400, { error: 'Barua pepe si sahihi.' });
  if (password.length < 8 || password.length > 200) return json(res, 400, { error: 'Nenosiri liwe na angalau herufi 8.' });
  if (!['demo', 'parish', 'ai'].includes(plan)) return json(res, 400, { error: 'Chagua kifurushi cha kuanzia.' });
  if (units.length > 60) return json(res, 400, { error: 'Unaweza kuongeza vigango 60 kwa sasa; vilivyobaki utaongeza baada ya kuingia.' });

  const names = new Set();
  const cleanUnits = [];
  for (const [index, raw] of units.entries()) {
    const name = clean(raw?.name, 120);
    if (!name) continue;
    const key = canonical(name);
    if (names.has(key)) return json(res, 400, { error: `Jina la kigango “${name}” limejirudia.` });
    names.add(key);
    const communities = Array.isArray(raw?.jumuiyas) ? raw.jumuiyas.map(value => clean(value, 120)).filter(Boolean) : [];
    if (communities.length > 80) return json(res, 400, { error: `Jumuiya za ${name} zimezidi kikomo.` });
    const communityKeys = new Set();
    for (const community of communities) {
      const communityKey = canonical(community);
      if (communityKeys.has(communityKey)) return json(res, 400, { error: `Jina la jumuiya “${community}” limejirudia chini ya ${name}.` });
      communityKeys.add(communityKey);
    }
    cleanUnits.push({ name, communities, ordinal: index + 1 });
  }

  let passwordHash;
  try { passwordHash = await auth._internals.passwordHash(password); }
  catch { return json(res, 503, { error: 'Usajili haupatikani kwa sasa.' }); }

  const pool = getAuthPool();
  const client = await pool.connect().catch(() => null);
  if (!client) return json(res, 503, { error: 'Muunganisho haupatikani. Jaribu tena baada ya muda.' });
  let user;
  try {
    await client.query('begin');
    const parishKey = canonical(parishName);
    await client.query('select pg_advisory_xact_lock(hashtextextended($1,0))', [parishKey]);
    const duplicateParish = await client.query(
      `select 1 from public.parishes where lower(regexp_replace(btrim(official_name),'\\s+',' ','g'))=$1 limit 1`, [parishKey],
    );
    if (duplicateParish.rowCount) {
      await client.query('rollback');
      return json(res, 409, { error: 'Parokia yenye jina hili tayari ipo kwenye mfumo. Hakiki jina au wasiliana na ofisi.' });
    }
    await client.query('select pg_advisory_xact_lock(hashtextextended($1,0))', [`signup-phone:${phone.replace(/\D/g, '')}`]);
    const duplicatePhone = await client.query(
      `select 1 from auth.users where regexp_replace(coalesce(phone,''),'[^0-9]','','g')=$1 limit 1`,
      [phone.replace(/\D/g, '')],
    );
    if (duplicatePhone.rowCount) {
      await client.query('rollback');
      return json(res, 409, { error: 'Namba hii tayari ina akaunti. Ingia kwenye akaunti yako au tumia namba nyingine.' });
    }
    const parishId = crypto.randomUUID();
    const userId = crypto.randomUUID();
    const sessionUser = await client.query(
      `insert into auth.users(id,aud,role,phone,encrypted_password,raw_user_meta_data)
       values($1,'authenticated','authenticated',$2,$3,$4::jsonb)
       returning id,email,phone,email_confirmed_at,phone_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at`,
      [userId, phone, passwordHash, JSON.stringify({ full_name: adminName, phone })],
    );
    user = sessionUser.rows[0];
    await client.query(
      `insert into public.profiles(id,full_name,phone) values($1,$2,$3)
       on conflict(id) do update set full_name=excluded.full_name,phone=excluded.phone,updated_at=now()`,
      [userId, adminName, phone.replace(/\D/g, '')],
    );
    const code = `PAR-${crypto.randomBytes(3).toString('hex').toUpperCase()}`;
    await client.query(
      `insert into public.parishes(id,code,official_name,short_name,diocese,region,district,postal_address,physical_address,phone,email)
       values($1,$2,$3,$3,$4,$5,$6,$7,$8,$9,$10)`,
      [parishId, code, parishName, diocese || null, region || null, district || null, postalAddress || null, physicalAddress || null, parishPhone, email || null],
    );
    await client.query(
      `insert into public.parish_user_roles(user_id,parish_id,role_code,org_unit_id,granted_by)
       values($1,$2,'parish_admin',null,$1)`, [userId, parishId],
    );
    for (const unit of cleanUnits) {
      const unitId = crypto.randomUUID();
      await client.query(
        `insert into public.org_units(id,parish_id,parent_id,unit_type,name,official_name,ordinal,is_active)
         values($1,$2,null,'kigango',$3,$3,$4,true)`, [unitId, parishId, unit.name, unit.ordinal],
      );
      for (const [communityIndex, community] of unit.communities.entries()) {
        await client.query(
          `insert into public.org_units(parish_id,parent_id,unit_type,name,official_name,ordinal,is_active)
           values($1,$2,'jumuiya',$3,$3,$4,true)`, [parishId, unitId, community, communityIndex + 1],
        );
      }
    }
    const status = plan === 'demo' ? 'active' : 'trialing';
    const endsAt = plan === 'demo' ? null : new Date(Date.now() + 14 * 86400000);
    await client.query(
      `insert into public.parish_subscriptions(parish_id,plan_code,status,billing_cycle,starts_at,ends_at,notes)
       values($1,$2,$3,$4,now(),$5,$6)`,
      [parishId, plan, status, cycle, endsAt, plan === 'demo' ? 'Usajili wa kuonyesha mfumo' : 'Majaribio ya siku 14; hakuna malipo yaliyopokelewa'],
    );
    await client.query(
      `insert into public.parish_subscription_events(parish_id,new_plan_code,new_status,billing_cycle,starts_at,ends_at,changed_by,note)
       values($1,$2,$3,$4,now(),$5,$6,$7)`,
      [parishId, plan, status, cycle, endsAt, userId, plan === 'demo' ? 'Akaunti ya demo imefunguliwa' : 'Jaribio la siku 14 limeanza bila malipo'],
    );
    await client.query('commit');
    const session = await auth._internals.createSession(user);
    return json(res, 201, { ok: true, parish_id: parishId, session, plan_code: plan });
  } catch (error) {
    await client.query('rollback').catch(() => {});
    if (error.code === '23505') return json(res, 409, { error: 'Jina la parokia au namba ya simu tayari limesajiliwa.' });
    console.error('Parish signup failed:', String(error.code || 'SIGNUP_ERROR'));
    return json(res, 500, { error: 'Usajili haujakamilika. Hakiki taarifa kisha jaribu tena.' });
  } finally {
    client.release();
  }
};
