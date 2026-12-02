'use strict';

const crypto = require('node:crypto');
const { Client } = require('pg');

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
  const a = Buffer.from(expected);
  const b = Buffer.from(supplied);
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

function validateSql(value) {
  const sql = String(value || '').trim().replace(/;\s*$/, '');
  if (!sql || sql.includes(';') || sql.length > 50000) throw new Error('Tuma query moja tu, lenye herufi zisizozidi 50,000.');
  if (/--|\/\*|\*\/|\\copy/i.test(sql)) throw new Error('Maoni ya SQL na copy zimezuiwa kwenye daraja hili.');
  if (!/^(select|show|explain|insert|update|delete|create\s+table|alter\s+table)\b/i.test(sql)) {
    throw new Error('Query hii hairuhusiwi. Tumia SELECT, INSERT, UPDATE, DELETE, CREATE TABLE au ALTER TABLE.');
  }
  if (/\b(drop|truncate|grant|revoke|copy|pg_sleep|pg_read_file|pg_write_file|lo_import|lo_export|create\s+(role|user|database)|alter\s+(role|user|database)|set\s+role)\b/i.test(sql)) {
    throw new Error('Query hiyo imezuiwa kwa usalama.');
  }
  if (/^\s*(update|delete)\b/i.test(sql) && !/\bwhere\b/i.test(sql)) {
    throw new Error('UPDATE na DELETE lazima ziwe na WHERE.');
  }
  return sql;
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

  let sql;
  try {
    sql = validateSql(req.body?.sql);
    const readOnly = /^(select|show|explain)\b/i.test(sql);
    if (!readOnly && req.body?.confirm_sql !== sql) return json(res, 400, { error: 'Thibitisha SQL ya mabadiliko kwa kuituma tena kwenye confirm_sql.' });
  } catch (error) {
    return json(res, 400, { error: error.message });
  }

  const client = new Client({
    host: process.env.PGHOST,
    port: Number(process.env.PGPORT || 5432),
    database: process.env.PGDATABASE,
    user: process.env.PGUSER,
    password: process.env.PGPASSWORD,
    connectionTimeoutMillis: 10000,
    statement_timeout: 20000,
    query_timeout: 25000,
  });

  try {
    await client.connect();
    const result = await client.query(sql);
    const rows = Array.isArray(result.rows) ? result.rows.slice(0, 500) : [];
    const payload = { rowCount: result.rowCount, rows, truncated: result.rows?.length > rows.length };
    if (Buffer.byteLength(JSON.stringify(payload), 'utf8') > 900000) return json(res, 413, { error: 'Jibu ni kubwa mno. Punguza matokeo kwa kutumia LIMIT au filters.' });
    return json(res, 200, payload);
  } catch (error) {
    console.error('MCP PostgreSQL query failed:', String(error.code || 'DB_ERROR'));
    return json(res, 400, { error: 'Database haikuweza kutekeleza query. Hakiki majina ya jedwali/column na ruhusa.' });
  } finally {
    await client.end().catch(() => {});
  }
};
