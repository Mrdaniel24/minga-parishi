import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const MIGRATIONS = join(ROOT, 'database', 'migrations');
const PATCHES = join(ROOT, 'database', 'patches');
const OUTPUT = join(ROOT, 'database', 'ifastnet_setup.sql');

function splitStatements(source) {
  const statements = [];
  let start = 0;
  let state = 'normal';
  let dollarTag = '';
  for (let i = 0; i < source.length; i++) {
    const ch = source[i], next = source[i + 1];
    if (state === 'line') {
      if (ch === '\n') state = 'normal';
      continue;
    }
    if (state === 'block') {
      if (ch === '/' && next === '*') { state = 'block'; i++; }
      else if (ch === '*' && next === '/') { state = 'normal'; i++; }
      continue;
    }
    if (state === 'single') {
      if (ch === "'" && next === "'") { i++; continue; }
      if (ch === "'") state = 'normal';
      continue;
    }
    if (state === 'double') {
      if (ch === '"' && next === '"') { i++; continue; }
      if (ch === '"') state = 'normal';
      continue;
    }
    if (state === 'dollar') {
      if (source.startsWith(dollarTag, i)) { i += dollarTag.length - 1; state = 'normal'; }
      continue;
    }
    if (ch === '-' && next === '-') { state = 'line'; i++; continue; }
    if (ch === '/' && next === '*') { state = 'block'; i++; continue; }
    if (ch === "'") { state = 'single'; continue; }
    if (ch === '"') { state = 'double'; continue; }
    if (ch === '$') {
      const match = source.slice(i).match(/^\$[a-zA-Z_0-9]*\$/);
      if (match) { dollarTag = match[0]; state = 'dollar'; i += dollarTag.length - 1; continue; }
    }
    if (ch === ';') { statements.push(source.slice(start, i + 1)); start = i + 1; }
  }
  if (source.slice(start).trim()) statements.push(source.slice(start));
  return statements;
}

function codeOf(statement) {
  let s = statement.trim();
  while (s.startsWith('--') || s.startsWith('/*')) {
    if (s.startsWith('--')) s = s.replace(/^--[^\n]*(?:\n|$)/, '').trimStart();
    else s = s.replace(/^\/\*[\s\S]*?\*\//, '').trimStart();
  }
  return s;
}

function isSupabaseSecurityStatement(statement) {
  const code = codeOf(statement);
  if (/^(create\s+policy|drop\s+policy|grant\b|revoke\b|notify\s+pgrst\b)/i.test(code)) return true;
  if (/^select\s+pg_temp\.pol\s*\(/i.test(code)) return true;
  if (/^create\s+(or\s+replace\s+)?function\s+pg_temp\.pol\b/i.test(code)) return true;
  if (/^alter\s+table\b[\s\S]*\b(?:enable|disable|force|no\s+force)\s+row\s+level\s+security\b/i.test(code)) return true;
  if (/^(do\s+\$[a-zA-Z_0-9]*\$)/i.test(code) && /(?:create\s+policy|drop\s+policy|pg_temp\.pol|row\s+level\s+security|grant\s+execute|revoke\s+execute)/i.test(code)) return true;
  return false;
}

// The workbook-generated reference seed is specific to the old Minga parish
// tenant. New installations must begin with no parish, family, member, or
// contribution records; only shared system catalogs/permissions stay seeded.
const migrationFiles = readdirSync(MIGRATIONS)
  .filter(name => name.endsWith('.sql') && name !== '20261015_06_reference_seed.sql')
  .sort();
const extraPatchFiles = ['2026-11-27_parish_chat.sql', '2026-11-28_private_chat_scopes.sql', '2026-11-28_subscriptions_and_entitlements.sql'];
const sources = [
  ...migrationFiles.map(name => ({ name: `migration/${name}`, path: join(MIGRATIONS, name) })),
  ...extraPatchFiles.map(name => ({ name: `patch/${name}`, path: join(PATCHES, name) })),
];

const removed = [];
const statements = [];
for (const source of sources) {
  const content = readFileSync(source.path, 'utf8').replace(/\r\n/g, '\n');
  for (const statement of splitStatements(content)) {
    if (!codeOf(statement)) continue;
    if (isSupabaseSecurityStatement(statement)) {
      removed.push(source.name);
      continue;
    }
    if (/create\s+unique\s+index\s+if\s+not\s+exists\s+financial_period_budgets_scope_unique/i.test(codeOf(statement))) {
      // PostgreSQL 13 lacks NULLS NOT DISTINCT. Preserve the intended uniqueness
      // with separate partial indexes for parish-wide and unit-scoped budgets.
      statements.push(`-- source: ${source.name} (PostgreSQL 13-compatible nullable-scope uniqueness)
create unique index if not exists financial_period_budgets_scope_unit_unique
  on public.financial_period_budgets(parish_id,org_unit_id,period_start,period_end,category_id)
  where org_unit_id is not null;
create unique index if not exists financial_period_budgets_scope_parish_unique
  on public.financial_period_budgets(parish_id,period_start,period_end,category_id)
  where org_unit_id is null;`);
      continue;
    }
    statements.push(`-- source: ${source.name}\n${statement.trim()}`);
  }
}

const bootstrap = `-- PAROKIA_IFASTNET_SCHEMA_SETUP_V1
-- Generated from the parish PostgreSQL migrations and the latest chat/subscription patches.
-- This schema is intended for the private Node backend; do not expose PostgreSQL to browsers.
create schema if not exists auth;
create schema if not exists extensions;

create table if not exists auth.users (
  id uuid primary key,
  instance_id uuid,
  aud text,
  role text,
  email text,
  encrypted_password text,
  email_confirmed_at timestamptz,
  phone text,
  phone_confirmed_at timestamptz,
  last_sign_in_at timestamptz,
  raw_app_meta_data jsonb not null default '{}'::jsonb,
  raw_user_meta_data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  confirmation_token text,
  email_change text,
  email_change_token_new text,
  recovery_token text
);
create unique index if not exists auth_users_email_lower_uq on auth.users (lower(email)) where email is not null;

create table if not exists auth.identities (
  id uuid primary key default gen_random_uuid(),
  provider_id text,
  user_id uuid not null references auth.users(id) on delete cascade,
  identity_data jsonb not null default '{}'::jsonb,
  provider text not null,
  last_sign_in_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(provider_id, provider)
);

create or replace function auth.uid() returns uuid
language sql stable
as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;

-- PostgreSQL extensions are unavailable on this shared host. These placeholders
-- keep Supabase-era registration functions creatable; production auth is handled
-- by the Node API with a password hash, not by these SQL stubs.
create or replace function extensions.gen_salt(text) returns text
language plpgsql immutable as $$ begin raise exception 'Use the Node authentication API'; end $$;
create or replace function extensions.crypt(text, text) returns text
language plpgsql immutable as $$ begin raise exception 'Use the Node authentication API'; end $$;

`;

const body = statements.join('\n\n').replace(/\s+with\s*\(\s*security_invoker\s*=\s*true\s*\)/gi, '');
const footer = `\n\n-- Removed ${removed.length} Supabase-only role/RLS statements.\n-- The backend must enforce parish roles and unit scopes before connecting to these tables.\nselect current_database() as database,\n       count(*)::int as parish_tables\nfrom information_schema.tables\nwhere table_schema = 'public' and table_type = 'BASE TABLE';\n`;
writeFileSync(OUTPUT, bootstrap + body + footer, 'utf8');
console.log(`Wrote ${OUTPUT}; sources=${sources.length}; filtered=${removed.length}; bytes=${Buffer.byteLength(bootstrap + body + footer, 'utf8')}`);
