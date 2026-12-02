'use strict';

const { Pool } = require('pg');
let pool;
let authPool;

function getPool() {
  if (!pool) {
    if (!process.env.WEB_PGHOST || !process.env.WEB_PGDATABASE || !process.env.WEB_PGUSER || !process.env.WEB_PGPASSWORD) {
      const error = new Error('Muunganisho wa database ya app haujakamilika.');
      error.status = 503;
      throw error;
    }
    pool = new Pool({
      host: process.env.WEB_PGHOST,
      port: Number(process.env.WEB_PGPORT || 5432),
      database: process.env.WEB_PGDATABASE,
      user: process.env.WEB_PGUSER,
      password: process.env.WEB_PGPASSWORD,
      max: 8,
      idleTimeoutMillis: 30000,
      connectionTimeoutMillis: 10000,
      statement_timeout: 30000,
    });
    pool.on('error', error => console.error('Web PostgreSQL pool error:', String(error.code || 'DB_ERROR')));
  }
  return pool;
}

// The database owner connection is kept server-side for the auth schema only.
// Parish table reads/writes must continue through the non-owner RLS web role.
function getAuthPool() {
  if (!authPool) {
    if (!process.env.PGHOST || !process.env.PGDATABASE || !process.env.PGUSER || !process.env.PGPASSWORD) {
      const error = new Error('Huduma ya akaunti haijaunganishwa na database.');
      error.status = 503;
      throw error;
    }
    authPool = new Pool({
      host: process.env.PGHOST,
      port: Number(process.env.PGPORT || 5432),
      database: process.env.PGDATABASE,
      user: process.env.PGUSER,
      password: process.env.PGPASSWORD,
      max: 4,
      idleTimeoutMillis: 30000,
      connectionTimeoutMillis: 10000,
      statement_timeout: 15000,
    });
    authPool.on('error', error => console.error('Auth PostgreSQL pool error:', String(error.code || 'DB_ERROR')));
  }
  return authPool;
}

async function transaction(userId, fn, roleClaim) {
  const client = await getPool().connect();
  try {
    await client.query('begin');
    await client.query("select set_config('request.jwt.claim.sub', $1, true)", [userId || '']);
    await client.query("select set_config('request.jwt.claim.role', $1, true)", [roleClaim || (userId ? 'authenticated' : 'anon')]);
    const value = await fn(client);
    await client.query('commit');
    return value;
  } catch (error) {
    await client.query('rollback').catch(() => {});
    throw error;
  } finally {
    client.release();
  }
}

module.exports = { getPool, getAuthPool, transaction };
