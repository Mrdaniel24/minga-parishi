'use strict';

const crypto = require('node:crypto');
const { Client } = require('pg');

const SETUP_ID = 'parokia_ifastnet_schema_v1';
const SETUP_MARKER = '-- PAROKIA_IFASTNET_SCHEMA_SETUP_V1';
const SETUP_SHA256 = 'bf69f6eee285146dc7e9b15fbadd88eaad33dab6f92f5ce7726e65ed97b45b7d';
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
  if (req.method !== 'POST') {
    res.setHeader('Allow', 'POST');
    return json(res, 405, { error: 'Njia hii inatumia POST pekee.' });
  }
  if (!authorized(req)) return json(res, 401, { error: 'Ruhusa haijathibitishwa.' });
  if (!process.env.PGHOST || !process.env.PGDATABASE || !process.env.PGUSER || !process.env.PGPASSWORD) {
    return json(res, 503, { error: 'Muunganisho wa PostgreSQL haujakamilika kwenye server.' });
  }

  const sql = typeof req.body?.sql === 'string' ? req.body.sql : '';
  if (!sql.startsWith(SETUP_MARKER) || Buffer.byteLength(sql, 'utf8') > 850000) {
    return json(res, 400, { error: 'Faili la schema halijatambuliwa au limezidi ukubwa unaoruhusiwa.' });
  }
  const checksum = crypto.createHash('sha256').update(sql).digest('hex');
  if (checksum !== SETUP_SHA256) return json(res, 400, { error: 'Checksum ya schema haijathibitishwa.' });

  const client = new Client({
    host: process.env.PGHOST, port: Number(process.env.PGPORT || 5432),
    database: process.env.PGDATABASE, user: process.env.PGUSER,
    password: process.env.PGPASSWORD, connectionTimeoutMillis: 15000,
    statement_timeout: 180000, query_timeout: 190000,
  });
  try {
    await client.connect();
    await client.query('begin');
    await client.query(`create table if not exists public._parokia_schema_migrations (
      id text primary key, installed_at timestamptz not null default now(), checksum text not null
    )`);
    const existing = await client.query('select checksum from public._parokia_schema_migrations where id = $1', [SETUP_ID]);
    if (existing.rowCount) {
      if (existing.rows[0].checksum !== checksum) throw new Error('Schema tayari ipo lakini checksum inatofautiana.');
      await client.query('rollback');
      return json(res, 200, { installed: true, alreadyInstalled: true, database: process.env.PGDATABASE });
    }
    await client.query(sql);
    const tables = await client.query(`select count(*)::int as count from information_schema.tables where table_schema='public' and table_type='BASE TABLE'`);
    await client.query('insert into public._parokia_schema_migrations(id, checksum) values ($1, $2)', [SETUP_ID, checksum]);
    await client.query('commit');
    return json(res, 200, { installed: true, alreadyInstalled: false, database: process.env.PGDATABASE, tables: tables.rows[0].count });
  } catch (error) {
    await client.query('rollback').catch(() => {});
    const code = String(error.code || 'DB_ERROR');
    const detail = String(error.message || 'Database error').slice(0, 260);
    console.error('Parokia schema installation failed:', code, detail);
    return json(res, 400, { error: 'Schema haikuweza kusakinishwa; mabadiliko yote yamerudishwa nyuma.', code, detail });
  } finally {
    await client.end().catch(() => {});
  }
};
