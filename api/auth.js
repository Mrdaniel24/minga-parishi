'use strict';

const crypto = require('node:crypto');
const { promisify } = require('node:util');
const { transaction, getAuthPool } = require('./db');
const { provider, sendChunk } = require('./_sms-provider');
const scrypt = promisify(crypto.scrypt);
const ACCESS_SECONDS = 60 * 60;
const REFRESH_DAYS = 30;
const json = (res, status, body) => {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(body));
};
const fail = (status, message, code = 'auth_error') => Object.assign(new Error(message), { status, code });
function secret() {
  const value = process.env.WEB_AUTH_SECRET;
  if (!value) throw fail(503, 'Huduma ya kuingia haijakamilika kwenye server.');
  return value;
}
function b64(value) { return Buffer.from(JSON.stringify(value)).toString('base64url'); }
function sign(payload) {
  const head = b64({ alg: 'HS256', typ: 'JWT' });
  const body = b64(payload);
  const unsigned = `${head}.${body}`;
  const signature = crypto.createHmac('sha256', secret()).update(unsigned).digest('base64url');
  return `${unsigned}.${signature}`;
}
function decode(token) {
  const parts = String(token || '').split('.');
  if (parts.length !== 3) throw fail(401, 'Ingia tena ili kuendelea.', 'invalid_token');
  const expected = crypto.createHmac('sha256', secret()).update(`${parts[0]}.${parts[1]}`).digest();
  let supplied;
  try { supplied = Buffer.from(parts[2], 'base64url'); } catch { throw fail(401, 'Ingia tena ili kuendelea.', 'invalid_token'); }
  if (expected.length !== supplied.length || !crypto.timingSafeEqual(expected, supplied)) throw fail(401, 'Ingia tena ili kuendelea.', 'invalid_token');
  let payload;
  try { payload = JSON.parse(Buffer.from(parts[1], 'base64url').toString('utf8')); } catch { throw fail(401, 'Ingia tena ili kuendelea.', 'invalid_token'); }
  if (payload.iss !== 'parokia.focustec.co.tz' || payload.aud !== 'authenticated' || !payload.sub || !payload.sid || Number(payload.exp) <= Math.floor(Date.now() / 1000)) {
    throw fail(401, 'Ingia tena ili kuendelea.', 'invalid_token');
  }
  return payload;
}
async function bearer(req) {
  const token = String(req.headers.authorization || '').replace(/^Bearer\s+/i, '');
  if (!token) throw fail(401, 'Ingia kwanza.', 'missing_token');
  const payload = decode(token);
  const active = await getAuthPool().query('select 1 from auth.web_sessions where id=$1 and user_id=$2 and revoked_at is null and expires_at>now()', [payload.sid, payload.sub]);
  if (!active.rowCount) throw fail(401, 'Kikao kimeisha. Ingia tena.', 'session_expired');
  return { token, payload, userId: payload.sub };
}
function accessToken(user, sid) {
  const now = Math.floor(Date.now() / 1000);
  return sign({ iss: 'parokia.focustec.co.tz', aud: 'authenticated', role: 'authenticated', sub: user.id, sid, email: user.email || undefined, iat: now, exp: now + ACCESS_SECONDS });
}
function publicUser(row) {
  return { id: row.id, aud: 'authenticated', role: 'authenticated', email: row.email || undefined, phone: row.phone || undefined,
    email_confirmed_at: row.email_confirmed_at || undefined, phone_confirmed_at: row.phone_confirmed_at || undefined,
    created_at: row.created_at, updated_at: row.updated_at, app_metadata: row.raw_app_meta_data || {}, user_metadata: row.raw_user_meta_data || {} };
}
async function passwordHash(password) {
  const salt = crypto.randomBytes(16);
  const hash = await scrypt(password, salt, 64, { N: 16384, r: 8, p: 1 });
  return `scrypt$16384$8$1$${salt.toString('base64url')}$${Buffer.from(hash).toString('base64url')}`;
}
async function passwordMatches(password, encoded) {
  const [kind, n, r, p, saltText, hashText] = String(encoded || '').split('$');
  if (kind !== 'scrypt' || !saltText || !hashText) return false;
  const salt = Buffer.from(saltText, 'base64url'), expected = Buffer.from(hashText, 'base64url');
  const actual = Buffer.from(await scrypt(password, salt, expected.length, { N: Number(n), r: Number(r), p: Number(p) }));
  return actual.length === expected.length && crypto.timingSafeEqual(actual, expected);
}
function sessionPayload(user, sid, refreshToken) {
  const expiresAt = Math.floor(Date.now() / 1000) + ACCESS_SECONDS;
  return { access_token: accessToken(user, sid), refresh_token: refreshToken, token_type: 'bearer', expires_in: ACCESS_SECONDS, expires_at: expiresAt, user: publicUser(user) };
}
function bodyOf(req) {
  if (req.body && typeof req.body === 'object' && !Buffer.isBuffer(req.body)) return req.body;
  try { return JSON.parse(String(req.body || '{}')); } catch { return {}; }
}
function normalizePhone(value) {
  let digits = String(value || '').replace(/\D/g, '');
  if (/^0[67]\d{8}$/.test(digits)) digits = `255${digits.slice(1)}`;
  else if (/^[67]\d{8}$/.test(digits)) digits = `255${digits}`;
  return /^255[67]\d{8}$/.test(digits) ? `+${digits}` : null;
}
async function createSession(user) {
  const refresh = crypto.randomBytes(48).toString('base64url');
  const expires = new Date(Date.now() + REFRESH_DAYS * 86400000);
  const result = await getAuthPool().query('insert into auth.web_sessions(user_id,refresh_token_hash,expires_at) values($1,$2,$3) returning id',
    [user.id, crypto.createHash('sha256').update(refresh).digest('hex'), expires]);
  await getAuthPool().query('update auth.users set last_sign_in_at=now() where id=$1', [user.id]);
  return sessionPayload(user, result.rows[0].id, refresh);
}
async function handleToken(req, res, url) {
  const body = bodyOf(req), grant = url.searchParams.get('grant_type');
  if (grant === 'password') {
    const login = String(body.email || body.phone || '').trim().toLowerCase(), password = String(body.password || '');
    if (!login || !password || password.length > 200) return json(res, 400, { error: 'invalid_grant', code: 'invalid_credentials', msg: 'Namba ya simu au nenosiri si sahihi.' });
    const rows = await getAuthPool().query(`select id,email,phone,encrypted_password,email_confirmed_at,phone_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at
      from auth.users where lower(email)=lower($1) or regexp_replace(coalesce(phone,''),'[^0-9]','','g')=regexp_replace($1,'[^0-9]','','g') limit 1`, [login]);
    const user = rows.rows[0];
    const good = user && user.encrypted_password && await passwordMatches(password, user.encrypted_password);
    if (!good) return json(res, 400, { error: 'invalid_grant', code: 'invalid_credentials', msg: 'Namba ya simu au nenosiri si sahihi.' });
    if (user.email && !user.email_confirmed_at && !user.phone_confirmed_at && !String(user.email).endsWith('@simu.parokia.local')) return json(res, 400, { error: 'invalid_grant', code: 'email_not_confirmed', msg: 'Barua pepe haijathibitishwa.' });
    return json(res, 200, await createSession(user));
  }
  if (grant === 'refresh_token') {
    const refresh = String(body.refresh_token || ''), digest = crypto.createHash('sha256').update(refresh).digest('hex');
    if (refresh.length < 32) return json(res, 400, { error: 'invalid_grant', code: 'invalid_refresh_token', msg: 'Kikao kimeisha. Ingia tena.' });
    const client = await getAuthPool().connect();
    try {
      await client.query('begin');
      const row = (await client.query(`select s.id,s.user_id,u.id,u.email,u.phone,u.email_confirmed_at,u.phone_confirmed_at,u.raw_app_meta_data,u.raw_user_meta_data,u.created_at,u.updated_at
        from auth.web_sessions s join auth.users u on u.id=s.user_id where s.refresh_token_hash=$1 and s.revoked_at is null and s.expires_at>now() for update`, [digest])).rows[0];
      if (!row) { await client.query('rollback'); return json(res, 400, { error: 'invalid_grant', code: 'invalid_refresh_token', msg: 'Kikao kimeisha. Ingia tena.' }); }
      const next = crypto.randomBytes(48).toString('base64url'), nextHash = crypto.createHash('sha256').update(next).digest('hex');
      await client.query('update auth.web_sessions set refresh_token_hash=$1 where id=$2', [nextHash, row.id]);
      await client.query('commit');
      const user = { ...row, id: row.user_id };
      return json(res, 200, sessionPayload(user, row.id, next));
    } catch (error) { await client.query('rollback').catch(() => {}); throw error; } finally { client.release(); }
  }
  return json(res, 400, { error: 'unsupported_grant_type' });
}

async function handleOtp(req, res) {
  const auth = await bearer(req), body = bodyOf(req), purpose = String(body.type || 'phone_change');
  const phone = normalizePhone(body.phone);
  if (purpose !== 'phone_change' || !phone) return json(res, 400, { error: { message: 'Aina ya uthibitisho au namba ya simu si sahihi.' } });
  const prov = provider();
  if (!prov) return json(res, 503, { error: { message: 'Mtoa huduma wa SMS hajawekwa kwenye server.' } });
  const code = String(crypto.randomInt(0, 1000000)).padStart(6, '0');
  const codeHash = crypto.createHmac('sha256', secret()).update(`${auth.userId}:${phone}:${code}`).digest('hex');
  await getAuthPool().query(`insert into auth.web_otp_challenges(user_id,phone,purpose,code_hash,expires_at)
    values($1,$2,$3,$4,now()+interval '10 minutes')`, [auth.userId, phone, purpose, codeHash]);
  const sent = await sendChunk(prov, `Msimbo wa kuthibitisha namba yako ya Parokia ni ${code}. Utatumika kwa dakika 10.`, [phone.replace(/\D/g, '')]);
  if (!sent.ok) return json(res, 502, { error: { message: 'SMS ya uthibitisho haikutumwa. Jaribu tena.' } });
  return json(res, 200, { user: { id: auth.userId, new_phone: phone } });
}

async function handleVerify(req, res) {
  const auth = await bearer(req), body = bodyOf(req), phone = normalizePhone(body.phone), code = String(body.token || ''), purpose = String(body.type || 'phone_change');
  if (!phone || !/^\d{6}$/.test(code) || purpose !== 'phone_change') return json(res, 400, { error: { message: 'Weka msimbo wa tarakimu 6 tuliotuma.' } });
    const client = await getAuthPool().connect();
  try {
    await client.query('begin');
    const row = (await client.query(`select id,code_hash from auth.web_otp_challenges where user_id=$1 and phone=$2 and purpose=$3 and used_at is null and expires_at>now() and attempts<5 order by created_at desc limit 1 for update`, [auth.userId, phone, purpose])).rows[0];
    const hash = crypto.createHmac('sha256', secret()).update(`${auth.userId}:${phone}:${code}`).digest('hex');
    if (!row || !crypto.timingSafeEqual(Buffer.from(row.code_hash), Buffer.from(hash))) {
      if (row) await client.query('update auth.web_otp_challenges set attempts=attempts+1 where id=$1', [row.id]);
      await client.query('rollback');
      return json(res, 400, { error: { message: 'Msimbo si sahihi au muda wake umeisha.' } });
    }
    await client.query('update auth.web_otp_challenges set used_at=now() where id=$1', [row.id]);
    await client.query('update auth.users set phone=$1,phone_confirmed_at=now(),updated_at=now() where id=$2', [phone, auth.userId]);
    await transaction(auth.userId, tx => tx.query('update public.profiles set phone=$1 where id=$2', [phone.replace(/\D/g, ''), auth.userId]));
    await client.query('commit');
    const u=(await getAuthPool().query('select id,email,phone,email_confirmed_at,phone_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at from auth.users where id=$1',[auth.userId])).rows[0];
    return json(res, 200, { user: publicUser(u), session: null });
  } catch (error) { await client.query('rollback').catch(()=>{}); throw error; } finally { client.release(); }
}

module.exports = async (req, res) => {
  const url = new URL(req.url, 'http://localhost'), endpoint = String(req.apiPath || url.pathname).replace(/^\/auth\/v1\/?/, '');
  try {
    if (endpoint === 'token' && req.method === 'POST') return await handleToken(req, res, url);
    if (endpoint === 'user' && req.method === 'GET') {
      const auth = await bearer(req);
      const user = (await getAuthPool().query(`select id,email,phone,email_confirmed_at,phone_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at from auth.users where id=$1`, [auth.userId])).rows[0];
      return user ? json(res, 200, publicUser(user)) : json(res, 401, { code: 401, msg: 'invalid JWT' });
    }
    if (endpoint === 'logout' && req.method === 'POST') {
      const auth = await bearer(req);
      await getAuthPool().query('update auth.web_sessions set revoked_at=now() where id=$1', [auth.payload.sid]);
      res.statusCode=204; res.setHeader('Cache-Control','no-store'); return res.end();
    }
    if (endpoint === 'user' && ['PUT','PATCH'].includes(req.method)) {
      const auth = await bearer(req), body=bodyOf(req);
      const user=(await getAuthPool().query('select * from auth.users where id=$1',[auth.userId])).rows[0];
      if(!user)return json(res,401,{code:401,msg:'invalid JWT'});
      if(body.password!==undefined){const password=String(body.password);if(password.length<8||password.length>200)return json(res,400,{error:{message:'Nenosiri liwe na angalau herufi 8.'}});await getAuthPool().query('update auth.users set encrypted_password=$1,updated_at=now() where id=$2',[await passwordHash(password),auth.userId]);}
      if(body.phone!==undefined){const phone=normalizePhone(body.phone);if(!phone)return json(res,400,{error:{message:'Namba ya simu si sahihi.'}});return await handleOtp(req,res);}
      if(body.data && typeof body.data==='object') await getAuthPool().query(`update auth.users set raw_user_meta_data=coalesce(raw_user_meta_data,'{}'::jsonb)||$1::jsonb,updated_at=now() where id=$2`,[JSON.stringify(body.data),auth.userId]);
      const updated=(await getAuthPool().query(`select id,email,phone,email_confirmed_at,phone_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at from auth.users where id=$1`,[auth.userId])).rows[0];
      return json(res,200,{user:publicUser(updated)});
    }
    if (endpoint === 'verify' && req.method === 'POST') return await handleVerify(req,res);
    return json(res, 404, { msg: 'Njia ya akaunti haipatikani.' });
  } catch (error) {
    console.error('Parokia auth request failed:', String(error.code || error.status || 'AUTH_ERROR'));
    return json(res,error.status||400,{error:{message:error.status?error.message:'Ombi la akaunti halikukamilika.'},code:error.code||'auth_error'});
  }
};

module.exports._internals = { decode, bearer, publicUser, passwordHash, passwordMatches, createSession };
