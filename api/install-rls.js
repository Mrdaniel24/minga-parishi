'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { Client } = require('pg');

const MIGRATION_ID = 'parokia_ifastnet_rls_v1';
const CHECKSUM = '2e8f76eb568d129d3eae23e1b669ac3688e5df431c7ff2dea8ade88090d65c1b';
const SQL_FILE = path.join(__dirname, '.ifastnet-rls.sql');
const json = (res, status, body) => {
  res.statusCode = status;
  res.setHeader('Content-Type', 'application/json; charset=utf-8');
  res.setHeader('Cache-Control', 'no-store');
  res.end(JSON.stringify(body));
};
function authorized(req) {
  const expected = process.env.IFASTNET_MCP_BRIDGE_TOKEN || '';
  const supplied = String(req.headers.authorization || '').replace(/^Bearer\s+/i, '');
  if (!expected || !supplied) return false;
  const a = Buffer.from(expected), b = Buffer.from(supplied);
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}
module.exports = async (req, res) => {
  if (req.method !== 'POST') { res.setHeader('Allow', 'POST'); return json(res, 405, { error: 'POST pekee.' }); }
  if (!authorized(req)) return json(res, 401, { error: 'Ruhusa haijathibitishwa.' });
  let sql;
  try { sql = fs.readFileSync(SQL_FILE, 'utf8'); } catch { return json(res, 503, { error: 'Faili la sera halipo.' }); }
  if (!sql.startsWith('-- PAROKIA_IFASTNET_RLS_V1')) return json(res, 400, { error: 'Faili la sera halijatambuliwa.' });
  if (crypto.createHash('sha256').update(sql).digest('hex') !== CHECKSUM) return json(res, 400, { error: 'Checksum ya sera haijathibitishwa.' });
  const client = new Client({ host: process.env.PGHOST, port: Number(process.env.PGPORT || 5432), database: process.env.PGDATABASE, user: process.env.PGUSER, password: process.env.PGPASSWORD, connectionTimeoutMillis: 15000, statement_timeout: 180000, query_timeout: 190000 });
  try {
    await client.connect();
    await client.query('begin');
    const exists = await client.query('select checksum from public._parokia_schema_migrations where id=$1', [MIGRATION_ID]);
    if (exists.rowCount) {
      if (exists.rows[0].checksum !== CHECKSUM) throw new Error('Checksum ya sera zilizopo inatofautiana.');
      await client.query('rollback');
      return json(res, 200, { installed: true, alreadyInstalled: true });
    }
    await client.query(sql);
    const counts = await client.query(`select count(*)::int as protected_tables from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r' and c.relrowsecurity`);
    const policies = await client.query(`select count(*)::int as count from pg_policies where schemaname='public'`);
    await client.query('insert into public._parokia_schema_migrations(id,checksum) values($1,$2)', [MIGRATION_ID, CHECKSUM]);
    await client.query('commit');
    return json(res, 200, { installed: true, protectedTables: counts.rows[0].protected_tables, policies: policies.rows[0].count });
  } catch (e) {
    await client.query('rollback').catch(() => {});
    const code = String(e.code || 'DB_ERROR'), detail = String(e.message || '').slice(0, 220);
    console.error('Parokia RLS migration failed:', code, detail);
    return json(res, 400, { error: 'Sera za ruhusa hazikuweza kuwekwa; mabadiliko yamerudishwa nyuma.', code, detail });
  } finally { await client.end().catch(() => {}); }
};
