'use strict';

// Small PostgREST compatibility layer for the existing browser client. All SQL
// runs as the restricted web role, with RLS claims set inside each transaction.
const { transaction, getPool } = require('./db');
const { promisify } = require('node:util');
const fs = require('node:fs');
const path = require('node:path');
const scrypt = promisify(require('node:crypto').scrypt);
async function passwordHash(password) {
  const crypto = require('node:crypto'), salt = crypto.randomBytes(16);
  const hash = Buffer.from(await scrypt(password, salt, 64, { N:16384, r:8, p:1 }));
  return `scrypt$16384$8$1$${salt.toString('base64url')}$${hash.toString('base64url')}`;
}
const auth = require('./auth');
const IDENT = /^[A-Za-z_][A-Za-z0-9_]*$/;
const ident = value => {
  if (!IDENT.test(value)) throw httpErr(400, 'Jina la sehemu si sahihi.');
  return `"${value}"`;
};
function httpErr(status, message, code = 'PGRST100') { return Object.assign(new Error(message), { status, code }); }
const json = (res, status, data, headers = {}) => {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  for (const [k, v] of Object.entries(headers)) res.setHeader(k, v);
  res.end(data == null ? '' : JSON.stringify(data));
};
const bodyOf = req => Buffer.isBuffer(req.body) ? req.body.toString('utf8') : typeof req.body === 'string' ? req.body : JSON.stringify(req.body || {});
const splitTop = (s, delimiter = ',') => {
  let depth = 0, quote = false, cur = '', out = [];
  for (const ch of s) {
    if (ch === '"') quote = !quote;
    if (!quote && ch === '(') depth++;
    if (!quote && ch === ')') depth--;
    if (!quote && depth === 0 && ch === delimiter) { out.push(cur.trim()); cur = ''; }
    else cur += ch;
  }
  if (cur.trim()) out.push(cur.trim());
  return out.filter(Boolean);
};
const fkCache = new Map();
async function fks() {
  if (fkCache.has('all')) return fkCache.get('all');
  const result = await getPool().query(`select c.conname,tc.relname tbl,a.attname col,tf.relname ref,af.attname refcol
    from pg_constraint c join pg_class tc on tc.oid=c.conrelid join pg_class tf on tf.oid=c.confrelid
    join pg_attribute a on a.attrelid=c.conrelid and a.attnum=c.conkey[1]
    join pg_attribute af on af.attrelid=c.confrelid and af.attnum=c.confkey[1]
    where c.contype='f' and tc.relnamespace='public'::regnamespace`);
  fkCache.set('all', result.rows); return result.rows;
}
async function selectList(table, alias, select) {
  const columns = [];
  for (const item of splitTop(select || '*')) {
    const embed = item.match(/^([A-Za-z_][\w]*)(?:!([\w]+))?\((.*)\)$/s);
    if (!embed) {
      const cast = item.split(':');
      if (cast[0] === '*') columns.push(`${alias}.*`);
      else columns.push(`${alias}.${ident(cast[0])}${cast[1] === 'text' ? '::text' : ''}`);
      continue;
    }
    const [, target, hint, inner] = embed;
    const all = await fks();
    const one = all.filter(f => f.tbl === table && f.ref === target && (!hint || [f.conname, f.col].includes(hint)));
    const many = all.filter(f => f.tbl === target && f.ref === table && (!hint || [f.conname, f.col].includes(hint)));
    if (one.length + many.length !== 1) throw httpErr(400, `Uhusiano wa ${table} na ${target} hauko wazi.`, 'PGRST201');
    const f = one[0] || many[0], child = `${alias}_${target}`;
    const nested = await selectList(target, child, inner);
    if (one.length) columns.push(`(select to_jsonb(x) from (select ${nested} from public.${ident(target)} ${child} where ${child}.${ident(f.refcol)}=${alias}.${ident(f.col)}) x) as ${ident(target)}`);
    else columns.push(`coalesce((select jsonb_agg(to_jsonb(x)) from (select ${nested} from public.${ident(target)} ${child} where ${child}.${ident(f.col)}=${alias}.${ident(f.refcol)}) x),'[]'::jsonb) as ${ident(target)}`);
  }
  return columns.join(', ');
}
function filterSql(column, expression, params, alias) {
  const col = `${alias}.${ident(column)}`;
  const negative = expression.startsWith('not.');
  if (negative) expression = expression.slice(4);
  const dot = expression.indexOf('.'), op = expression.slice(0, dot), value = expression.slice(dot + 1);
  const param = v => { params.push(v); return `$${params.length}`; };
  let sql;
  switch (op) {
    case 'eq': sql = `${col} = ${param(value)}`; break;
    case 'neq': sql = `${col} <> ${param(value)}`; break;
    case 'gt': sql = `${col} > ${param(value)}`; break;
    case 'gte': sql = `${col} >= ${param(value)}`; break;
    case 'lt': sql = `${col} < ${param(value)}`; break;
    case 'lte': sql = `${col} <= ${param(value)}`; break;
    case 'like': sql = `${col}::text like ${param(value.replace(/\*/g, '%'))}`; break;
    case 'ilike': sql = `${col}::text ilike ${param(value.replace(/\*/g, '%'))}`; break;
    case 'is': sql = `${col} is ${value === 'null' ? 'null' : value === 'true' ? 'true' : 'false'}`; break;
    case 'in': {
      const items = value.replace(/^\(|\)$/g, '').split(',').map(v => v.replace(/^"|"$/g, ''));
      sql = items.length ? `${col}::text in (${items.map(param).join(',')})` : 'false'; break;
    }
    default: throw httpErr(400, `Kichujio ${op} hakitumiki.`);
  }
  return negative ? `not (${sql})` : sql;
}
function whereSql(search, params, alias) {
  const clauses = [];
  for (const [key, value] of search) {
    if (['select','order','limit','offset','on_conflict','columns'].includes(key)) continue;
    if (key === 'or') {
      const terms = splitTop(value.replace(/^\(|\)$/g, ''));
      clauses.push(`(${terms.map(term => { const dot = term.indexOf('.'); return filterSql(term.slice(0,dot), term.slice(dot+1), params, alias); }).join(' or ')})`);
    } else clauses.push(filterSql(key, value, params, alias));
  }
  return clauses.length ? ` where ${clauses.join(' and ')}` : '';
}
const typeCache = new Map();
async function colTypes(table) {
  if (typeCache.has(table)) return typeCache.get(table);
  const rows = await getPool().query(`select column_name,data_type from information_schema.columns where table_schema='public' and table_name=$1`, [table]);
  const result = Object.fromEntries(rows.rows.map(row => [row.column_name, row.data_type]));
  if (!Object.keys(result).length) throw httpErr(404, 'Jedwali halipatikani.', 'PGRST205');
  typeCache.set(table, result); return result;
}
const toParam = (value, type) => value !== null && typeof value === 'object' ? (Array.isArray(value) && type === 'ARRAY' ? value : JSON.stringify(value)) : value;
function parseRows(body) { try { return JSON.parse(body || '[]'); } catch { throw httpErr(400, 'Taarifa hazisomeki kama JSON.'); } }

const RPC_ALLOWLIST = new Set();
function collectRpcFiles(dir) {
  if (!fs.existsSync(dir)) return;
  for (const entry of fs.readdirSync(dir,{withFileTypes:true})) {
    const file=path.join(dir,entry.name);
    if(entry.isDirectory()) collectRpcFiles(file);
    else if(entry.isFile()&&entry.name.endsWith('.js')) {
      const source=fs.readFileSync(file,'utf8');
      for(const match of source.matchAll(/(?:P\.)?rpc\(\s*['"]([A-Za-z_][\w]*)['"]/g)) RPC_ALLOWLIST.add(match[1]);
      for(const match of source.matchAll(/\brpc\([^,]+,\s*['"]([A-Za-z_][\w]*)['"]/g)) RPC_ALLOWLIST.add(match[1]);
    }
  }
}
collectRpcFiles(path.join(__dirname,'..','assets','js'));
collectRpcFiles(__dirname);
const PUBLIC_RPC = new Set(['public_signup_families']);
const INTERNAL_RPC = new Set(['consume_registration_attempt','submit_public_family_request']);

// PostgreSQL 13 views execute with their owner's privileges. Scope these seven
// reporting views explicitly in the API instead of assuming base-table RLS will
// filter a view owned by the database administrator.
const viewAccess = (table, a) => {
  const person = `nullif(to_jsonb(${a})->>'parishioner_id','')::uuid`;
  const family = `nullif(to_jsonb(${a})->>'family_id','')::uuid`;
  const org = `coalesce(nullif(to_jsonb(${a})->>'org_unit_id','')::uuid,nullif(to_jsonb(${a})->>'jumuiya_id','')::uuid)`;
  const scopedFinance = `public.has_perm('finance.read') or public.has_perm('finance.read', ${org})`;
  const own = `(${person} is not null and ${person}=public.my_parishioner_id())`;
  const familyContribution = `(${person} is null and ${family} is not null and ${family}=public.my_family_id())`;
  const familyRepresentative = `(${person} is not null and ${family} is not null and ${family}=public.my_family_id() and public.my_family_is_representative())`;
  if (['v_ledger','v_ledger_tree'].includes(table)) return `(${scopedFinance}) or (${own}) or (${familyContribution}) or (${familyRepresentative})`;
  if (table === 'v_pledge_balances') return `(${scopedFinance}) or (${own}) or (${familyContribution})`;
  if (table === 'v_receipt_register') {
    const receiptScope = `coalesce(nullif(to_jsonb(${a})->>'jumuiya_id','')::uuid,nullif(to_jsonb(${a})->>'kigango_id','')::uuid)`;
    return `public.has_perm('finance.read') or public.has_perm('finance.read', ${receiptScope}) or (${own}) or (${familyContribution}) or (${familyRepresentative})`;
  }
  if (['v_account_balances','v_fund_balances','v_campaign_progress'].includes(table)) return `public.has_perm('finance.read')`;
  return null;
};

async function rest(req, res, url, userId, roleClaim = userId ? 'authenticated' : 'anon') {
  const name = decodeURIComponent(url.pathname.replace(/^\/rest\/v1\//, ''));
  const search = url.searchParams, prefer = req.headers.prefer || '', returning = /return=representation/.test(prefer) ? ' returning *' : '';
  if (!name || name.includes('/')) throw httpErr(404, 'Njia ya data haipatikani.');
  if (name.startsWith('rpc/')) {
    const fn = name.slice(4); ident(fn);
    const publicSignup = !userId && fn === 'public_signup_families';
    const trustedInternal = !userId && roleClaim === 'service_role' && INTERNAL_RPC.has(fn);
    if ((!userId && !publicSignup && !trustedInternal) || (userId && !RPC_ALLOWLIST.has(fn))) throw httpErr(404,'Huduma ya database haipatikani.','PGRST202');
    let args = req.method === 'GET' || req.method === 'HEAD' ? Object.fromEntries(search) : parseRows(bodyOf(req));
    if (!args || Array.isArray(args) || typeof args !== 'object') throw httpErr(400, 'Vigezo vya ombi si sahihi.');
    // The legacy SQL account-creation functions remain useful, but PostgreSQL
    // on this shared host has no pgcrypto. Hash secrets in Node before calling.
    args = { ...args };
    if (fn === 'admin_create_user' && args.p && typeof args.p === 'object') {
      args.p = { ...args.p };
      if (typeof args.p.password === 'string') args.p.password = await passwordHash(args.p.password);
    } else if (fn === 'admin_set_password' && typeof args.p_password === 'string') {
      args.p_password = await passwordHash(args.p_password);
    } else if (fn === 'submit_public_family_request' && args.p && Array.isArray(args.p.members)) {
      args.p = { ...args.p, members: await Promise.all(args.p.members.map(async member => ({
        ...member, ...(typeof member.password === 'string' ? { password: await passwordHash(member.password) } : {}),
      }))) };
    }
    // Names are parameterized; PostgreSQL grants and function security govern access.
    const keys = Object.keys(args), params = keys.map(k => toParam(args[k], Array.isArray(args[k]) ? 'ARRAY' : null));
    const meta = await getPool().query(`select p.proretset,pg_get_function_result(p.oid) result from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname=$1 limit 1`, [fn]);
    if (!meta.rowCount) throw httpErr(404, 'Huduma ya database haipatikani.', 'PGRST202');
    const call = `public.${ident(fn)}(${keys.map((key,i) => `${ident(key)} => $${i+1}`).join(',')})`;
    const sql = meta.rows[0].proretset ? `select * from ${call}` : `select ${call} as ${ident(fn)}`;
    const result = await transaction(userId, client => client.query(sql, params), publicSignup || trustedInternal ? 'service_role' : roleClaim);
    const data = !meta.rows[0].proretset ? result.rows[0]?.[fn] ?? null : result.rows;
    return json(res, 200, data);
  }
  const table = name, alias = 't', types = await colTypes(table);
  if (req.method === 'GET' || req.method === 'HEAD') {
    const params = [], baseWhere = whereSql(search, params, alias), access = viewAccess(table, alias);
    const where = access ? `${baseWhere ? baseWhere + ' and ' : ' where '}(${access})` : baseWhere;
    let sql = `select ${await selectList(table, alias, search.get('select'))} from public.${ident(table)} ${alias}${where}`;
    if (search.getAll('order').length) sql += ` order by ${search.getAll('order').flatMap(item=>splitTop(item)).map(item => {
      const [column,...mods] = item.split('.');
      return `${alias}.${ident(column)}${mods.includes('desc')?' desc':' asc'}${mods.includes('nullsfirst')?' nulls first':mods.includes('nullslast')?' nulls last':''}`;
    }).join(',')}`;
    const range = String(req.headers.range || req.headers.Range || '').match(/^(\d+)-(\d+)$/);
    const rangeStart = range ? Number(range[1]) : null;
    if (search.has('limit')) sql += ` limit ${Math.max(0,Math.min(10000,Number(search.get('limit'))||0))}`;
    else if (range) sql += ` limit ${Math.min(10000,Math.max(0,Number(range[2])-Number(range[1])+1))}`;
    if (search.has('offset')) sql += ` offset ${Math.max(0,Number(search.get('offset'))||0)}`;
    else if (range) sql += ` offset ${rangeStart}`;
    const exact = /count=exact/.test(prefer);
    const countSql = exact ? `select count(*)::int n from public.${ident(table)} ${alias}${where}` : null;
    const result = await transaction(userId, async client => ({
      rows:(await client.query(sql,params)).rows,
      count:countSql?(await client.query(countSql,params)).rows[0].n:null,
    }), roleClaim);
    const headers = exact ? {'Content-Range':`0-${Math.max(0,result.rows.length-1)}/${result.count}`} : {};
    if ((req.headers.accept||'').includes('vnd.pgrst.object')) {
      if (result.rows.length!==1) return json(res,406,{code:'PGRST116',message:'Ombi limetarajia rekodi moja.'},headers);
      return json(res,200,result.rows[0],headers);
    }
    return json(res,200,result.rows,headers);
  }
  if (req.method === 'POST') {
    let rows = parseRows(bodyOf(req)); if (!Array.isArray(rows)) rows=[rows];
    if (!rows.length || rows.length>1000 || rows.some(row => !row || typeof row!=='object' || Array.isArray(row))) throw httpErr(400,'Taarifa za kuingiza si sahihi.');
    const columns=[...new Set(rows.flatMap(row=>Object.keys(row)))];
    if (!columns.length || columns.some(c=>!Object.hasOwn(types,c))) throw httpErr(400,'Safu haipo kwenye jedwali.');
    const params=[];
    const values=rows.map(row=>`(${columns.map(col=>{params.push(toParam(row[col],types[col]));return `$${params.length}`;}).join(',')})`).join(',');
    let sql=`insert into public.${ident(table)} (${columns.map(ident).join(',')}) values ${values}`;
    if (search.get('on_conflict')) {
      const conflict=search.get('on_conflict').split(',').map(ident).join(',');
      sql += /ignore-duplicates/.test(prefer) ? ` on conflict (${conflict}) do nothing` : ` on conflict (${conflict}) do update set ${columns.map(c=>`${ident(c)}=excluded.${ident(c)}`).join(',')}`;
    }
    const result=await transaction(userId,client=>client.query(sql+returning,params),roleClaim);
    return json(res,201,returning?result.rows:null);
  }
  if (req.method === 'PATCH') {
    const patch=parseRows(bodyOf(req)); if (!patch || Array.isArray(patch) || typeof patch!=='object' || !Object.keys(patch).length) throw httpErr(400,'Taarifa za kusasisha si sahihi.');
    const params=[],sets=Object.entries(patch).map(([col,value])=>{if(!Object.hasOwn(types,col))throw httpErr(400,'Safu haipo kwenye jedwali.');params.push(toParam(value,types[col]));return `${ident(col)}=$${params.length}`;});
    const where=whereSql(search,params,alias);
    const result=await transaction(userId,client=>client.query(`update public.${ident(table)} ${alias} set ${sets.join(',')}${where}${returning}`,params),roleClaim);
    return json(res,200,returning?result.rows:null);
  }
  if (req.method === 'DELETE') {
    const params=[],where=whereSql(search,params,alias);
    const result=await transaction(userId,client=>client.query(`delete from public.${ident(table)} ${alias}${where}${returning}`,params),roleClaim);
    return json(res,200,returning?result.rows:null);
  }
  throw httpErr(405,'Njia hii haipatikani.');
}

async function handle(req,res,url) {
  try {
    let userId=null;
    if (req.headers.authorization) userId=(await auth._internals.authenticateToken(req)).userId;
    await rest(req,res,url,userId,userId?'authenticated':'anon');
  } catch(error) {
    console.error('PostgREST request failed:',String(error.code||error.status||'DB_ERROR'));
    json(res,error.status||400,{code:error.code||'P0001',message:error.status?error.message:'Ombi la database halikukamilika.',details:error.detail||null,hint:error.hint||null});
  }
}
module.exports = handle;
module.exports.rpcCount = RPC_ALLOWLIST.size;
module.exports.run = async (method, path, userId, body, headers = {}, options = {}) => {
  const req={method,body,headers,url:path};
  const res={statusCode:200,headers:{},setHeader(k,v){this.headers[k]=v;},end(value){this.body=value;}};
  await rest(req,res,new URL(path,'http://internal'),userId,options.roleClaim || (userId?'authenticated':'anon'));
  const data=res.body?JSON.parse(res.body):null;
  if(res.statusCode>=400) throw Object.assign(new Error(data?.message||'Database ombi halikukamilika.'),{status:res.statusCode,code:data?.code});
  return {data,status:res.statusCode,headers:res.headers};
};
