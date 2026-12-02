-- PAROKIA_IFASTNET_SCHEMA_SETUP_V1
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

-- source: migration/20261015_00_base.sql
-- ============================================================================
-- Minga Parish Management System — migration 00: accounts (standalone base)
--   The system stands on its own: no Kanisa Hub tables are needed.
--   Supabase provides auth.users; this migration adds public.profiles, one row
--   per login account, created automatically when an account is added
--   (Supabase dashboard → Authentication → Add user, or sign-up).
--
--   profiles.role:  'user'        — ordinary account; what it may see comes only
--                                   from parish roles (parish_user_roles)
--                   'super_admin' — system administrator (everything)
-- ============================================================================

create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  email       text,
  full_name   text,
  phone       text,
  role        text not null default 'user' check (role in ('user', 'super_admin')),
  status      text not null default 'active' check (status in ('active', 'inactive')),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- source: migration/20261015_00_base.sql
create index if not exists profiles_email_idx on public.profiles (lower(email));

-- source: migration/20261015_00_base.sql
-- a profile is created for every new login account
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, full_name, phone)
  values (new.id, new.email,
          coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), split_part(coalesce(new.email, ''), '@', 1)),
          nullif(new.raw_user_meta_data->>'phone', ''))
  on conflict (id) do nothing;
  return new;
end $$;

-- source: migration/20261015_00_base.sql
drop trigger if exists on_auth_user_created on auth.users;

-- source: migration/20261015_00_base.sql
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

-- source: migration/20261015_00_base.sql
-- accounts that existed before this migration get a profile too
insert into public.profiles (id, email, full_name)
select u.id, u.email, split_part(coalesce(u.email, ''), '@', 1) from auth.users u
on conflict (id) do nothing;

-- source: migration/20261015_00_base.sql
-- nobody but a super admin (or the database owner / SQL editor) may change role or status
create or replace function public.protect_profile_role_changes()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null
     and not exists (select 1 from public.profiles where id = auth.uid() and role = 'super_admin' and status = 'active')
     and (new.role is distinct from old.role or new.status is distinct from old.status or new.id is distinct from old.id) then
    raise exception 'Huwezi kubadilisha nafasi au hali ya akaunti' using errcode = '42501';
  end if;
  new.updated_at := now();
  return new;
end $$;

-- source: migration/20261015_00_base.sql
drop trigger if exists protect_profile_role_changes on public.profiles;

-- source: migration/20261015_00_base.sql
create trigger protect_profile_role_changes before update on public.profiles
  for each row execute function public.protect_profile_role_changes();

-- source: migration/20261015_01_parish_core.sql
-- ============================================================================
-- Minga Parish Management System — migration 01: parish core
--   parish profile, organisational tree (parokia → kigango → jumuiya),
--   families, parishioners (waumini), leadership, parish roles & permissions,
--   audit log.
--
-- Only creates new objects (create ... if not exists / create or replace) and
-- never drops data. Requires auth.users (Supabase) and public.profiles (migration 00).
-- ============================================================================

-- gen_random_uuid() is built into PostgreSQL 13+, no extension needed.

-- ---------------------------------------------------------------------------
-- Audit log (written only by the audit trigger / security-definer functions)
-- ---------------------------------------------------------------------------
create table if not exists public.audit_log (
  id          bigint generated always as identity primary key,
  at          timestamptz not null default now(),
  actor_id    uuid,
  action      text not null,               -- INSERT / UPDATE / DELETE or a business action e.g. 'post_payment'
  table_name  text,
  row_id      text,
  old_data    jsonb,
  new_data    jsonb,
  note        text
);

-- source: migration/20261015_01_parish_core.sql
create index if not exists audit_log_table_row_idx on public.audit_log (table_name, row_id);

-- source: migration/20261015_01_parish_core.sql
create index if not exists audit_log_at_idx on public.audit_log (at desc);

-- source: migration/20261015_01_parish_core.sql
create or replace function public.audit_row()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data)
  values (auth.uid(), tg_op, tg_table_name,
          coalesce((case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end) ->> 'id', ''),
          case when tg_op in ('UPDATE','DELETE') then to_jsonb(old) end,
          case when tg_op in ('INSERT','UPDATE') then to_jsonb(new) end);
  return coalesce(new, old);
end $$;

-- source: migration/20261015_01_parish_core.sql
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;

-- source: migration/20261015_01_parish_core.sql
-- ---------------------------------------------------------------------------
-- Parish profile (single row per parish; multi-parish ready via parish_id)
-- ---------------------------------------------------------------------------
create table if not exists public.parishes (
  id                  uuid primary key default gen_random_uuid(),
  code                text not null unique,                 -- short code used in receipt numbers, e.g. 'MNG'
  official_name       text not null,
  short_name          text,
  patron_saint        text,
  diocese             text,
  region              text,
  district            text,
  postal_address      text,
  physical_address    text,
  phone               text,
  email               text,
  logo_url            text,
  parish_priest       text,
  assistant_priests   text[],
  established_year    int,
  history             text,
  mission             text,
  vision              text,
  fy_start_month      int not null default 1 check (fy_start_month between 1 and 12),
  receipt_title       text default 'STAKABADHI YA MALIPO',
  receipt_prefix      text,
  receipt_footer      text,
  report_header       text,
  report_footer       text,
  payment_accounts    jsonb not null default '[]'::jsonb,   -- [{label, bank, account_no, mobile_number}]
  verified_fields     text[] not null default '{}',         -- which fields an administrator has confirmed
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

-- source: migration/20261015_01_parish_core.sql
drop trigger if exists parishes_touch on public.parishes;

-- source: migration/20261015_01_parish_core.sql
create trigger parishes_touch before update on public.parishes for each row execute function public.touch_updated_at();

-- source: migration/20261015_01_parish_core.sql
-- ---------------------------------------------------------------------------
-- Organisational tree: parish → (zone) → kigango → jumuiya, plus parish groups
-- (vyama vya kitume, kwaya, kanda, kamati) that also contribute money.
-- ---------------------------------------------------------------------------
create table if not exists public.org_units (
  id            uuid primary key default gen_random_uuid(),
  parish_id     uuid not null references public.parishes(id),
  parent_id     uuid references public.org_units(id),
  unit_type     text not null check (unit_type in ('parish','zone','kigango','jumuiya','group')),
  name          text not null,
  official_name text,
  ordinal       int,
  zone          text,              -- 'parokiani' (centre) / 'vigangoni' (outstations) as used by the legacy reports
  legacy_names  text[] not null default '{}',   -- spellings found in the workbook, used by the importer
  is_active     boolean not null default true,
  notes         text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  unique (parish_id, unit_type, name)
);

-- source: migration/20261015_01_parish_core.sql
create index if not exists org_units_parent_idx on public.org_units (parent_id);

-- source: migration/20261015_01_parish_core.sql
drop trigger if exists org_units_touch on public.org_units;

-- source: migration/20261015_01_parish_core.sql
create trigger org_units_touch before update on public.org_units for each row execute function public.touch_updated_at();

-- source: migration/20261015_01_parish_core.sql
-- ancestor/descendant pairs (including self) — small tree, computed on demand
create or replace view public.org_unit_closure as
with recursive c as (
  select id as ancestor_id, id as descendant_id, 0 as depth from public.org_units
  union all
  select c.ancestor_id, o.id, c.depth + 1
  from c join public.org_units o on o.parent_id = c.descendant_id
)
select * from c;

-- source: migration/20261015_01_parish_core.sql
-- nearest ancestor (or self) of a given type
create or replace function public.org_ancestor_of_type(p_unit uuid, p_type text)
returns uuid language sql stable set search_path = public as $$
  with recursive up as (
    select id, parent_id, unit_type, 0 as d from public.org_units where id = p_unit
    union all
    select o.id, o.parent_id, o.unit_type, up.d + 1 from public.org_units o join up on o.id = up.parent_id
  )
  select id from up where unit_type = p_type order by d limit 1
$$;

-- source: migration/20261015_01_parish_core.sql
create or replace function public.org_is_within(p_unit uuid, p_scope uuid)
returns boolean language sql stable set search_path = public as $$
  with recursive up as (
    select id, parent_id from public.org_units where id = p_unit
    union all
    select o.id, o.parent_id from public.org_units o join up on o.id = up.parent_id
  )
  select p_scope is null or exists (select 1 from up where id = p_scope)
$$;

-- source: migration/20261015_01_parish_core.sql
-- p_scope and every unit below it (computed once per query; use with "= any")
create or replace function public.units_within(p_scope uuid)
returns uuid[] language sql stable set search_path = public as $$
  with recursive down as (
    select id from public.org_units where id = p_scope
    union
    select o.id from public.org_units o join down d on o.parent_id = d.id
  )
  select coalesce(array_agg(id), '{}'::uuid[]) from down
$$;

-- source: migration/20261015_01_parish_core.sql
-- ---------------------------------------------------------------------------
-- Families and parishioners (parish register — independent of login accounts)
-- ---------------------------------------------------------------------------
create table if not exists public.families (
  id              uuid primary key default gen_random_uuid(),
  parish_id       uuid not null references public.parishes(id),
  family_code     text,                                  -- e.g. legacy "FAMILIA NAMBA" within the jumuiya
  family_name     text not null,
  jumuiya_id      uuid references public.org_units(id),
  head_parishioner_id uuid,                              -- FK added after parishioners exists
  phone           text,
  address         text,
  status          text not null default 'active' check (status in ('active','inactive','moved','merged')),
  legacy_ref      jsonb,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (parish_id, jumuiya_id, family_code)
);

-- source: migration/20261015_01_parish_core.sql
create index if not exists families_jumuiya_idx on public.families (jumuiya_id);

-- source: migration/20261015_01_parish_core.sql
drop trigger if exists families_touch on public.families;

-- source: migration/20261015_01_parish_core.sql
create trigger families_touch before update on public.families for each row execute function public.touch_updated_at();

-- source: migration/20261015_01_parish_core.sql
create table if not exists public.parishioners (
  id               uuid primary key default gen_random_uuid(),
  parish_id        uuid not null references public.parishes(id),
  member_no        text,                                 -- parish register number
  full_name        text not null,
  gender           text check (gender in ('male','female')),
  birth_year       int check (birth_year between 1900 and 2100),
  phone            text,
  family_id        uuid references public.families(id),
  relationship     text,                                 -- BABA, MAMA, MTOTO, ... (legacy UHUSIANO)
  jumuiya_id       uuid references public.org_units(id), -- current jumuiya (denormalised from family for people without a family)
  is_zaka_payer    boolean not null default false,       -- legacy "UTAMBUZI WA MLIPA ZAKA"
  membership_status text not null default 'active' check (membership_status in ('active','inactive','moved','deceased')),
  registered_on    date,
  profile_id       uuid unique references auth.users(id) on delete set null,  -- linked login account (verified by an admin)
  notes            text,
  legacy_ref       jsonb,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  unique (parish_id, member_no)
);

-- source: migration/20261015_01_parish_core.sql
create index if not exists parishioners_family_idx on public.parishioners (family_id);

-- source: migration/20261015_01_parish_core.sql
create index if not exists parishioners_jumuiya_idx on public.parishioners (jumuiya_id);

-- source: migration/20261015_01_parish_core.sql
create index if not exists parishioners_name_idx on public.parishioners (lower(full_name));

-- source: migration/20261015_01_parish_core.sql
drop trigger if exists parishioners_touch on public.parishioners;

-- source: migration/20261015_01_parish_core.sql
create trigger parishioners_touch before update on public.parishioners for each row execute function public.touch_updated_at();

-- source: migration/20261015_01_parish_core.sql
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'families_head_fk') then
    alter table public.families add constraint families_head_fk
      foreign key (head_parishioner_id) references public.parishioners(id) on delete set null;
  end if;
end $$;

-- source: migration/20261015_01_parish_core.sql
-- membership history (transfers between families / jumuiya keep the old attribution traceable)
create table if not exists public.membership_history (
  id              bigint generated always as identity primary key,
  parishioner_id  uuid references public.parishioners(id) on delete cascade,
  family_id       uuid references public.families(id) on delete cascade,
  from_jumuiya_id uuid references public.org_units(id),
  to_jumuiya_id   uuid references public.org_units(id),
  from_family_id  uuid references public.families(id),
  to_family_id    uuid references public.families(id),
  changed_on      date not null default current_date,
  reason          text,
  changed_by      uuid,
  created_at      timestamptz not null default now()
);

-- source: migration/20261015_01_parish_core.sql
create or replace function public.track_membership_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'parishioners' then
    if new.jumuiya_id is distinct from old.jumuiya_id or new.family_id is distinct from old.family_id then
      insert into public.membership_history (parishioner_id, from_jumuiya_id, to_jumuiya_id, from_family_id, to_family_id, changed_by)
      values (new.id, old.jumuiya_id, new.jumuiya_id, old.family_id, new.family_id, auth.uid());
    end if;
  elsif new.jumuiya_id is distinct from old.jumuiya_id then
    insert into public.membership_history (family_id, from_jumuiya_id, to_jumuiya_id, changed_by)
    values (new.id, old.jumuiya_id, new.jumuiya_id, auth.uid());
    -- members of the family follow it
    update public.parishioners set jumuiya_id = new.jumuiya_id
     where family_id = new.id and jumuiya_id is not distinct from old.jumuiya_id;
  end if;
  return new;
end $$;

-- source: migration/20261015_01_parish_core.sql
drop trigger if exists parishioners_membership on public.parishioners;

-- source: migration/20261015_01_parish_core.sql
create trigger parishioners_membership after update on public.parishioners for each row execute function public.track_membership_change();

-- source: migration/20261015_01_parish_core.sql
drop trigger if exists families_membership on public.families;

-- source: migration/20261015_01_parish_core.sql
create trigger families_membership after update on public.families for each row execute function public.track_membership_change();

-- source: migration/20261015_01_parish_core.sql
-- ---------------------------------------------------------------------------
-- Church leadership (separate from application permissions)
-- ---------------------------------------------------------------------------
create table if not exists public.leadership_positions (
  id          uuid primary key default gen_random_uuid(),
  code        text not null unique,
  title_sw    text not null,
  title_en    text,
  level       text not null check (level in ('parish','kigango','jumuiya','group')),
  sort_order  int not null default 100
);

-- source: migration/20261015_01_parish_core.sql
create table if not exists public.leadership_assignments (
  id              uuid primary key default gen_random_uuid(),
  position_id     uuid not null references public.leadership_positions(id),
  org_unit_id     uuid not null references public.org_units(id),
  parishioner_id  uuid references public.parishioners(id),
  holder_name     text not null,               -- kept even when the person is not in the register
  phone           text,
  starts_on       date,
  ends_on         date,
  status          text not null default 'active' check (status in ('active','ended')),
  notes           text,
  created_at      timestamptz not null default now(),
  check (ends_on is null or starts_on is null or ends_on >= starts_on)
);

-- source: migration/20261015_01_parish_core.sql
create index if not exists leadership_org_idx on public.leadership_assignments (org_unit_id);

-- source: migration/20261015_01_parish_core.sql
-- ---------------------------------------------------------------------------
-- Parish application roles & permissions (granular, scoped to an org unit)
--   profiles.role = 'super_admin' (migration 00) is the system administrator;
--   everyone else gets access only through parish_user_roles.
-- ---------------------------------------------------------------------------
create table if not exists public.parish_roles (
  code        text primary key,
  name_sw     text not null,
  name_en     text not null,
  scoped      boolean not null default false,     -- true = must be tied to a kigango/jumuiya
  sort_order  int not null default 100
);

-- source: migration/20261015_01_parish_core.sql
create table if not exists public.role_permissions (
  role_code   text not null references public.parish_roles(code) on delete cascade,
  permission  text not null,
  primary key (role_code, permission)
);

-- source: migration/20261015_01_parish_core.sql
create table if not exists public.parish_user_roles (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references auth.users(id) on delete cascade,
  parish_id   uuid not null references public.parishes(id),
  role_code   text not null references public.parish_roles(code),
  org_unit_id uuid references public.org_units(id),        -- null = whole parish
  granted_by  uuid,
  granted_at  timestamptz not null default now(),
  unique (user_id, role_code, org_unit_id)
);

-- source: migration/20261015_01_parish_core.sql
create index if not exists parish_user_roles_user_idx on public.parish_user_roles (user_id);

-- source: migration/20261015_01_parish_core.sql
create or replace function public.is_platform_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'super_admin' and coalesce(status,'active') = 'active')
$$;

-- source: migration/20261015_01_parish_core.sql
-- has_perm(permission, org_unit): true when the user holds a role granting the
-- permission whose scope is the whole parish or an ancestor of p_org.
-- p_org = null asks for parish-wide permission.
create or replace function public.has_perm(p_perm text, p_org uuid default null)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_platform_admin() or exists (
    select 1
    from public.parish_user_roles ur
    join public.role_permissions rp on rp.role_code = ur.role_code
    where ur.user_id = auth.uid()
      and rp.permission = p_perm
      and (case when ur.org_unit_id is null then true
                when p_org is null then false
                else public.org_is_within(p_org, ur.org_unit_id) end)
  )
$$;

-- source: migration/20261015_01_parish_core.sql
-- any scope at all (used to decide whether a menu item should be shown)
create or replace function public.has_perm_anywhere(p_perm text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_platform_admin() or exists (
    select 1 from public.parish_user_roles ur join public.role_permissions rp on rp.role_code = ur.role_code
    where ur.user_id = auth.uid() and rp.permission = p_perm)
$$;

-- source: migration/20261015_01_parish_core.sql
create or replace function public.my_parishioner_id()
returns uuid language sql stable security definer set search_path = public as $$
  select id from public.parishioners where profile_id = auth.uid() limit 1
$$;

-- source: migration/20261015_01_parish_core.sql
create or replace function public.my_family_id()
returns uuid language sql stable security definer set search_path = public as $$
  select family_id from public.parishioners where profile_id = auth.uid() limit 1
$$;

-- source: migration/20261015_01_parish_core.sql
-- what the current user may do — consumed by the frontend to build its menu
create or replace function public.my_parish_access()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'platform_admin', public.is_platform_admin(),
    'parishioner_id', public.my_parishioner_id(),
    'roles', coalesce((select jsonb_agg(jsonb_build_object('role', ur.role_code, 'org_unit_id', ur.org_unit_id,
                                 'org_unit', o.name, 'unit_type', o.unit_type))
                       from public.parish_user_roles ur left join public.org_units o on o.id = ur.org_unit_id
                       where ur.user_id = auth.uid()), '[]'::jsonb),
    'permissions', coalesce((select jsonb_agg(distinct rp.permission)
                             from public.parish_user_roles ur join public.role_permissions rp on rp.role_code = ur.role_code
                             where ur.user_id = auth.uid()), '[]'::jsonb)
  )
$$;

-- source: migration/20261015_01_parish_core.sql
-- audit triggers on register tables
do $$ declare t text; begin
  foreach t in array array['parishes','org_units','families','parishioners','leadership_assignments','parish_user_roles','role_permissions'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.audit_row()', t || '_audit', t);
  end loop;
end $$;

-- source: migration/20261015_02_finance_core.sql
-- ============================================================================
-- Minga Parish Management System — migration 02: financial data model
--   One authoritative ledger (finance_transactions). Every report, balance,
--   dashboard figure and receipt is derived from it — nothing is copied.
--
--   Money is NUMERIC(14,2). Posted rows are immutable; corrections are made
--   with reversal transactions (sign = -1) or adjustments.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Financial years and monthly accounting periods
-- ---------------------------------------------------------------------------
create table if not exists public.financial_years (
  id         uuid primary key default gen_random_uuid(),
  parish_id  uuid not null references public.parishes(id),
  label      text not null,                 -- '2026'
  starts_on  date not null,
  ends_on    date not null,
  status     text not null default 'open' check (status in ('open','closed')),
  closed_at  timestamptz,
  closed_by  uuid,
  unique (parish_id, label),
  check (ends_on > starts_on)
);

-- source: migration/20261015_02_finance_core.sql
create table if not exists public.accounting_periods (
  id                 uuid primary key default gen_random_uuid(),
  financial_year_id  uuid not null references public.financial_years(id) on delete cascade,
  period_start       date not null,
  period_end         date not null,
  is_locked          boolean not null default false,
  locked_at          timestamptz,
  locked_by          uuid,
  unique (financial_year_id, period_start)
);

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Funds and chart of accounts (double entry)
-- ---------------------------------------------------------------------------
create table if not exists public.funds (
  id          uuid primary key default gen_random_uuid(),
  parish_id   uuid not null references public.parishes(id),
  code        text not null,
  name        text not null,
  is_restricted boolean not null default false,   -- e.g. Ujenzi money may only be spent on construction
  description text,
  unique (parish_id, code)
);

-- source: migration/20261015_02_finance_core.sql
create table if not exists public.ledger_accounts (
  id            uuid primary key default gen_random_uuid(),
  parish_id     uuid not null references public.parishes(id),
  code          text not null,
  name          text not null,
  account_type  text not null check (account_type in ('asset','liability','equity','income','expense')),
  money_kind    text check (money_kind in ('cash','bank','mobile_money')),  -- set for accounts that hold money
  bank_name     text,
  account_number text,
  fund_id       uuid references public.funds(id),
  is_active     boolean not null default true,
  unique (parish_id, code)
);

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Contribution categories (aina za michango) and campaigns (per year)
-- ---------------------------------------------------------------------------
create table if not exists public.contribution_categories (
  id                 uuid primary key default gen_random_uuid(),
  parish_id          uuid not null references public.parishes(id),
  code               text not null,
  name_sw            text not null,
  name_en            text,
  kind               text not null check (kind in ('zaka','mavuno','ujenzi','sadaka','special','shukrani','income_other','expense')),
  is_pledgeable      boolean not null default false,
  uses_period_month  boolean not null default false,   -- Zaka: the month the payment is for
  fund_id            uuid references public.funds(id),
  income_account_id  uuid references public.ledger_accounts(id),
  expense_account_id uuid references public.ledger_accounts(id),
  legacy_labels      text[] not null default '{}',
  is_active          boolean not null default true,
  sort_order         int not null default 100,
  unique (parish_id, code)
);

-- source: migration/20261015_02_finance_core.sql
create table if not exists public.campaigns (
  id                  uuid primary key default gen_random_uuid(),
  parish_id           uuid not null references public.parishes(id),
  category_id         uuid not null references public.contribution_categories(id),
  financial_year_id   uuid references public.financial_years(id),
  campaign_year       int not null,
  name                text not null,
  description         text,
  starts_on           date,
  ends_on             date,
  target_amount       numeric(14,2) check (target_amount is null or target_amount >= 0),
  overpayment_policy  text not null default 'record_as_excess'
                      check (overpayment_policy in ('record_as_excess','credit_next_campaign')),
  status              text not null default 'active' check (status in ('draft','active','closed')),
  recurs_annually     boolean not null default false,
  previous_campaign_id uuid references public.campaigns(id),
  event_id            uuid,                 -- reserved for a future events module (no foreign key)
  created_at          timestamptz not null default now(),
  unique (parish_id, category_id, campaign_year, name)
);

-- source: migration/20261015_02_finance_core.sql
-- assessments per community ("WALICHOPANGIWA"): fixed, or units × rate (families × 60,000 …)
create table if not exists public.campaign_targets (
  id            uuid primary key default gen_random_uuid(),
  campaign_id   uuid not null references public.campaigns(id) on delete cascade,
  org_unit_id   uuid not null references public.org_units(id),
  basis         text not null default 'fixed' check (basis in ('fixed','per_family','per_member')),
  fixed_amount  numeric(14,2) check (fixed_amount is null or fixed_amount >= 0),
  unit_count    int check (unit_count is null or unit_count >= 0),
  unit_rate     numeric(14,2) check (unit_rate is null or unit_rate >= 0),
  target_amount numeric(14,2) generated always as (
                  case when basis = 'fixed' then fixed_amount else coalesce(unit_count,0) * coalesce(unit_rate,0) end) stored,
  notes         text,
  unique (campaign_id, org_unit_id),
  check ((basis = 'fixed' and fixed_amount is not null) or (basis <> 'fixed' and unit_count is not null and unit_rate is not null))
);

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Pledges (ahadi) — by a parishioner, a family or a whole community
-- ---------------------------------------------------------------------------
create table if not exists public.pledges (
  id                uuid primary key default gen_random_uuid(),
  parish_id         uuid not null references public.parishes(id),
  campaign_id       uuid not null references public.campaigns(id),
  parishioner_id    uuid references public.parishioners(id),
  family_id         uuid references public.families(id),
  org_unit_id       uuid references public.org_units(id),
  amount            numeric(14,2) not null check (amount > 0),
  pledged_on        date not null default current_date,
  due_on            date,
  status            text not null default 'active' check (status in ('active','cancelled','carried_forward')),
  status_reason     text,
  carried_from_id   uuid references public.pledges(id),
  -- attribution snapshot (kept when the family later moves)
  jumuiya_id        uuid references public.org_units(id),
  kigango_id        uuid references public.org_units(id),
  legacy_ref        jsonb,
  created_by        uuid,
  created_at        timestamptz not null default now(),
  check (num_nonnulls(parishioner_id, family_id, org_unit_id) = 1)
);

-- source: migration/20261015_02_finance_core.sql
create unique index if not exists pledges_one_active_per_payer
  on public.pledges (campaign_id, coalesce(parishioner_id, family_id, org_unit_id)) where status = 'active';

-- source: migration/20261015_02_finance_core.sql
create index if not exists pledges_campaign_idx on public.pledges (campaign_id);

-- source: migration/20261015_02_finance_core.sql
-- contribution rules per campaign and the kind of obligation (see migration 13)
alter table public.campaigns add column if not exists giver_level text
  check (giver_level is null or giver_level in ('parishioner','family','jumuiya','kigango'));

-- source: migration/20261015_02_finance_core.sql
alter table public.campaigns add column if not exists amount_mode text not null default 'pledge'
  check (amount_mode in ('assigned','pledge','free'));

-- source: migration/20261015_02_finance_core.sql
alter table public.campaigns add column if not exists frequency text not null default 'yearly'
  check (frequency in ('yearly','monthly'));

-- source: migration/20261015_02_finance_core.sql
alter table public.campaigns add column if not exists default_amount numeric(14,2)
  check (default_amount is null or default_amount >= 0);

-- source: migration/20261015_02_finance_core.sql
alter table public.campaigns add column if not exists relation_rates jsonb not null default '{}'::jsonb;

-- source: migration/20261015_02_finance_core.sql
alter table public.pledges add column if not exists source text not null default 'pledge'
  check (source in ('pledge','assigned'));

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- THE LEDGER
-- ---------------------------------------------------------------------------
create table if not exists public.finance_transactions (
  id                 uuid primary key default gen_random_uuid(),
  txn_no             bigint generated always as identity unique,
  parish_id          uuid not null references public.parishes(id),
  idempotency_key    uuid not null unique,                 -- one key per form submission: retries/double clicks reuse it
  kind               text not null check (kind in ('income','expense','transfer','opening_balance','adjustment')),
  sign               smallint not null default 1 check (sign in (1,-1)),   -- -1 = reversal of another row
  amount             numeric(14,2) not null check (amount > 0),
  net_amount         numeric(14,2) generated always as (amount * sign) stored,
  status             text not null default 'posted' check (status in ('pending','posted','rejected')),
  txn_date           date not null,
  financial_year_id  uuid not null references public.financial_years(id),
  period_month       date,                                 -- Zaka month the payment is for (1st of month)
  category_id        uuid not null references public.contribution_categories(id),
  campaign_id        uuid references public.campaigns(id),
  pledge_id          uuid references public.pledges(id),    -- primary obligation the payment was taken against
  fund_id            uuid references public.funds(id),
  money_account_id   uuid not null references public.ledger_accounts(id),   -- cash / bank / mobile money
  to_account_id      uuid references public.ledger_accounts(id),            -- transfers only
  parishioner_id     uuid references public.parishioners(id),
  family_id          uuid references public.families(id),
  org_unit_id        uuid references public.org_units(id),   -- community / group the money is credited to
  jumuiya_id         uuid references public.org_units(id),   -- attribution snapshot at posting time
  kigango_id         uuid references public.org_units(id),
  payer_name         text,
  payment_method     text not null default 'cash'
                     check (payment_method in ('cash','cheque','bank_transfer','mobile_money','envelope','other')),
  reference_no       text,                                 -- bank / mobile money / cheque reference
  description        text,
  reverses_id        uuid references public.finance_transactions(id),
  reversed_by_id     uuid references public.finance_transactions(id),
  reversal_reason    text,
  event_id           uuid,
  envelope_id        uuid,
  recorded_by        uuid,
  approved_by        uuid,
  posted_at          timestamptz,
  legacy_receipt_no  text,
  legacy_ref         jsonb,                                -- {sheet,row,...} for imported history
  import_batch_id    uuid,
  created_at         timestamptz not null default now(),
  check (sign = 1 or reverses_id is not null),
  check (kind <> 'transfer' or to_account_id is not null)
);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_date_idx      on public.finance_transactions (txn_date);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_fy_idx        on public.finance_transactions (financial_year_id);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_category_idx  on public.finance_transactions (category_id);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_campaign_idx  on public.finance_transactions (campaign_id);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_pledge_idx    on public.finance_transactions (pledge_id);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_family_idx    on public.finance_transactions (family_id);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_parishioner_idx on public.finance_transactions (parishioner_id);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_jumuiya_idx   on public.finance_transactions (jumuiya_id);

-- source: migration/20261015_02_finance_core.sql
create index if not exists ft_kigango_idx   on public.finance_transactions (kigango_id);

-- source: migration/20261015_02_finance_core.sql
-- the same external payment reference can be posted only once
create unique index if not exists ft_unique_external_ref
  on public.finance_transactions (payment_method, lower(btrim(reference_no)))
  where reference_no is not null and btrim(reference_no) <> '' and sign = 1 and status <> 'rejected'
        and payment_method in ('cheque','bank_transfer','mobile_money');

-- source: migration/20261015_02_finance_core.sql
-- one reversal per original
create unique index if not exists ft_one_reversal on public.finance_transactions (reverses_id) where reverses_id is not null;

-- source: migration/20261015_02_finance_core.sql
-- payment allocations: how much of a payment went to which pledge (split payments)
create table if not exists public.payment_allocations (
  id              uuid primary key default gen_random_uuid(),
  transaction_id  uuid not null references public.finance_transactions(id),
  pledge_id       uuid not null references public.pledges(id),
  amount          numeric(14,2) not null check (amount > 0),
  created_at      timestamptz not null default now(),
  unique (transaction_id, pledge_id)
);

-- source: migration/20261015_02_finance_core.sql
create index if not exists payment_allocations_pledge_idx on public.payment_allocations (pledge_id);

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Double-entry journal (generated from the ledger by the posting functions)
-- ---------------------------------------------------------------------------
create table if not exists public.journal_entries (
  id              uuid primary key default gen_random_uuid(),
  parish_id       uuid not null references public.parishes(id),
  transaction_id  uuid unique references public.finance_transactions(id),
  entry_date      date not null,
  memo            text,
  created_at      timestamptz not null default now()
);

-- source: migration/20261015_02_finance_core.sql
create table if not exists public.journal_lines (
  id          bigint generated always as identity primary key,
  entry_id    uuid not null references public.journal_entries(id),
  account_id  uuid not null references public.ledger_accounts(id),
  fund_id     uuid references public.funds(id),
  debit       numeric(14,2) not null default 0 check (debit >= 0),
  credit      numeric(14,2) not null default 0 check (credit >= 0),
  check ((debit = 0) <> (credit = 0))
);

-- source: migration/20261015_02_finance_core.sql
create index if not exists journal_lines_entry_idx on public.journal_lines (entry_id);

-- source: migration/20261015_02_finance_core.sql
create index if not exists journal_lines_account_idx on public.journal_lines (account_id);

-- source: migration/20261015_02_finance_core.sql
-- every journal entry must balance (checked at commit)
create or replace function public.check_journal_balanced()
returns trigger language plpgsql as $$
declare d numeric; c numeric; e uuid := coalesce(new.entry_id, old.entry_id);
begin
  select coalesce(sum(debit),0), coalesce(sum(credit),0) into d, c from public.journal_lines where entry_id = e;
  if d <> c then
    raise exception 'Journal entry % haijalingana: debit % <> credit %', e, d, c using errcode = '23514';
  end if;
  return null;
end $$;

-- source: migration/20261015_02_finance_core.sql
drop trigger if exists journal_lines_balanced on public.journal_lines;

-- source: migration/20261015_02_finance_core.sql
create constraint trigger journal_lines_balanced after insert or update or delete on public.journal_lines
  deferrable initially deferred for each row execute function public.check_journal_balanced();

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Receipts (risiti) — transaction-safe numbering per series and year
-- ---------------------------------------------------------------------------
create table if not exists public.receipt_counters (
  parish_id  uuid not null references public.parishes(id),
  series     text not null,           -- e.g. '2026'
  last_no    bigint not null default 0,
  primary key (parish_id, series)
);

-- source: migration/20261015_02_finance_core.sql
create table if not exists public.receipts (
  id              uuid primary key default gen_random_uuid(),
  parish_id       uuid not null references public.parishes(id),
  receipt_no      text not null unique,
  series          text not null,
  seq             bigint not null,
  transaction_id  uuid not null unique references public.finance_transactions(id),
  issued_at       timestamptz not null default now(),
  issued_by       uuid,
  receiving_officer text,
  payer_name      text,
  amount          numeric(14,2) not null,
  amount_words_sw text,
  amount_words_en text,
  verification_code text not null default upper(substr(md5(gen_random_uuid()::text), 1, 10)),
  status          text not null default 'valid' check (status in ('valid','void')),
  void_reason     text,
  print_count     int not null default 0,
  last_printed_at timestamptz,
  unique (parish_id, series, seq)
);

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Approvals (expenses and other actions needing a second person)
-- ---------------------------------------------------------------------------
create table if not exists public.approval_requests (
  id              uuid primary key default gen_random_uuid(),
  parish_id       uuid not null references public.parishes(id),
  request_type    text not null check (request_type in ('expense','reversal','adjustment','period_unlock','legacy_review')),
  transaction_id  uuid references public.finance_transactions(id),
  payload         jsonb,
  status          text not null default 'pending' check (status in ('pending','approved','rejected')),
  requested_by    uuid,
  requested_at    timestamptz not null default now(),
  decided_by      uuid,
  decided_at      timestamptz,
  decision_note   text
);

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Envelopes (bahasha): distribution is NOT income — only the linked posted
-- transaction counts.
-- ---------------------------------------------------------------------------
create table if not exists public.envelope_batches (
  id            uuid primary key default gen_random_uuid(),
  parish_id     uuid not null references public.parishes(id),
  campaign_id   uuid references public.campaigns(id),
  category_id   uuid references public.contribution_categories(id),
  name          text not null,
  issued_on     date,
  due_on        date,
  expected_amount_per_envelope numeric(14,2),
  notes         text,
  created_at    timestamptz not null default now()
);

-- source: migration/20261015_02_finance_core.sql
create table if not exists public.envelopes (
  id              uuid primary key default gen_random_uuid(),
  batch_id        uuid not null references public.envelope_batches(id) on delete cascade,
  envelope_no     text not null,
  parishioner_id  uuid references public.parishioners(id),
  family_id       uuid references public.families(id),
  org_unit_id     uuid references public.org_units(id),
  expected_amount numeric(14,2),
  distributed_on  date,
  returned_on     date,
  status          text not null default 'unissued' check (status in ('unissued','distributed','returned','lost','cancelled')),
  transaction_id  uuid references public.finance_transactions(id),
  notes           text,
  unique (batch_id, envelope_no)
);

-- source: migration/20261015_02_finance_core.sql
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'ft_envelope_fk') then
    alter table public.finance_transactions add constraint ft_envelope_fk foreign key (envelope_id) references public.envelopes(id);
  end if;
end $$;

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Imports from the legacy workbook
-- ---------------------------------------------------------------------------
create table if not exists public.import_batches (
  id            uuid primary key default gen_random_uuid(),
  parish_id     uuid not null references public.parishes(id),
  source_name   text not null,
  source_sha256 text,
  status        text not null default 'preview' check (status in ('preview','approved','imported','rejected')),
  summary       jsonb,
  created_by    uuid,
  created_at    timestamptz not null default now(),
  approved_by   uuid,
  approved_at   timestamptz
);

-- source: migration/20261015_02_finance_core.sql
create table if not exists public.import_issues (
  id          bigint generated always as identity primary key,
  batch_id    uuid not null references public.import_batches(id) on delete cascade,
  severity    text not null check (severity in ('info','warning','error')),
  sheet       text,
  cell_ref    text,
  issue       text not null,
  detail      jsonb,
  resolution  text
);

-- source: migration/20261015_02_finance_core.sql
-- formula-parity results (Excel vs database) kept for the reconciliation dashboard
create table if not exists public.reconciliation_results (
  id            bigint generated always as identity primary key,
  batch_id      uuid references public.import_batches(id) on delete cascade,
  sheet         text not null,
  cell_ref      text not null,
  description   text,
  excel_formula text,
  excel_value   numeric(16,2),
  system_value  numeric(16,2),
  difference    numeric(16,2) generated always as (coalesce(system_value,0) - coalesce(excel_value,0)) stored,
  status        text not null check (status in ('match','difference','excel_error','not_comparable')),
  explanation   text,
  resolution    text,
  checked_at    timestamptz not null default now()
);

-- source: migration/20261015_02_finance_core.sql
-- ---------------------------------------------------------------------------
-- Immutability of posted ledger rows
-- ---------------------------------------------------------------------------
create or replace function public.protect_posted_transactions()
returns trigger language plpgsql as $$
begin
  if tg_op = 'DELETE' then
    if old.status = 'posted' then
      raise exception 'Muamala uliothibitishwa hauwezi kufutwa — tumia reversal' using errcode = '42501';
    end if;
    return old;
  end if;
  if old.status = 'posted' then
    -- only the reversal link may be set on a posted row
    -- (net_amount is generated: it is still NULL in NEW inside a BEFORE trigger)
    if (to_jsonb(new) - 'reversed_by_id' - 'reversal_reason' - 'net_amount')
       is distinct from (to_jsonb(old) - 'reversed_by_id' - 'reversal_reason' - 'net_amount') then
      raise exception 'Muamala uliothibitishwa hauwezi kubadilishwa — tumia reversal au adjustment' using errcode = '42501';
    end if;
  end if;
  return new;
end $$;

-- source: migration/20261015_02_finance_core.sql
drop trigger if exists finance_transactions_protect on public.finance_transactions;

-- source: migration/20261015_02_finance_core.sql
create trigger finance_transactions_protect before update or delete on public.finance_transactions
  for each row execute function public.protect_posted_transactions();

-- source: migration/20261015_02_finance_core.sql
create or replace function public.protect_immutable()
returns trigger language plpgsql as $$
begin
  raise exception '% ni kumbukumbu za kudumu (append-only)', tg_table_name using errcode = '42501';
end $$;

-- source: migration/20261015_02_finance_core.sql
do $$ declare t text; begin
  foreach t in array array['journal_lines','journal_entries','payment_allocations','audit_log'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_immutable', t);
    execute format('create trigger %I before update or delete on public.%I for each row execute function public.protect_immutable()', t || '_immutable', t);
  end loop;
end $$;

-- source: migration/20261015_02_finance_core.sql
-- audit triggers on finance configuration tables (ledger rows are audited by the posting functions)
do $$ declare t text; begin
  foreach t in array array['financial_years','accounting_periods','funds','ledger_accounts','contribution_categories',
                           'campaigns','campaign_targets','pledges','receipts','approval_requests','envelope_batches','envelopes'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.audit_row()', t || '_audit', t);
  end loop;
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ============================================================================
-- Minga Parish Management System — migration 03: posting engine
--   All writes to the ledger go through these SECURITY DEFINER functions.
--   Each function checks permissions itself (has_perm), runs in one database
--   transaction, and is idempotent where the UI can retry.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
create or replace function public.fin_year_for(p_parish uuid, p_date date)
returns uuid language sql stable set search_path = public as $$
  select id from public.financial_years
  where parish_id = p_parish and p_date between starts_on and ends_on
  order by starts_on desc limit 1
$$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public.assert_period_open(p_parish uuid, p_date date)
returns uuid language plpgsql stable set search_path = public as $$
declare fy public.financial_years;
begin
  select * into fy from public.financial_years
   where parish_id = p_parish and p_date between starts_on and ends_on order by starts_on desc limit 1;
  if fy.id is null then
    raise exception 'Hakuna mwaka wa fedha unaojumuisha tarehe % (No financial year covers %)', p_date, p_date using errcode = 'P0001';
  end if;
  if fy.status = 'closed' then
    raise exception 'Mwaka wa fedha % umefungwa (financial year closed)', fy.label using errcode = 'P0001';
  end if;
  if exists (select 1 from public.accounting_periods
             where financial_year_id = fy.id and p_date between period_start and period_end and is_locked) then
    raise exception 'Kipindi cha % kimefungwa (period locked)', to_char(p_date, 'YYYY-MM') using errcode = 'P0001';
  end if;
  return fy.id;
end $$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public.default_parish_id()
returns uuid language sql stable set search_path = public as $$
  select id from public.parishes order by created_at limit 1
$$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public.money_account_for(p_parish uuid, p_method text, p_account uuid)
returns uuid language plpgsql stable set search_path = public as $$
declare v uuid; k text;
begin
  if p_account is not null then
    select id into v from public.ledger_accounts
     where id = p_account and parish_id = p_parish and money_kind is not null and is_active;
    if v is null then raise exception 'Akaunti ya fedha si sahihi (invalid money account)' using errcode = 'P0001'; end if;
    return v;
  end if;
  k := case p_method when 'cash' then 'cash' when 'envelope' then 'cash' when 'mobile_money' then 'mobile_money' else 'bank' end;
  select id into v from public.ledger_accounts
   where parish_id = p_parish and money_kind = k and is_active order by code limit 1;
  if v is null then raise exception 'Hakuna akaunti ya fedha ya aina % (no % account configured)', k, k using errcode = 'P0001'; end if;
  return v;
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- resolve jumuiya / kigango snapshot for a payer
create or replace function public.resolve_attribution(p_parishioner uuid, p_family uuid, p_org uuid,
  out family_id uuid, out jumuiya_id uuid, out kigango_id uuid, out org_unit_id uuid)
language plpgsql stable set search_path = public as $$
declare t text;
begin
  family_id := p_family;
  if p_parishioner is not null then
    select coalesce(p.family_id, p_family), coalesce(p.jumuiya_id, f.jumuiya_id)
      into family_id, jumuiya_id
      from public.parishioners p left join public.families f on f.id = p.family_id where p.id = p_parishioner;
    if not found then raise exception 'Muumini hayupo (parishioner not found)' using errcode = 'P0001'; end if;
  end if;
  if jumuiya_id is null and family_id is not null then
    select f.jumuiya_id into jumuiya_id from public.families f where f.id = family_id;
  end if;
  org_unit_id := coalesce(p_org, jumuiya_id);
  if jumuiya_id is null and org_unit_id is not null then
    jumuiya_id := public.org_ancestor_of_type(org_unit_id, 'jumuiya');
  end if;
  if org_unit_id is not null then
    kigango_id := public.org_ancestor_of_type(org_unit_id, 'kigango');
  end if;
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ---------------------------------------------------------------------------
-- Amount in words (Kiswahili and English) for receipts
-- ---------------------------------------------------------------------------
create or replace function public.amount_words_sw(p numeric)
returns text language plpgsql immutable as $$
declare n bigint := trunc(abs(p)); cents int := round((abs(p) - trunc(abs(p))) * 100);
begin
  if n = 0 and cents = 0 then return 'Shilingi sifuri'; end if;
  return 'Shilingi ' || public._sw_words(n)
         || case when cents > 0 then ' na senti ' || public._sw_words(cents) else '' end;
end $$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public._sw_words(n bigint)
returns text language plpgsql immutable as $$
declare
  units text[] := array['moja','mbili','tatu','nne','tano','sita','saba','nane','tisa'];
  tens  text[] := array['kumi','ishirini','thelathini','arobaini','hamsini','sitini','sabini','themanini','tisini'];
  r bigint;
begin
  if n = 0 then return ''; end if;
  if n < 10 then return units[n]; end if;
  if n < 100 then
    return tens[n / 10] || case when n % 10 > 0 then ' na ' || units[n % 10] else '' end;
  end if;
  if n < 1000 then
    r := n % 100;
    return 'mia ' || units[n / 100] || case when r > 0 then ' na ' || public._sw_words(r) else '' end;
  end if;
  if n < 100000 then
    r := n % 1000;
    return 'elfu ' || public._sw_words(n / 1000) || case when r > 0 then ' na ' || public._sw_words(r) else '' end;
  end if;
  if n < 1000000 then
    r := n % 100000;
    return 'laki ' || units[n / 100000] || case when r > 0 then ' na ' || public._sw_words(r) else '' end;
  end if;
  if n < 1000000000 then
    r := n % 1000000;
    return 'milioni ' || public._sw_words(n / 1000000) || case when r > 0 then ', ' || public._sw_words(r) else '' end;
  end if;
  r := n % 1000000000;
  return 'bilioni ' || public._sw_words(n / 1000000000) || case when r > 0 then ', ' || public._sw_words(r) else '' end;
end $$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public._en_words(n bigint)
returns text language plpgsql immutable as $$
declare
  ones text[] := array['One','Two','Three','Four','Five','Six','Seven','Eight','Nine','Ten','Eleven','Twelve',
                       'Thirteen','Fourteen','Fifteen','Sixteen','Seventeen','Eighteen','Nineteen'];
  tens text[] := array['','Twenty','Thirty','Forty','Fifty','Sixty','Seventy','Eighty','Ninety'];
  r bigint;
begin
  if n = 0 then return ''; end if;
  if n < 20 then return ones[n]; end if;
  if n < 100 then return tens[n / 10] || case when n % 10 > 0 then '-' || ones[n % 10] else '' end; end if;
  if n < 1000 then
    r := n % 100;
    return ones[n / 100] || ' Hundred' || case when r > 0 then ' and ' || public._en_words(r) else '' end;
  end if;
  if n < 1000000 then
    r := n % 1000;
    return public._en_words(n / 1000) || ' Thousand' || case when r = 0 then '' when r < 100 then ' and ' else ' ' end || public._en_words(r);
  end if;
  if n < 1000000000 then
    r := n % 1000000;
    return public._en_words(n / 1000000) || ' Million' || case when r = 0 then '' when r < 100 then ' and ' else ' ' end || public._en_words(r);
  end if;
  r := n % 1000000000;
  return public._en_words(n / 1000000000) || ' Billion' || case when r = 0 then '' when r < 100 then ' and ' else ' ' end || public._en_words(r);
end $$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public.amount_words_en(p numeric)
returns text language plpgsql immutable as $$
declare n bigint := trunc(abs(p)); cents int := round((abs(p) - trunc(abs(p))) * 100);
begin
  if n = 0 and cents = 0 then return 'Zero Shillings Only'; end if;
  return trim(public._en_words(n)) || ' Shillings'
         || case when cents > 0 then ' and ' || public._en_words(cents) || ' Cents' else '' end || ' Only';
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ---------------------------------------------------------------------------
-- Receipt numbering — the counter row is locked inside the posting transaction,
-- so two simultaneous payments can never receive the same number.
-- ---------------------------------------------------------------------------
create or replace function public.issue_receipt(p_txn uuid, p_officer text default null)
returns public.receipts language plpgsql security definer set search_path = public as $$
declare
  t public.finance_transactions; p public.parishes; s text; n bigint; r public.receipts;
begin
  select * into t from public.finance_transactions where id = p_txn;
  select * into r from public.receipts where transaction_id = p_txn;
  if r.id is not null then return r; end if;
  select * into p from public.parishes where id = t.parish_id;
  s := to_char(t.txn_date, 'YYYY');
  insert into public.receipt_counters (parish_id, series, last_no) values (t.parish_id, s, 0)
    on conflict (parish_id, series) do nothing;
  update public.receipt_counters set last_no = last_no + 1
   where parish_id = t.parish_id and series = s returning last_no into n;
  insert into public.receipts (parish_id, receipt_no, series, seq, transaction_id, issued_by, receiving_officer,
                               payer_name, amount, amount_words_sw, amount_words_en)
  values (t.parish_id, coalesce(p.receipt_prefix, p.code) || '-' || s || '-' || lpad(n::text, 6, '0'), s, n, t.id,
          auth.uid(), p_officer, t.payer_name, t.amount, public.amount_words_sw(t.amount), public.amount_words_en(t.amount))
  returning * into r;
  return r;
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ---------------------------------------------------------------------------
-- Journal generation
-- ---------------------------------------------------------------------------
create or replace function public.write_journal(p_txn uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  t public.finance_transactions; c public.contribution_categories; e uuid; other uuid; dr uuid; cr uuid;
begin
  select * into t from public.finance_transactions where id = p_txn;
  if t.status <> 'posted' then return null; end if;
  select * into c from public.contribution_categories where id = t.category_id;
  if t.kind = 'income' then
    other := coalesce(c.income_account_id,
                      (select id from public.ledger_accounts where parish_id = t.parish_id and account_type = 'income' order by code limit 1));
    dr := t.money_account_id; cr := other;
  elsif t.kind = 'expense' then
    other := coalesce(c.expense_account_id,
                      (select id from public.ledger_accounts where parish_id = t.parish_id and account_type = 'expense' order by code limit 1));
    dr := other; cr := t.money_account_id;
  elsif t.kind = 'transfer' then
    dr := t.to_account_id; cr := t.money_account_id;
  else  -- opening_balance / adjustment: against equity
    other := (select id from public.ledger_accounts where parish_id = t.parish_id and account_type = 'equity' order by code limit 1);
    dr := t.money_account_id; cr := other;
  end if;
  if dr is null or cr is null then
    raise exception 'Akaunti za journal hazijawekwa kwa aina hii (missing ledger account for %)', t.kind using errcode = 'P0001';
  end if;
  if t.sign = -1 then other := dr; dr := cr; cr := other; end if;   -- reversal swaps sides
  insert into public.journal_entries (parish_id, transaction_id, entry_date, memo)
  values (t.parish_id, t.id, t.txn_date, coalesce(t.description, t.kind) || ' #' || t.txn_no) returning id into e;
  insert into public.journal_lines (entry_id, account_id, fund_id, debit, credit) values
    (e, dr, t.fund_id, t.amount, 0),
    (e, cr, t.fund_id, 0, t.amount);
  return e;
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ---------------------------------------------------------------------------
-- POST A PAYMENT (michango / zaka / mavuno / ujenzi / sadaka …)
--
-- p fields: idempotency_key (uuid, required), amount, txn_date, category_id,
--   campaign_id, pledge_id, parishioner_id, family_id, org_unit_id, payer_name,
--   payment_method, money_account_id, reference_no, description, period_month,
--   allocations [{pledge_id, amount}], confirm_duplicate (bool),
--   receiving_officer, envelope_id, event_id
-- Returns {status: posted | already_posted | possible_duplicate, ...}
-- ---------------------------------------------------------------------------
create or replace function public.post_payment(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := (p->>'idempotency_key')::uuid;
  v_amount numeric(14,2) := round((p->>'amount')::numeric, 2);
  v_date date := coalesce((p->>'txn_date')::date, current_date);
  v_parish uuid := coalesce((p->>'parish_id')::uuid, public.default_parish_id());
  v_cat public.contribution_categories;
  v_campaign public.campaigns;
  v_pledge public.pledges;
  v_attr record;
  v_fy uuid;
  v_txn public.finance_transactions;
  v_dup public.finance_transactions;
  v_receipt public.receipts;
  v_method text := coalesce(nullif(p->>'payment_method',''), 'cash');
  v_period date;
  v_alloc jsonb; v_alloc_total numeric := 0;
  v_payer text;
begin
  if v_key is null then raise exception 'idempotency_key inahitajika' using errcode = 'P0001'; end if;

  -- 1. same submission already processed → return the original result (retry / double click)
  select * into v_txn from public.finance_transactions where idempotency_key = v_key;
  if v_txn.id is not null then
    select * into v_receipt from public.receipts where transaction_id = v_txn.id;
    return jsonb_build_object('status','already_posted','transaction_id',v_txn.id,'txn_no',v_txn.txn_no,
                              'receipt_no',v_receipt.receipt_no);
  end if;

  -- 2. validation
  if v_amount is null or v_amount <= 0 then raise exception 'Kiasi lazima kiwe zaidi ya sifuri (amount must be positive)' using errcode = 'P0001'; end if;
  if v_amount > 1000000000 then raise exception 'Kiasi ni kikubwa mno (amount too large)' using errcode = 'P0001'; end if;
  select * into v_cat from public.contribution_categories
   where id = (p->>'category_id')::uuid and parish_id = v_parish and is_active;
  if v_cat.id is null then raise exception 'Aina ya mchango haijulikani (unknown category)' using errcode = 'P0001'; end if;
  if v_cat.kind = 'expense' then raise exception 'Tumia record_expense kwa matumizi' using errcode = 'P0001'; end if;
  if v_method not in ('cash','cheque','bank_transfer','mobile_money','envelope','other') then
    raise exception 'Njia ya malipo si sahihi (invalid payment method)' using errcode = 'P0001';
  end if;
  if v_method in ('bank_transfer','mobile_money') and coalesce(btrim(p->>'reference_no'),'') = '' then
    raise exception 'Namba ya kumbukumbu inahitajika kwa malipo ya benki/simu (reference required)' using errcode = 'P0001';
  end if;
  if nullif(p->>'parishioner_id','') is null and nullif(p->>'family_id','') is null
     and nullif(p->>'org_unit_id','') is null and coalesce(btrim(p->>'payer_name'),'') = '' then
    raise exception 'Mlipaji anahitajika (payer required)' using errcode = 'P0001';
  end if;

  select * into v_attr from public.resolve_attribution((p->>'parishioner_id')::uuid, (p->>'family_id')::uuid, (p->>'org_unit_id')::uuid);

  if not public.has_perm('finance.record', coalesce(v_attr.org_unit_id, v_attr.jumuiya_id)) then
    raise exception 'Huna ruhusa ya kurekodi malipo (permission denied)' using errcode = '42501';
  end if;

  v_fy := public.assert_period_open(v_parish, v_date);

  if nullif(p->>'campaign_id','') is not null then
    select * into v_campaign from public.campaigns where id = (p->>'campaign_id')::uuid and parish_id = v_parish;
    if v_campaign.id is null or v_campaign.category_id <> v_cat.id then
      raise exception 'Kampeni hailingani na aina ya mchango (campaign/category mismatch)' using errcode = 'P0001';
    end if;
    if v_campaign.status = 'closed' then raise exception 'Kampeni % imefungwa', v_campaign.name using errcode = 'P0001'; end if;
  end if;

  if v_cat.uses_period_month then
    v_period := date_trunc('month', coalesce((p->>'period_month')::date, v_date))::date;
  end if;

  -- 3. obligation (pledge) the payment is taken against
  if nullif(p->>'pledge_id','') is not null then
    select * into v_pledge from public.pledges where id = (p->>'pledge_id')::uuid and parish_id = v_parish;
    if v_pledge.id is null or v_pledge.status <> 'active' then
      raise exception 'Ahadi haipo au haiko hai (pledge not active)' using errcode = 'P0001';
    end if;
    if v_campaign.id is null then select * into v_campaign from public.campaigns where id = v_pledge.campaign_id; end if;
    if v_pledge.campaign_id <> v_campaign.id then raise exception 'Ahadi si ya kampeni hii' using errcode = 'P0001'; end if;
  elsif v_campaign.id is not null then
    -- most specific obligation first: the person's own pledge, then their family's,
    -- then (for a payment made by a community itself) the community's
    select * into v_pledge from public.pledges
     where campaign_id = v_campaign.id and status = 'active'
       and ((nullif(p->>'parishioner_id','') is not null and parishioner_id = (p->>'parishioner_id')::uuid)
         or (v_attr.family_id is not null and family_id = v_attr.family_id)
         or (nullif(p->>'parishioner_id','') is null and v_attr.family_id is null and nullif(p->>'org_unit_id','') is not null
             and org_unit_id = (p->>'org_unit_id')::uuid))
     order by (parishioner_id is not null) desc, (family_id is not null) desc
     limit 1;
  end if;

  v_payer := coalesce(nullif(btrim(p->>'payer_name'),''),
                      (select full_name from public.parishioners where id = (p->>'parishioner_id')::uuid),
                      (select family_name from public.families where id = v_attr.family_id),
                      (select name from public.org_units where id = v_attr.org_unit_id));

  -- 4. possible duplicate (same payer, amount, category and day) — ask the user to confirm
  if not coalesce((p->>'confirm_duplicate')::boolean, false) then
    select * into v_dup from public.finance_transactions t
     where t.parish_id = v_parish and t.sign = 1 and t.reversed_by_id is null and t.status <> 'rejected'
       and t.category_id = v_cat.id and t.amount = v_amount and t.txn_date = v_date
       and t.campaign_id is not distinct from v_campaign.id
       and t.parishioner_id is not distinct from (p->>'parishioner_id')::uuid
       and t.family_id is not distinct from v_attr.family_id
       and t.org_unit_id is not distinct from v_attr.org_unit_id
       and t.period_month is not distinct from v_period
       and lower(coalesce(t.payer_name,'')) = lower(coalesce(v_payer,''))
     limit 1;
    if v_dup.id is not null then
      return jsonb_build_object('status','possible_duplicate','existing_transaction_id',v_dup.id,'existing_txn_no',v_dup.txn_no,
        'message','Malipo kama haya yamesharekodiwa leo. Thibitisha kama ni malipo mapya.');
    end if;
  end if;

  -- 5. ledger row
  insert into public.finance_transactions (
    parish_id, idempotency_key, kind, amount, status, txn_date, financial_year_id, period_month,
    category_id, campaign_id, pledge_id, fund_id, money_account_id,
    parishioner_id, family_id, org_unit_id, jumuiya_id, kigango_id, payer_name,
    payment_method, reference_no, description, event_id, envelope_id, recorded_by, approved_by, posted_at)
  values (
    v_parish, v_key, 'income', v_amount, 'posted', v_date, v_fy, v_period,
    v_cat.id, v_campaign.id, v_pledge.id, v_cat.fund_id, public.money_account_for(v_parish, v_method, (p->>'money_account_id')::uuid),
    (p->>'parishioner_id')::uuid, v_attr.family_id, v_attr.org_unit_id, v_attr.jumuiya_id, v_attr.kigango_id,
    v_payer, v_method, nullif(btrim(p->>'reference_no'),''), nullif(btrim(p->>'description'),''),
    (p->>'event_id')::uuid, (p->>'envelope_id')::uuid, auth.uid(), auth.uid(), now())
  returning * into v_txn;

  -- 6. allocation to obligations
  if jsonb_typeof(p->'allocations') = 'array' and jsonb_array_length(p->'allocations') > 0 then
    for v_alloc in select * from jsonb_array_elements(p->'allocations') loop
      perform 1 from public.pledges pl where pl.id = (v_alloc->>'pledge_id')::uuid and pl.status = 'active' and pl.parish_id = v_parish;
      if not found then raise exception 'Ahadi % haipo/haiko hai', v_alloc->>'pledge_id' using errcode = 'P0001'; end if;
      insert into public.payment_allocations (transaction_id, pledge_id, amount)
      values (v_txn.id, (v_alloc->>'pledge_id')::uuid, round((v_alloc->>'amount')::numeric, 2));
      v_alloc_total := v_alloc_total + round((v_alloc->>'amount')::numeric, 2);
    end loop;
    if v_alloc_total > v_amount then raise exception 'Mgawanyo unazidi kiasi kilicholipwa (allocations exceed amount)' using errcode = 'P0001'; end if;
  elsif v_pledge.id is not null then
    insert into public.payment_allocations (transaction_id, pledge_id, amount) values (v_txn.id, v_pledge.id, v_amount);
  end if;

  -- 7. accounting, receipt, envelope, audit
  perform public.write_journal(v_txn.id);
  v_receipt := public.issue_receipt(v_txn.id, nullif(p->>'receiving_officer',''));
  if v_txn.envelope_id is not null then
    update public.envelopes set status = 'returned', returned_on = v_date, transaction_id = v_txn.id where id = v_txn.envelope_id;
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'post_payment', 'finance_transactions', v_txn.id::text, to_jsonb(v_txn));

  return jsonb_build_object('status','posted','transaction_id',v_txn.id,'txn_no',v_txn.txn_no,
    'receipt_no',v_receipt.receipt_no,'receipt_id',v_receipt.id,'pledge_id',v_pledge.id,
    'pledge', (select to_jsonb(b) from public.v_pledge_balances b where b.pledge_id = v_pledge.id));
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ---------------------------------------------------------------------------
-- REVERSE a posted transaction (correction). The original stays untouched
-- except for the link; a mirror row with sign = -1 is posted on p_date.
-- ---------------------------------------------------------------------------
create or replace function public.reverse_transaction(p_txn uuid, p_reason text, p_idempotency_key uuid, p_date date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o public.finance_transactions; r public.finance_transactions; v_fy uuid;
begin
  select * into r from public.finance_transactions where idempotency_key = p_idempotency_key;
  if r.id is not null then return jsonb_build_object('status','already_posted','transaction_id',r.id,'txn_no',r.txn_no); end if;
  select * into o from public.finance_transactions where id = p_txn for update;
  if o.id is null then raise exception 'Muamala haupo' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.reverse', coalesce(o.org_unit_id, o.jumuiya_id)) then
    raise exception 'Huna ruhusa ya kufuta/kurekebisha muamala (permission denied)' using errcode = '42501';
  end if;
  if o.status <> 'posted' then raise exception 'Muamala haujathibitishwa — hauwezi kurudishwa' using errcode = 'P0001'; end if;
  if o.sign = -1 then raise exception 'Huu tayari ni muamala wa kurudisha (already a reversal)' using errcode = 'P0001'; end if;
  if o.reversed_by_id is not null then raise exception 'Muamala huu umesharudishwa (already reversed)' using errcode = 'P0001'; end if;
  if coalesce(btrim(p_reason),'') = '' then raise exception 'Sababu inahitajika (reason required)' using errcode = 'P0001'; end if;
  v_fy := public.assert_period_open(o.parish_id, p_date);

  insert into public.finance_transactions (
    parish_id, idempotency_key, kind, sign, amount, status, txn_date, financial_year_id, period_month,
    category_id, campaign_id, pledge_id, fund_id, money_account_id, to_account_id,
    parishioner_id, family_id, org_unit_id, jumuiya_id, kigango_id, payer_name, payment_method, reference_no,
    description, reverses_id, reversal_reason, event_id, recorded_by, approved_by, posted_at, legacy_receipt_no)
  values (
    o.parish_id, p_idempotency_key, o.kind, -1, o.amount, 'posted', p_date, v_fy, o.period_month,
    o.category_id, o.campaign_id, o.pledge_id, o.fund_id, o.money_account_id, o.to_account_id,
    o.parishioner_id, o.family_id, o.org_unit_id, o.jumuiya_id, o.kigango_id, o.payer_name, o.payment_method, o.reference_no,
    'Kurudisha muamala #' || o.txn_no || ': ' || p_reason, o.id, p_reason, o.event_id, auth.uid(), auth.uid(), now(), o.legacy_receipt_no)
  returning * into r;

  update public.finance_transactions set reversed_by_id = r.id, reversal_reason = p_reason where id = o.id;
  -- mirror allocations: views multiply allocation amounts by the transaction sign
  insert into public.payment_allocations (transaction_id, pledge_id, amount)
    select r.id, pledge_id, amount from public.payment_allocations where transaction_id = o.id;
  perform public.write_journal(r.id);
  update public.receipts set status = 'void', void_reason = p_reason where transaction_id = o.id;
  update public.envelopes set status = 'distributed', returned_on = null, transaction_id = null where transaction_id = o.id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data, note)
  values (auth.uid(), 'reverse_transaction', 'finance_transactions', o.id::text, to_jsonb(o), to_jsonb(r), p_reason);
  return jsonb_build_object('status','posted','transaction_id',r.id,'txn_no',r.txn_no,'reverses_txn_no',o.txn_no);
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ---------------------------------------------------------------------------
-- EXPENSES: recorded as pending, posted only after a second person approves.
-- ---------------------------------------------------------------------------
create or replace function public.record_expense(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := (p->>'idempotency_key')::uuid;
  v_parish uuid := coalesce((p->>'parish_id')::uuid, public.default_parish_id());
  v_amount numeric(14,2) := round((p->>'amount')::numeric, 2);
  v_date date := coalesce((p->>'txn_date')::date, current_date);
  v_cat public.contribution_categories; v_txn public.finance_transactions; v_fy uuid; v_req uuid;
  v_method text := coalesce(nullif(p->>'payment_method',''), 'cash');
begin
  if v_key is null then raise exception 'idempotency_key inahitajika' using errcode = 'P0001'; end if;
  select * into v_txn from public.finance_transactions where idempotency_key = v_key;
  if v_txn.id is not null then return jsonb_build_object('status','already_recorded','transaction_id',v_txn.id,'txn_no',v_txn.txn_no); end if;
  if not public.has_perm('finance.expense.record', null) then
    raise exception 'Huna ruhusa ya kurekodi matumizi (permission denied)' using errcode = '42501';
  end if;
  if v_amount is null or v_amount <= 0 then raise exception 'Kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
  if coalesce(btrim(p->>'description'),'') = '' then raise exception 'Maelezo ya matumizi yanahitajika' using errcode = 'P0001'; end if;
  select * into v_cat from public.contribution_categories where id = (p->>'category_id')::uuid and parish_id = v_parish and kind = 'expense';
  if v_cat.id is null then raise exception 'Chagua aina ya matumizi (expense category)' using errcode = 'P0001'; end if;
  v_fy := public.assert_period_open(v_parish, v_date);
  insert into public.finance_transactions (parish_id, idempotency_key, kind, amount, status, txn_date, financial_year_id,
    category_id, campaign_id, fund_id, money_account_id, org_unit_id, payer_name, payment_method, reference_no, description,
    event_id, recorded_by)
  values (v_parish, v_key, 'expense', v_amount, 'pending', v_date, v_fy, v_cat.id, (p->>'campaign_id')::uuid,
    coalesce((p->>'fund_id')::uuid, v_cat.fund_id), public.money_account_for(v_parish, v_method, (p->>'money_account_id')::uuid),
    (p->>'org_unit_id')::uuid, nullif(btrim(p->>'payee'),''), v_method, nullif(btrim(p->>'reference_no'),''),
    btrim(p->>'description'), (p->>'event_id')::uuid, auth.uid())
  returning * into v_txn;
  insert into public.approval_requests (parish_id, request_type, transaction_id, requested_by)
  values (v_parish, 'expense', v_txn.id, auth.uid()) returning id into v_req;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'record_expense', 'finance_transactions', v_txn.id::text, to_jsonb(v_txn));
  return jsonb_build_object('status','pending_approval','transaction_id',v_txn.id,'txn_no',v_txn.txn_no,'approval_id',v_req);
end $$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public.decide_approval(p_request uuid, p_approve boolean, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.approval_requests; t public.finance_transactions; f public.funds; v_avail numeric;
begin
  select * into a from public.approval_requests where id = p_request for update;
  if a.id is null or a.status <> 'pending' then raise exception 'Ombi halipo au limeshaamuliwa' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.approve', null) then raise exception 'Huna ruhusa ya kuidhinisha' using errcode = '42501'; end if;
  if a.requested_by = auth.uid() then
    raise exception 'Huwezi kuidhinisha ombi lako mwenyewe (separation of duties)' using errcode = '42501';
  end if;
  select * into t from public.finance_transactions where id = a.transaction_id for update;
  if p_approve then
    perform public.assert_period_open(t.parish_id, t.txn_date);
    select * into f from public.funds where id = t.fund_id;
    if t.kind = 'expense' and f.is_restricted then
      select coalesce(sum(net_amount) filter (where kind = 'income'),0) - coalesce(sum(net_amount) filter (where kind = 'expense'),0)
        into v_avail from public.finance_transactions where fund_id = f.id and status = 'posted';
      if t.amount > v_avail then
        raise exception 'Mfuko maalumu % hauna fedha za kutosha (restricted fund balance % < %)', f.name, v_avail, t.amount using errcode = 'P0001';
      end if;
    end if;
    update public.finance_transactions set status = 'posted', approved_by = auth.uid(), posted_at = now() where id = t.id;
    perform public.write_journal(t.id);
  else
    update public.finance_transactions set status = 'rejected', approved_by = auth.uid() where id = t.id;
  end if;
  update public.approval_requests set status = case when p_approve then 'approved' else 'rejected' end,
         decided_by = auth.uid(), decided_at = now(), decision_note = p_note where id = a.id;
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), case when p_approve then 'approve' else 'reject' end, 'approval_requests', a.id::text, p_note);
  return jsonb_build_object('status', case when p_approve then 'approved' else 'rejected' end, 'transaction_id', t.id);
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- transfer between money accounts (e.g. cash deposited to bank) — not income
create or replace function public.post_transfer(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_key uuid := (p->>'idempotency_key')::uuid; v_parish uuid := coalesce((p->>'parish_id')::uuid, public.default_parish_id());
  v_date date := coalesce((p->>'txn_date')::date, current_date); v_txn public.finance_transactions; v_cat uuid;
begin
  select * into v_txn from public.finance_transactions where idempotency_key = v_key;
  if v_txn.id is not null then return jsonb_build_object('status','already_posted','transaction_id',v_txn.id); end if;
  if not public.has_perm('finance.approve', null) then raise exception 'Huna ruhusa' using errcode = '42501'; end if;
  if (p->>'from_account_id') = (p->>'to_account_id') then raise exception 'Akaunti mbili lazima zitofautiane' using errcode = 'P0001'; end if;
  select id into v_cat from public.contribution_categories where parish_id = v_parish and code = 'TRANSFER';
  insert into public.finance_transactions (parish_id, idempotency_key, kind, amount, status, txn_date, financial_year_id, category_id,
    money_account_id, to_account_id, payment_method, reference_no, description, recorded_by, approved_by, posted_at)
  values (v_parish, v_key, 'transfer', round((p->>'amount')::numeric,2), 'posted', v_date, public.assert_period_open(v_parish, v_date), v_cat,
    public.money_account_for(v_parish, 'cash', (p->>'from_account_id')::uuid), public.money_account_for(v_parish, 'cash', (p->>'to_account_id')::uuid),
    'other', nullif(btrim(p->>'reference_no'),''), coalesce(nullif(btrim(p->>'description'),''), 'Uhamisho wa fedha'), auth.uid(), auth.uid(), now())
  returning * into v_txn;
  perform public.write_journal(v_txn.id);
  return jsonb_build_object('status','posted','transaction_id',v_txn.id,'txn_no',v_txn.txn_no);
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ---------------------------------------------------------------------------
-- PLEDGES
-- ---------------------------------------------------------------------------
create or replace function public.create_pledge(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_parish uuid := coalesce((p->>'parish_id')::uuid, public.default_parish_id());
  v_attr record; v_pl public.pledges; c public.campaigns;
begin
  select * into c from public.campaigns where id = (p->>'campaign_id')::uuid and parish_id = v_parish;
  if c.id is null then raise exception 'Kampeni haipo' using errcode = 'P0001'; end if;
  if c.status = 'closed' then raise exception 'Kampeni imefungwa' using errcode = 'P0001'; end if;
  select * into v_attr from public.resolve_attribution((p->>'parishioner_id')::uuid, (p->>'family_id')::uuid, (p->>'org_unit_id')::uuid);
  if not public.has_perm('finance.pledge', coalesce(v_attr.org_unit_id, v_attr.jumuiya_id)) then
    raise exception 'Huna ruhusa ya kuweka ahadi' using errcode = '42501';
  end if;
  insert into public.pledges (parish_id, campaign_id, parishioner_id, family_id, org_unit_id, amount, pledged_on, due_on,
                              jumuiya_id, kigango_id, created_by)
  values (v_parish, c.id, (p->>'parishioner_id')::uuid,
          case when nullif(p->>'parishioner_id','') is null then (p->>'family_id')::uuid end,
          case when nullif(p->>'parishioner_id','') is null and nullif(p->>'family_id','') is null then (p->>'org_unit_id')::uuid end,
          round((p->>'amount')::numeric, 2), coalesce((p->>'pledged_on')::date, current_date), (p->>'due_on')::date,
          v_attr.jumuiya_id, v_attr.kigango_id, auth.uid())
  returning * into v_pl;
  return jsonb_build_object('status','created','pledge_id',v_pl.id);
exception when unique_violation then
  raise exception 'Mlipaji huyu tayari ana ahadi hai kwenye kampeni hii (active pledge exists)' using errcode = 'P0001';
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- change the pledged amount (not the payments) — logged in the audit trail
create or replace function public.update_pledge_amount(p_pledge uuid, p_amount numeric, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pl public.pledges;
begin
  select * into pl from public.pledges where id = p_pledge for update;
  if pl.id is null or pl.status <> 'active' then raise exception 'Ahadi haipo/haiko hai' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.pledge', coalesce(pl.org_unit_id, pl.jumuiya_id)) then raise exception 'Huna ruhusa' using errcode = '42501'; end if;
  if coalesce(btrim(p_reason),'') = '' then raise exception 'Sababu inahitajika' using errcode = 'P0001'; end if;
  update public.pledges set amount = round(p_amount, 2), status_reason = p_reason where id = p_pledge;
  return jsonb_build_object('status','updated');
end $$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public.cancel_pledge(p_pledge uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pl public.pledges; v_received numeric;
begin
  select * into pl from public.pledges where id = p_pledge for update;
  if pl.id is null or pl.status <> 'active' then raise exception 'Ahadi haipo/haiko hai' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.pledge', coalesce(pl.org_unit_id, pl.jumuiya_id)) then raise exception 'Huna ruhusa' using errcode = '42501'; end if;
  select coalesce(sum(a.amount * t.sign),0) into v_received
    from public.payment_allocations a join public.finance_transactions t on t.id = a.transaction_id
   where a.pledge_id = pl.id and t.status = 'posted';
  if v_received <> 0 then
    raise exception 'Ahadi ina malipo ya TZS % — punguza kiasi badala ya kufuta (pledge has payments)', v_received using errcode = 'P0001';
  end if;
  update public.pledges set status = 'cancelled', status_reason = p_reason where id = pl.id;
  return jsonb_build_object('status','cancelled');
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- Move the unpaid part of a pledge into a new campaign (e.g. Mavuno 2025 → 2026)
-- without double counting: the old pledge is closed at what was paid.
create or replace function public.carry_forward_pledge(p_pledge uuid, p_new_campaign uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pl public.pledges; b record; n public.pledges;
begin
  select * into pl from public.pledges where id = p_pledge for update;
  if pl.id is null or pl.status <> 'active' then raise exception 'Ahadi haipo/haiko hai' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.pledge', coalesce(pl.org_unit_id, pl.jumuiya_id)) then raise exception 'Huna ruhusa' using errcode = '42501'; end if;
  select * into b from public.v_pledge_balances where pledge_id = pl.id;
  if b.outstanding <= 0 then raise exception 'Hakuna deni la kuhamisha (nothing outstanding)' using errcode = 'P0001'; end if;
  insert into public.pledges (parish_id, campaign_id, parishioner_id, family_id, org_unit_id, amount, pledged_on, due_on,
                              status, carried_from_id, jumuiya_id, kigango_id, created_by)
  values (pl.parish_id, p_new_campaign, pl.parishioner_id, pl.family_id, pl.org_unit_id, b.outstanding, current_date, null,
          'active', pl.id, pl.jumuiya_id, pl.kigango_id, auth.uid())
  returning * into n;
  update public.pledges set status = 'carried_forward', status_reason = 'Deni limehamishiwa ahadi ' || n.id where id = pl.id;
  return jsonb_build_object('status','carried','new_pledge_id',n.id,'amount',b.outstanding);
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- ---------------------------------------------------------------------------
-- PERIOD LOCKING AND YEAR CLOSING
-- ---------------------------------------------------------------------------
create or replace function public.ensure_periods(p_fy uuid)
returns void language plpgsql security definer set search_path = public as $$
declare fy public.financial_years; d date;
begin
  select * into fy from public.financial_years where id = p_fy;
  d := date_trunc('month', fy.starts_on)::date;
  while d <= fy.ends_on loop
    insert into public.accounting_periods (financial_year_id, period_start, period_end)
    values (fy.id, greatest(d, fy.starts_on), least((d + interval '1 month - 1 day')::date, fy.ends_on))
    on conflict (financial_year_id, period_start) do nothing;
    d := (d + interval '1 month')::date;
  end loop;
end $$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public.set_period_lock(p_period uuid, p_locked boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('finance.period.lock', null) then raise exception 'Huna ruhusa' using errcode = '42501'; end if;
  update public.accounting_periods set is_locked = p_locked,
         locked_at = case when p_locked then now() end, locked_by = case when p_locked then auth.uid() end
   where id = p_period;
  insert into public.audit_log (actor_id, action, table_name, row_id) values (auth.uid(), case when p_locked then 'lock_period' else 'unlock_period' end, 'accounting_periods', p_period::text);
  return jsonb_build_object('status', case when p_locked then 'locked' else 'unlocked' end);
end $$;

-- source: migration/20261015_03_finance_functions.sql
create or replace function public.close_financial_year(p_fy uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_pending int;
begin
  if not public.has_perm('finance.period.lock', null) then raise exception 'Huna ruhusa' using errcode = '42501'; end if;
  select count(*) into v_pending from public.finance_transactions where financial_year_id = p_fy and status = 'pending';
  if v_pending > 0 then raise exception 'Kuna miamala % inayosubiri idhini — iamue kwanza', v_pending using errcode = 'P0001'; end if;
  perform public.ensure_periods(p_fy);
  update public.accounting_periods set is_locked = true, locked_at = now(), locked_by = auth.uid() where financial_year_id = p_fy;
  update public.financial_years set status = 'closed', closed_at = now(), closed_by = auth.uid() where id = p_fy;
  insert into public.audit_log (actor_id, action, table_name, row_id) values (auth.uid(), 'close_financial_year', 'financial_years', p_fy::text);
  return jsonb_build_object('status','closed');
end $$;

-- source: migration/20261015_03_finance_functions.sql
-- receipt reprint counter (the receipt content never changes)
create or replace function public.mark_receipt_printed(p_receipt uuid)
returns void language sql security definer set search_path = public as $$
  update public.receipts set print_count = print_count + 1, last_printed_at = now()
   where id = p_receipt
     and exists (select 1 from public.finance_transactions t where t.id = receipts.transaction_id)
     and (public.has_perm_anywhere('finance.read')
          or exists (select 1 from public.finance_transactions t where t.id = receipts.transaction_id
                     and (t.parishioner_id = public.my_parishioner_id() or t.family_id = public.my_family_id())))
$$;

-- source: migration/20261015_03_finance_functions.sql
-- public receipt verification by number + code (no personal data returned)
create or replace function public.verify_receipt(p_receipt_no text, p_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce((select jsonb_build_object('valid', r.status = 'valid', 'status', r.status, 'receipt_no', r.receipt_no,
                    'amount', r.amount, 'issued_at', r.issued_at, 'parish', p.official_name)
                   from public.receipts r join public.parishes p on p.id = r.parish_id
                   where r.receipt_no = p_receipt_no and r.verification_code = upper(p_code)),
                  jsonb_build_object('valid', false, 'status', 'not_found'))
$$;

-- source: migration/20261015_04_finance_views.sql
-- ============================================================================
-- Minga Parish Management System — migration 04: calculation engine (read side)
--   These views/functions replace the workbook's SUM / SUMIFS / VLOOKUP report
--   formulas. All are SECURITY INVOKER, so Row Level Security limits each user
--   to the communities they may see. Only status = 'posted' rows count;
--   reversals carry sign = -1 so every total nets out automatically.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Ledger with names (replaces 'MIAMALA-YOTE' VLOOKUP-by-receipt sheet)
-- ---------------------------------------------------------------------------
create or replace view public.v_ledger as
select t.id, t.txn_no, t.parish_id, t.kind, t.sign, t.amount, t.net_amount, t.status, t.txn_date,
       fy.label as financial_year, t.period_month,
       t.category_id, c.code as category_code, c.name_sw as category_name, c.kind as category_kind,
       t.campaign_id, cp.name as campaign_name, cp.campaign_year,
       t.pledge_id, t.fund_id, f.name as fund_name, t.money_account_id, a.name as money_account_name,
       t.parishioner_id, t.family_id, fam.family_name, t.org_unit_id, ou.name as org_unit_name,
       t.jumuiya_id, j.name as jumuiya_name, t.kigango_id, k.name as kigango_name,
       t.payer_name, t.payment_method, t.reference_no, t.description,
       t.reverses_id, t.reversed_by_id, t.reversal_reason,
       r.receipt_no, r.status as receipt_status, t.legacy_receipt_no,
       t.recorded_by, t.approved_by, t.posted_at, t.created_at, t.event_id, t.envelope_id
from public.finance_transactions t
join public.financial_years fy on fy.id = t.financial_year_id
join public.contribution_categories c on c.id = t.category_id
left join public.campaigns cp on cp.id = t.campaign_id
left join public.funds f on f.id = t.fund_id
left join public.ledger_accounts a on a.id = t.money_account_id
left join public.families fam on fam.id = t.family_id
left join public.org_units ou on ou.id = t.org_unit_id
left join public.org_units j on j.id = t.jumuiya_id
left join public.org_units k on k.id = t.kigango_id
left join public.receipts r on r.transaction_id = t.id;

-- source: migration/20261015_04_finance_views.sql
-- ---------------------------------------------------------------------------
-- Pledge balances (replaces PANGIWA / TOA / BADO-ZIADA / % columns)
--   received    = payments applied to the pledge (reversals subtract)
--   paid        = part of received that counts against the pledge (≤ pledge)
--   outstanding = pledge − paid, never negative
--   excess      = received above the pledge, shown separately (never as negative debt)
-- ---------------------------------------------------------------------------
create or replace view public.v_pledge_balances as
select pl.id as pledge_id, pl.parish_id, pl.campaign_id, cp.name as campaign_name, cp.campaign_year,
       cp.category_id, c.code as category_code, c.name_sw as category_name,
       pl.parishioner_id, pr.full_name as parishioner_name, pl.family_id, fam.family_name,
       pl.org_unit_id, ou.name as org_unit_name,
       coalesce(pl.jumuiya_id, ou.id) as jumuiya_id, pl.kigango_id,
       pl.amount as pledged, pl.status, pl.pledged_on, pl.due_on, pl.carried_from_id,
       coalesce(x.received, 0) as received,
       least(coalesce(x.received, 0), pl.amount) as paid,
       case when pl.status = 'active' then greatest(pl.amount - coalesce(x.received, 0), 0) else 0 end as outstanding,
       greatest(coalesce(x.received, 0) - pl.amount, 0) as excess,
       round(least(coalesce(x.received, 0) / pl.amount, 1) * 100, 2) as completion_pct,
       x.payment_count, x.last_payment_on,
       (pl.status = 'active' and pl.due_on is not null and pl.due_on < current_date
        and coalesce(x.received, 0) < pl.amount) as is_overdue,
       pl.source, cp.giver_level, cp.amount_mode, cp.frequency
from public.pledges pl
join public.campaigns cp on cp.id = pl.campaign_id
join public.contribution_categories c on c.id = cp.category_id
left join public.parishioners pr on pr.id = pl.parishioner_id
left join public.families fam on fam.id = pl.family_id
left join public.org_units ou on ou.id = pl.org_unit_id
left join lateral (
  select sum(a.amount * t.sign) as received,
         count(*) filter (where t.sign = 1) - count(*) filter (where t.sign = -1) as payment_count,
         max(t.txn_date) filter (where t.sign = 1) as last_payment_on
  from public.payment_allocations a
  join public.finance_transactions t on t.id = a.transaction_id and t.status = 'posted'
  where a.pledge_id = pl.id
) x on true
where pl.status <> 'cancelled';

-- source: migration/20261015_04_finance_views.sql
-- ---------------------------------------------------------------------------
-- Campaign progress (whole campaign)
-- ---------------------------------------------------------------------------
create or replace view public.v_campaign_progress as
select cp.id as campaign_id, cp.parish_id, cp.name, cp.campaign_year, cp.status, cp.starts_on, cp.ends_on,
       c.id as category_id, c.code as category_code, c.name_sw as category_name, c.kind as category_kind,
       coalesce(cp.target_amount, tg.target_total, 0) as target,
       coalesce(pb.pledged, 0) as pledged,
       coalesce(pb.outstanding, 0) as outstanding_pledges,
       coalesce(pb.excess, 0) as pledge_excess,
       coalesce(col.collected, 0) as collected,
       coalesce(col.payers, 0) as payers,
       case when coalesce(cp.target_amount, tg.target_total, 0) > 0
            then round(coalesce(col.collected, 0) / coalesce(cp.target_amount, tg.target_total) * 100, 2) end as target_pct
from public.campaigns cp
join public.contribution_categories c on c.id = cp.category_id
left join (select campaign_id, sum(target_amount) as target_total from public.campaign_targets group by campaign_id) tg
       on tg.campaign_id = cp.id
left join (select campaign_id, sum(pledged) as pledged, sum(outstanding) as outstanding, sum(excess) as excess
           from public.v_pledge_balances where status = 'active' group by campaign_id) pb on pb.campaign_id = cp.id
left join (select campaign_id, sum(net_amount) as collected,
                  count(distinct coalesce(parishioner_id::text, family_id::text, org_unit_id::text, lower(payer_name))) as payers
           from public.finance_transactions where status = 'posted' and kind = 'income' group by campaign_id) col
       on col.campaign_id = cp.id;

-- source: migration/20261015_04_finance_views.sql
-- ---------------------------------------------------------------------------
-- Campaign progress per community (replaces RIPORT YA MAVUNO / UJENZI,
-- REPT JUMUIYA…, VIGAN-… report sheets and the ledger's K/L/N/O columns:
--   WALICHOPANGIWA (target) · WALICHOTOA (collected) · KIASI BADO · % YA UTOAJI)
-- p_level: 'jumuiya' or 'kigango'
-- ---------------------------------------------------------------------------
create or replace function public.campaign_org_progress(p_campaign uuid, p_level text default 'jumuiya')
returns table (org_unit_id uuid, org_unit_name text, kigango_name text, target numeric, pledged numeric,
               collected numeric, balance numeric, excess numeric, pct numeric, payers bigint)
language sql stable set search_path = public as $$
  with units as (
    select o.id, o.name, k.name as kname
    from public.org_units o
    left join public.org_units k on k.id = public.org_ancestor_of_type(o.id, 'kigango')
    where o.unit_type = p_level or (p_level = 'jumuiya' and o.unit_type = 'group')
  ),
  tgt as (
    select case when p_level = 'kigango' then public.org_ancestor_of_type(ct.org_unit_id, 'kigango') else ct.org_unit_id end as uid,
           sum(ct.target_amount) as target
    from public.campaign_targets ct where ct.campaign_id = p_campaign group by 1
  ),
  col as (
    select case when p_level = 'kigango' then t.kigango_id else coalesce(t.jumuiya_id, t.org_unit_id) end as uid,
           sum(t.net_amount) as collected,
           count(distinct coalesce(t.parishioner_id::text, t.family_id::text, lower(t.payer_name))) as payers
    from public.finance_transactions t
    where t.campaign_id = p_campaign and t.status = 'posted' and t.kind = 'income'
    group by 1
  ),
  pld as (
    select case when p_level = 'kigango' then b.kigango_id else b.jumuiya_id end as uid, sum(b.pledged) as pledged
    from public.v_pledge_balances b where b.campaign_id = p_campaign and b.status = 'active' group by 1
  )
  select u.id, u.name, u.kname,
         coalesce(tgt.target, 0), coalesce(pld.pledged, 0), coalesce(col.collected, 0),
         greatest(coalesce(tgt.target, 0) - coalesce(col.collected, 0), 0),
         greatest(coalesce(col.collected, 0) - coalesce(tgt.target, 0), 0),
         case when coalesce(tgt.target, 0) > 0 then round(coalesce(col.collected, 0) / tgt.target * 100, 2) end,
         coalesce(col.payers, 0)
  from units u
  left join tgt on tgt.uid = u.id
  left join col on col.uid = u.id
  left join pld on pld.uid = u.id
  where tgt.uid is not null or col.uid is not null or pld.uid is not null
  order by u.kname nulls first, u.name
$$;

-- source: migration/20261015_04_finance_views.sql
-- ---------------------------------------------------------------------------
-- SUMIFS engine: totals by community level, category and period
--   p_level: 'parish' | 'kigango' | 'jumuiya' | 'family' | 'parishioner'
-- ---------------------------------------------------------------------------
create or replace function public.contribution_totals(
  p_from date, p_to date, p_level text default 'jumuiya',
  p_category uuid default null, p_campaign uuid default null, p_scope uuid default null)
returns table (group_id uuid, group_name text, category_id uuid, category_name text,
               total numeric, payments bigint, reversals bigint)
language sql stable set search_path = public as $$
  select case p_level when 'parish' then t.parish_id when 'kigango' then t.kigango_id
                      when 'jumuiya' then coalesce(t.jumuiya_id, t.org_unit_id)
                      when 'family' then t.family_id else t.parishioner_id end,
         case p_level when 'parish' then (select official_name from public.parishes where id = t.parish_id)
                      when 'kigango' then (select name from public.org_units where id = t.kigango_id)
                      when 'jumuiya' then (select name from public.org_units where id = coalesce(t.jumuiya_id, t.org_unit_id))
                      when 'family' then (select family_name from public.families where id = t.family_id)
                      else (select full_name from public.parishioners where id = t.parishioner_id) end,
         t.category_id, c.name_sw,
         sum(t.net_amount), count(*) filter (where t.sign = 1), count(*) filter (where t.sign = -1)
  from public.finance_transactions t
  join public.contribution_categories c on c.id = t.category_id
  where t.status = 'posted' and t.kind = 'income'
    and t.txn_date between p_from and p_to
    and (p_category is null or t.category_id = p_category)
    and (p_campaign is null or t.campaign_id = p_campaign)
    and (case when p_scope is null then true else coalesce(t.org_unit_id, t.jumuiya_id) = any ((select public.units_within(p_scope))::uuid[]) end)
  group by 1, 2, 3, 4
  order by 2, 4
$$;

-- source: migration/20261015_04_finance_views.sql
-- monthly totals for a year (dashboard trend, MONTHLY / ANNUAL collection reports)
create or replace function public.monthly_totals(p_year int, p_scope uuid default null)
returns table (month date, income numeric, expense numeric, zaka numeric, mavuno numeric, ujenzi numeric,
               sadaka numeric, special numeric, other numeric)
language sql stable set search_path = public as $$
  with m as (select generate_series(make_date(p_year,1,1), make_date(p_year,12,1), interval '1 month')::date as month)
  select m.month,
    coalesce(sum(t.net_amount) filter (where t.kind = 'income'), 0),
    coalesce(sum(t.net_amount) filter (where t.kind = 'expense'), 0),
    coalesce(sum(t.net_amount) filter (where t.kind = 'income' and c.kind = 'zaka'), 0),
    coalesce(sum(t.net_amount) filter (where t.kind = 'income' and c.kind = 'mavuno'), 0),
    coalesce(sum(t.net_amount) filter (where t.kind = 'income' and c.kind = 'ujenzi'), 0),
    coalesce(sum(t.net_amount) filter (where t.kind = 'income' and c.kind = 'sadaka'), 0),
    coalesce(sum(t.net_amount) filter (where t.kind = 'income' and c.kind in ('special','shukrani')), 0),
    coalesce(sum(t.net_amount) filter (where t.kind = 'income' and c.kind = 'income_other'), 0)
  from m
  left join public.finance_transactions t
    on t.status = 'posted' and date_trunc('month', t.txn_date)::date = m.month
   and (case when p_scope is null then true else coalesce(t.org_unit_id, t.jumuiya_id) = any ((select public.units_within(p_scope))::uuid[]) end)
  left join public.contribution_categories c on c.id = t.category_id
  group by m.month order by m.month
$$;

-- source: migration/20261015_04_finance_views.sql
-- ---------------------------------------------------------------------------
-- ZAKA: January–December grid per person / family / community
--   (replaces PAROKIA DATA BASE columns Q…BL and the BM/BN/BO/BP counters —
--    with the legacy month-count bugs fixed, see FORMULA_MAPPING.md)
-- ---------------------------------------------------------------------------
create or replace function public.zaka_grid(p_year int, p_level text default 'parishioner', p_scope uuid default null)
returns table (group_id uuid, group_name text, jumuiya_name text,
               m01 numeric, m02 numeric, m03 numeric, m04 numeric, m05 numeric, m06 numeric,
               m07 numeric, m08 numeric, m09 numeric, m10 numeric, m11 numeric, m12 numeric,
               total numeric, months_paid int, months_unpaid int)
language sql stable set search_path = public as $$
  with z as (
    select case p_level when 'parishioner' then t.parishioner_id when 'family' then t.family_id
                        when 'jumuiya' then t.jumuiya_id else t.kigango_id end as gid,
           extract(month from t.period_month)::int as m, sum(t.net_amount) as amt
    from public.finance_transactions t
    join public.contribution_categories c on c.id = t.category_id and c.kind = 'zaka'
    where t.status = 'posted' and t.kind = 'income'
      and t.period_month >= make_date(p_year, 1, 1) and t.period_month < make_date(p_year + 1, 1, 1)
      and (case when p_scope is null then true else coalesce(t.org_unit_id, t.jumuiya_id) = any ((select public.units_within(p_scope))::uuid[]) end)
    group by 1, 2
  ),
  -- months elapsed in the year (a month not yet reached is not "unpaid")
  lim as (select case when p_year < extract(year from current_date) then 12
                      when p_year > extract(year from current_date) then 0
                      else extract(month from current_date)::int end as months)
  select z.gid,
         case p_level when 'parishioner' then (select full_name from public.parishioners where id = z.gid)
                      when 'family' then (select family_name from public.families where id = z.gid)
                      else (select name from public.org_units where id = z.gid) end,
         case p_level when 'parishioner' then (select o.name from public.parishioners p join public.org_units o on o.id = p.jumuiya_id where p.id = z.gid)
                      when 'family' then (select o.name from public.families f join public.org_units o on o.id = f.jumuiya_id where f.id = z.gid)
                      else null end,
         sum(amt) filter (where m = 1), sum(amt) filter (where m = 2), sum(amt) filter (where m = 3),
         sum(amt) filter (where m = 4), sum(amt) filter (where m = 5), sum(amt) filter (where m = 6),
         sum(amt) filter (where m = 7), sum(amt) filter (where m = 8), sum(amt) filter (where m = 9),
         sum(amt) filter (where m = 10), sum(amt) filter (where m = 11), sum(amt) filter (where m = 12),
         sum(amt),
         (count(*) filter (where amt > 0))::int,
         greatest((select months from lim) - (count(*) filter (where amt > 0 and m <= (select months from lim)))::int, 0)
  from z
  group by z.gid
  order by 3 nulls last, 2
$$;

-- source: migration/20261015_04_finance_views.sql
-- ---------------------------------------------------------------------------
-- Accounting views
-- ---------------------------------------------------------------------------
create or replace view public.v_account_balances as
select a.id as account_id, a.parish_id, a.code, a.name, a.account_type, a.money_kind,
       coalesce(sum(l.debit), 0) as total_debit, coalesce(sum(l.credit), 0) as total_credit,
       case when a.account_type in ('asset','expense') then coalesce(sum(l.debit) - sum(l.credit), 0)
            else coalesce(sum(l.credit) - sum(l.debit), 0) end as balance
from public.ledger_accounts a
left join public.journal_lines l on l.account_id = a.id
group by a.id;

-- source: migration/20261015_04_finance_views.sql
create or replace view public.v_fund_balances as
select f.id as fund_id, f.parish_id, f.code, f.name, f.is_restricted,
       coalesce(sum(t.net_amount) filter (where t.kind = 'income'), 0) as income,
       coalesce(sum(t.net_amount) filter (where t.kind = 'expense'), 0) as expenses,
       coalesce(sum(t.net_amount) filter (where t.kind = 'income'), 0)
       - coalesce(sum(t.net_amount) filter (where t.kind = 'expense'), 0) as balance
from public.funds f
left join public.finance_transactions t on t.fund_id = f.id and t.status = 'posted'
group by f.id;

-- source: migration/20261015_04_finance_views.sql
-- cashbook with opening balance and running balance for one money account
create or replace function public.cashbook(p_account uuid, p_from date, p_to date)
returns table (txn_date date, txn_no bigint, receipt_no text, description text, payer text,
               money_in numeric, money_out numeric, balance numeric)
language sql stable set search_path = public as $$
  with mv as (
    select t.txn_date, t.txn_no, r.receipt_no,
           coalesce(t.description, c.name_sw) as description, t.payer_name,
           case when (t.kind in ('income','opening_balance','adjustment') and t.money_account_id = p_account)
                  or (t.kind = 'transfer' and t.to_account_id = p_account) then t.net_amount else 0 end as money_in,
           case when (t.kind = 'expense' and t.money_account_id = p_account)
                  or (t.kind = 'transfer' and t.money_account_id = p_account) then t.net_amount else 0 end as money_out
    from public.finance_transactions t
    join public.contribution_categories c on c.id = t.category_id
    left join public.receipts r on r.transaction_id = t.id
    where t.status = 'posted' and (t.money_account_id = p_account or t.to_account_id = p_account)
  ),
  opening as (select coalesce(sum(money_in - money_out), 0) as bal from mv where txn_date < p_from)
  select null::date, null::bigint, null::text, 'SALIO LA KUANZIA (opening balance)', null::text, null::numeric, null::numeric,
         (select bal from opening)
  union all
  select txn_date, txn_no, receipt_no, description, payer_name, money_in, money_out,
         (select bal from opening) + sum(money_in - money_out) over (order by txn_date, txn_no)
  from mv where txn_date between p_from and p_to
$$;

-- source: migration/20261015_04_finance_views.sql
create or replace view public.v_receipt_register as
select r.id, r.receipt_no, r.series, r.seq, r.issued_at, r.status, r.void_reason, r.print_count,
       r.payer_name, r.amount, r.amount_words_sw, r.receiving_officer,
       t.txn_no, t.txn_date, t.payment_method, t.reference_no, c.name_sw as category_name,
       j.name as jumuiya_name, k.name as kigango_name, t.parishioner_id, t.family_id, t.jumuiya_id, t.kigango_id
from public.receipts r
join public.finance_transactions t on t.id = r.transaction_id
join public.contribution_categories c on c.id = t.category_id
left join public.org_units j on j.id = t.jumuiya_id
left join public.org_units k on k.id = t.kigango_id;

-- source: migration/20261015_04_finance_views.sql
-- ---------------------------------------------------------------------------
-- Integrity / reconciliation checks (Uhakiki wa Fedha)
-- ---------------------------------------------------------------------------
create or replace function public.finance_integrity_checks()
returns table (check_code text, description text, problem_count bigint, ok boolean)
language sql stable set search_path = public as $$
  with checks as (
    select 'posted_without_journal' as code, 'Miamala iliyothibitishwa bila journal' as d,
           (select count(*) from public.finance_transactions t where t.status = 'posted'
              and not exists (select 1 from public.journal_entries e where e.transaction_id = t.id)) as n
    union all
    select 'unbalanced_journal', 'Journal zisizolingana (debit ≠ credit)',
           (select count(*) from (select entry_id from public.journal_lines group by entry_id having sum(debit) <> sum(credit)) x)
    union all
    select 'journal_amount_mismatch', 'Journal ≠ kiasi cha muamala',
           (select count(*) from public.finance_transactions t join public.journal_entries e on e.transaction_id = t.id
             where (select sum(debit) from public.journal_lines l where l.entry_id = e.id) <> t.amount)
    union all
    select 'income_without_receipt', 'Mapato yasiyo na risiti (mbali na kumbukumbu za zamani)',
           (select count(*) from public.finance_transactions t where t.status = 'posted' and t.kind = 'income' and t.sign = 1
              and t.import_batch_id is null and not exists (select 1 from public.receipts r where r.transaction_id = t.id))
    union all
    select 'allocation_exceeds_payment', 'Mgawanyo unaozidi kiasi cha malipo',
           (select count(*) from (select a.transaction_id from public.payment_allocations a join public.finance_transactions t on t.id = a.transaction_id
              group by a.transaction_id, t.amount having sum(a.amount) > t.amount) x)
    union all
    select 'reversal_link_broken', 'Reversal zisizo na kiungo sahihi',
           (select count(*) from public.finance_transactions o where o.reversed_by_id is not null
              and not exists (select 1 from public.finance_transactions r where r.id = o.reversed_by_id and r.reverses_id = o.id and r.amount = o.amount))
    union all
    select 'pending_expenses', 'Matumizi yanayosubiri idhini',
           (select count(*) from public.finance_transactions where status = 'pending')
    union all
    select 'ledger_vs_accounts', 'Jumla ya mapato (ledger) ≠ jumla ya akaunti za mapato',
           (select case when abs(coalesce((select sum(net_amount) from public.finance_transactions where status = 'posted' and kind = 'income'),0)
                   - coalesce((select sum(l.credit - l.debit) from public.journal_lines l join public.ledger_accounts a on a.id = l.account_id and a.account_type = 'income'),0)) < 0.005
                   then 0 else 1 end)
  )
  select code, d, n, n = 0 or code = 'pending_expenses' from checks
$$;

-- source: migration/20261015_04_finance_views.sql
-- ---------------------------------------------------------------------------
-- Dashboard summary (one round trip for the finance dashboard)
-- ---------------------------------------------------------------------------
-- integrity alerts are for parish-wide finance roles; for anyone else they would be
-- computed over the whole ledger and then hidden by RLS anyway
create or replace function public.dashboard_alerts()
returns jsonb language sql stable set search_path = public as $$
  select case when public.has_perm('finance.read')
              then (select jsonb_agg(to_jsonb(c)) from public.finance_integrity_checks() c where not c.ok) end
$$;

-- source: migration/20261015_04_finance_views.sql
create or replace function public.parish_dashboard(p_year int default extract(year from current_date)::int, p_scope uuid default null)
returns jsonb language sql stable set search_path = public as $$
  with t as (
    select t.*, c.kind as ck from public.finance_transactions t join public.contribution_categories c on c.id = t.category_id
    where t.status = 'posted'
      and (case when p_scope is null then true else coalesce(t.org_unit_id, t.jumuiya_id) = any ((select public.units_within(p_scope))::uuid[]) end)
  ),
  y as (select * from t where extract(year from txn_date) = p_year)
  select jsonb_build_object(
    'year', p_year,
    'counts', jsonb_build_object(
       'parishioners', (select count(*) from public.parishioners where membership_status = 'active'
                          and (case when p_scope is null then true else jumuiya_id = any ((select public.units_within(p_scope))::uuid[]) end)),
       'families', (select count(*) from public.families where status = 'active'
                          and (case when p_scope is null then true else jumuiya_id = any ((select public.units_within(p_scope))::uuid[]) end)),
       'jumuiya', (select count(*) from public.org_units where unit_type = 'jumuiya' and is_active
                          and (case when p_scope is null then true else id = any ((select public.units_within(p_scope))::uuid[]) end)),
       'vigango', (select count(*) from public.org_units where unit_type = 'kigango' and is_active
                          and (case when p_scope is null then true else id = any ((select public.units_within(p_scope))::uuid[]) end))),
    'totals', jsonb_build_object(
       'income_year', coalesce((select sum(net_amount) from y where kind = 'income'), 0),
       'income_month', coalesce((select sum(net_amount) from y where kind = 'income'
                                  and date_trunc('month', txn_date) = date_trunc('month', current_date)), 0),
       'expenses_year', coalesce((select sum(net_amount) from y where kind = 'expense'), 0),
       'zaka', coalesce((select sum(net_amount) from y where kind = 'income' and ck = 'zaka'), 0),
       'mavuno', coalesce((select sum(net_amount) from y where kind = 'income' and ck = 'mavuno'), 0),
       'ujenzi', coalesce((select sum(net_amount) from y where kind = 'income' and ck = 'ujenzi'), 0),
       'sadaka', coalesce((select sum(net_amount) from y where kind = 'income' and ck = 'sadaka'), 0),
       'special', coalesce((select sum(net_amount) from y where kind = 'income' and ck in ('special','shukrani')), 0),
       'outstanding_pledges', coalesce((select sum(outstanding) from public.v_pledge_balances b where b.status = 'active'
                                        and (case when p_scope is null then true else b.jumuiya_id = any ((select public.units_within(p_scope))::uuid[]) end)), 0),
       'cash_available', coalesce((select sum(net_amount) filter (where kind in ('income','opening_balance','adjustment'))
                                   - coalesce(sum(net_amount) filter (where kind = 'expense'), 0) from t), 0)),
    'monthly', (select jsonb_agg(to_jsonb(m) order by m.month) from public.monthly_totals(p_year, p_scope) m),
    'campaigns', (select jsonb_agg(to_jsonb(v) order by v.collected desc) from public.v_campaign_progress v
                   where v.campaign_year = p_year and p_scope is null),
    'recent', (select jsonb_agg(x) from (select txn_no, txn_date, payer_name, category_name, net_amount,
                                                 coalesce(receipt_no, 'Excel #' || legacy_receipt_no) as receipt_no,
                                                 coalesce(jumuiya_name, org_unit_name, kigango_name) as jumuiya_name
                                          from public.v_ledger l where l.status = 'posted' and l.txn_date <= current_date
                                            and (case when p_scope is null then true else coalesce(l.org_unit_id, l.jumuiya_id) = any ((select public.units_within(p_scope))::uuid[]) end)
                                          order by l.txn_date desc, l.txn_no desc limit 10) x),
    'alerts', public.dashboard_alerts()
  )
$$;

-- source: migration/20261015_05_rls.sql
-- ============================================================================
-- Minga Parish Management System — migration 05: roles, permissions and RLS
--   The browser only ever uses the anon key; everything below is what actually
--   protects the data. Ledger tables have NO insert/update/delete policies:
--   writes happen only through the SECURITY DEFINER posting functions.
-- ============================================================================

insert into public.parish_roles (code, name_sw, name_en, scoped, sort_order) values
  ('parish_admin',   'Msimamizi wa Mfumo wa Parokia', 'Parish Administrator', false, 10),
  ('parish_priest',  'Paroko',                        'Parish Priest',        false, 20),
  ('accountant',     'Mhasibu wa Parokia',            'Parish Accountant',    false, 30),
  ('treasurer',      'Mtunza Hazina',                 'Parish Treasurer',     false, 40),
  ('kigango_leader', 'Kiongozi wa Kigango',           'Kigango Leader',       true,  50),
  ('jumuiya_leader', 'Kiongozi wa Jumuiya',           'Jumuiya Leader',       true,  60),
  ('data_entry',     'Karani wa Kuingiza Taarifa',    'Data Entry Officer',   false, 70),
  ('auditor',        'Mkaguzi',                       'Auditor',              false, 80),
  ('member',         'Muumini',                       'Member',               false, 90)
on conflict (code) do update set name_sw = excluded.name_sw, name_en = excluded.name_en, scoped = excluded.scoped;

-- source: migration/20261015_05_rls.sql
insert into public.role_permissions (role_code, permission)
select r, p from (values
  ('parish_admin','parish.configure'), ('parish_admin','users.manage'), ('parish_admin','registry.read'), ('parish_admin','registry.write'),
  ('parish_admin','finance.read'), ('parish_admin','finance.record'), ('parish_admin','finance.pledge'), ('parish_admin','finance.reverse'),
  ('parish_admin','finance.approve'), ('parish_admin','finance.expense.record'), ('parish_admin','finance.configure'),
  ('parish_admin','finance.period.lock'), ('parish_admin','finance.import'), ('parish_admin','audit.read'),
  ('parish_priest','registry.read'), ('parish_priest','finance.read'), ('parish_priest','finance.approve'), ('parish_priest','audit.read'),
  ('accountant','registry.read'), ('accountant','finance.read'), ('accountant','finance.record'), ('accountant','finance.pledge'),
  ('accountant','finance.reverse'), ('accountant','finance.approve'), ('accountant','finance.expense.record'),
  ('accountant','finance.configure'), ('accountant','finance.period.lock'), ('accountant','finance.import'), ('accountant','audit.read'),
  ('treasurer','registry.read'), ('treasurer','finance.read'), ('treasurer','finance.record'), ('treasurer','finance.pledge'),
  ('treasurer','finance.approve'), ('treasurer','finance.expense.record'),
  ('kigango_leader','registry.read'), ('kigango_leader','registry.write'), ('kigango_leader','finance.read'), ('kigango_leader','finance.pledge'),
  ('jumuiya_leader','registry.read'), ('jumuiya_leader','registry.write'), ('jumuiya_leader','finance.read'), ('jumuiya_leader','finance.pledge'),
  ('data_entry','registry.read'), ('data_entry','registry.write'), ('data_entry','finance.read'), ('data_entry','finance.record'), ('data_entry','finance.pledge'),
  ('auditor','registry.read'), ('auditor','finance.read'), ('auditor','audit.read')
) v(r, p)
on conflict do nothing;

-- source: migration/20261015_05_rls.sql
-- scoped roles must name a community; parish-wide roles must not
create or replace function public.check_user_role_scope()
returns trigger language plpgsql security definer set search_path = public as $$
declare s boolean;
begin
  select scoped into s from public.parish_roles where code = new.role_code;
  if s and new.org_unit_id is null then raise exception 'Nafasi % inahitaji kigango/jumuiya', new.role_code using errcode = 'P0001'; end if;
  if not s and new.org_unit_id is not null then raise exception 'Nafasi % ni ya parokia nzima', new.role_code using errcode = 'P0001'; end if;
  -- auth.uid() is null only for direct database sessions (SQL editor / service role),
  -- which is how the first Parish Administrator is created.
  if new.role_code = 'parish_admin' and auth.uid() is not null and not public.is_platform_admin()
     and not exists (select 1 from public.parish_user_roles where user_id = auth.uid() and role_code = 'parish_admin') then
    raise exception 'Ni Msimamizi pekee anayeweza kutoa nafasi hii' using errcode = '42501';
  end if;
  new.granted_by := auth.uid();
  return new;
end $$;

-- source: migration/20261015_05_rls.sql
drop trigger if exists parish_user_roles_scope on public.parish_user_roles;

-- source: migration/20261015_05_rls.sql
create trigger parish_user_roles_scope before insert or update on public.parish_user_roles
  for each row execute function public.check_user_role_scope();

-- source: migration/20261015_05_rls.sql
-- linking a login account to a register entry is an administrator decision
create or replace function public.guard_parishioner_link()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.profile_id is distinct from (case when tg_op = 'UPDATE' then old.profile_id end)
     and new.profile_id is not null and auth.uid() is not null and not public.has_perm('users.manage', null)
     and coalesce(current_setting('minga.approved_link', true), '') <> 'on' then   -- set by decide_parish_link (09)
    raise exception 'Kuunganisha akaunti na muumini kunahitaji ruhusa ya msimamizi' using errcode = '42501';
  end if;
  return new;
end $$;

-- source: migration/20261015_05_rls.sql
drop trigger if exists parishioners_link_guard on public.parishioners;

-- source: migration/20261015_05_rls.sql
create trigger parishioners_link_guard before insert or update on public.parishioners
  for each row execute function public.guard_parishioner_link();

-- source: migration/20261015_07_legacy_import.sql
-- ============================================================================
-- Minga Parish Management System — migration 07: legacy workbook import
--   Server-side loader used by the generated (private) import script
--   (tools/migration/build_import.py). The loader functions are NOT callable
--   through the API: run the generated script from the Supabase SQL editor or
--   psql as the database owner, after an administrator approved the preview.
--
--   Rules enforced here:
--     * subtotal/summary rows are never imported as payments (the generator
--       sends individual receipt rows only);
--     * every imported row keeps its source reference (sheet, row, receipt no);
--     * imported rows go to the "legacy" money account (1050) until the
--       accountant reconciles them with the bank/cash books;
--     * rows the generator could not resolve safely arrive as status 'pending'
--       with a 'legacy_review' approval request — they count in no total until
--       an accountant fixes and approves them;
--     * the same workbook (sha256) can be imported only once.
-- ============================================================================

create unique index if not exists import_batches_sha_once on public.import_batches (source_sha256) where status = 'imported';

-- source: migration/20261015_07_legacy_import.sql
create or replace function public.org_unit_by_key(p_parish uuid, p_key text)
returns uuid language sql stable set search_path = public as $$
  select id from public.org_units
  where parish_id = p_parish and unit_type = split_part(p_key, '|', 1) and name = split_part(p_key, '|', 2)
$$;

-- source: migration/20261015_07_legacy_import.sql
create or replace function public.import_legacy_transactions(p_batch uuid, p_rows jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare
  r jsonb; v_parish uuid; v_legacy_acc uuid; v_cat public.contribution_categories; v_txn uuid; n int := 0;
  v_fy uuid; v_attr record; v_pledge uuid; v_campaign uuid; v_org uuid; v_status text;
begin
  select parish_id into v_parish from public.import_batches where id = p_batch;
  if v_parish is null then raise exception 'Import batch % haipo', p_batch; end if;
  select id into v_legacy_acc from public.ledger_accounts where parish_id = v_parish and code = '1050';
  for r in select * from jsonb_array_elements(p_rows) loop
    select * into v_cat from public.contribution_categories where parish_id = v_parish and code = r->>'category';
    if v_cat.id is null then raise exception 'Aina % haijulikani (row %)', r->>'category', r->'legacy'->>'row'; end if;
    v_fy := public.fin_year_for(v_parish, (r->>'txn_date')::date);
    if v_fy is null then raise exception 'Hakuna mwaka wa fedha kwa % (row %)', r->>'txn_date', r->'legacy'->>'row'; end if;
    v_org := case when nullif(r->>'org','') is not null then public.org_unit_by_key(v_parish, r->>'org') end;
    if nullif(r->>'org','') is not null and v_org is null then raise exception 'Kitengo % hakipo (row %)', r->>'org', r->'legacy'->>'row'; end if;
    select * into v_attr from public.resolve_attribution((r->>'parishioner_id')::uuid, (r->>'family_id')::uuid, v_org);
    v_campaign := null; v_pledge := null;
    if nullif(r->>'campaign_year','') is not null then
      select id into v_campaign from public.campaigns
       where parish_id = v_parish and category_id = v_cat.id and campaign_year = (r->>'campaign_year')::int
       order by created_at limit 1;
      if v_campaign is null then raise exception 'Kampeni % % haipo (row %)', r->>'category', r->>'campaign_year', r->'legacy'->>'row'; end if;
      if v_attr.family_id is not null then
        select id into v_pledge from public.pledges
         where campaign_id = v_campaign and family_id = v_attr.family_id and status = 'active' limit 1;
      end if;
    end if;
    v_status := coalesce(r->>'status', 'posted');
    insert into public.finance_transactions (
      parish_id, idempotency_key, kind, amount, status, txn_date, financial_year_id, period_month,
      category_id, campaign_id, pledge_id, fund_id, money_account_id, parishioner_id, family_id, org_unit_id,
      jumuiya_id, kigango_id, payer_name, payment_method, description, posted_at, legacy_receipt_no, legacy_ref, import_batch_id)
    values (
      v_parish, (r->>'key')::uuid, 'income', round((r->>'amount')::numeric, 2), v_status, (r->>'txn_date')::date, v_fy,
      (r->>'period_month')::date, v_cat.id, v_campaign, v_pledge, v_cat.fund_id, v_legacy_acc,
      (r->>'parishioner_id')::uuid, v_attr.family_id, v_attr.org_unit_id, v_attr.jumuiya_id, v_attr.kigango_id,
      nullif(r->>'payer_name',''), coalesce(r->>'payment_method','other'), nullif(r->>'description',''),
      case when v_status = 'posted' then now() end,
      nullif(r->>'legacy_receipt_no',''), r->'legacy', p_batch)
    on conflict (idempotency_key) do nothing
    returning id into v_txn;
    if v_txn is not null then
      if v_pledge is not null then
        insert into public.payment_allocations (transaction_id, pledge_id, amount) values (v_txn, v_pledge, round((r->>'amount')::numeric, 2));
      end if;
      if v_status = 'posted' then
        perform public.write_journal(v_txn);
      else
        insert into public.approval_requests (parish_id, request_type, transaction_id, payload)
        values (v_parish, 'legacy_review', v_txn, jsonb_build_object('issues', r->'issues', 'legacy', r->'legacy'));
      end if;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

-- source: migration/20261015_07_legacy_import.sql
-- Correct a pending (not yet posted) imported row before approving it.
create or replace function public.update_pending_transaction(p_txn uuid, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare t public.finance_transactions; v_cat uuid; v_date date; v_attr record;
begin
  select * into t from public.finance_transactions where id = p_txn for update;
  if t.id is null or t.status <> 'pending' then raise exception 'Muamala haupo au umeshathibitishwa' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.approve', null) then raise exception 'Huna ruhusa' using errcode = '42501'; end if;
  v_date := coalesce((p->>'txn_date')::date, t.txn_date);
  v_cat := coalesce((p->>'category_id')::uuid, t.category_id);
  select * into v_attr from public.resolve_attribution(
    coalesce((p->>'parishioner_id')::uuid, t.parishioner_id), coalesce((p->>'family_id')::uuid, t.family_id),
    coalesce((p->>'org_unit_id')::uuid, t.org_unit_id));
  update public.finance_transactions set
    txn_date = v_date,
    financial_year_id = coalesce(public.fin_year_for(parish_id, v_date), financial_year_id),
    category_id = v_cat,
    fund_id = (select fund_id from public.contribution_categories where id = v_cat),
    period_month = case when p ? 'period_month' then (p->>'period_month')::date else period_month end,
    parishioner_id = coalesce((p->>'parishioner_id')::uuid, parishioner_id),
    family_id = v_attr.family_id, org_unit_id = v_attr.org_unit_id, jumuiya_id = v_attr.jumuiya_id, kigango_id = v_attr.kigango_id,
    amount = coalesce(round((p->>'amount')::numeric, 2), amount),
    payer_name = coalesce(nullif(btrim(p->>'payer_name'),''), payer_name),
    description = coalesce(nullif(btrim(p->>'description'),''), description)
  where id = p_txn;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data)
  values (auth.uid(), 'update_pending_transaction', 'finance_transactions', p_txn::text, to_jsonb(t), p);
  return jsonb_build_object('status','updated');
end $$;

-- source: migration/20261015_07_legacy_import.sql
-- Block-level formula parity: the sum of imported rows (posted + pending) inside
-- each legacy SUM(range) must equal the cached Excel subtotal. This proves that
-- no row was lost or duplicated by the import. Call after an import.
create or replace function public.reconcile_legacy_subtotals(p_batch uuid, p_subtotals jsonb)
returns table (status text, n bigint) language plpgsql security definer set search_path = public as $$
declare s jsonb;
begin
  delete from public.reconciliation_results where batch_id = p_batch and sheet = 'AKAUNTI BOOK-MIAMALA YOTE';
  for s in select * from jsonb_array_elements(p_subtotals) loop
    insert into public.reconciliation_results (batch_id, sheet, cell_ref, description, excel_formula, excel_value, system_value, status, explanation)
    select p_batch, 'AKAUNTI BOOK-MIAMALA YOTE', s->>'cell', s->>'key', s->>'formula', (s->>'excel')::numeric,
           coalesce(sum(t.amount), 0),
           case when abs(coalesce(sum(t.amount), 0) - (s->>'excel')::numeric) < 0.005 then 'match' else 'difference' end,
           s->>'explanation'
    from (select 1) one
    left join public.finance_transactions t
      on t.import_batch_id = p_batch and t.sign = 1
     and (t.legacy_ref->>'row')::int between (s->>'r1')::int and (s->>'r2')::int
     and (t.legacy_ref->>'ledger_year')::int = (s->>'year')::int;
  end loop;
  return query select r.status, count(*) from public.reconciliation_results r where r.batch_id = p_batch group by r.status;
end $$;

-- source: migration/20261015_08_scheduled_reports.sql
-- ============================================================================
-- Minga Parish Management System — migration 08: scheduled report snapshots
--   Periodic summaries (daily / weekly / monthly / annual / outstanding pledges)
--   are computed from posted ledger rows and stored as JSON snapshots, so the
--   parish keeps a record of what each report said on the day it was produced.
--   Snapshots never create or copy transactions.
--
--   Scheduling uses pg_cron when it is enabled on the Supabase project
--   (Database → Extensions → pg_cron). Delivery (SMS / e-mail) is NOT done
--   here; a snapshot only records `delivered_at` once a sender confirms it.
-- ============================================================================

create table if not exists public.report_snapshots (
  id            bigint generated always as identity primary key,
  parish_id     uuid not null references public.parishes(id),
  report_kind   text not null check (report_kind in ('daily','weekly','monthly','annual','outstanding_pledges','campaigns')),
  period_start  date not null,
  period_end    date not null,
  data          jsonb not null,
  generated_at  timestamptz not null default now(),
  delivered_at  timestamptz,
  delivery_note text,
  unique (parish_id, report_kind, period_start, period_end)
);

-- source: migration/20261015_08_scheduled_reports.sql
create or replace function public.generate_report_snapshot(p_kind text, p_day date default current_date - 1)
returns bigint language plpgsql security definer set search_path = public as $$
declare v_parish uuid := public.default_parish_id(); a date; b date; v jsonb; v_id bigint;
begin
  case p_kind
    when 'daily'   then a := p_day; b := p_day;
    when 'weekly'  then a := date_trunc('week', p_day)::date; b := a + 6;
    when 'monthly' then a := date_trunc('month', p_day)::date; b := (a + interval '1 month - 1 day')::date;
    when 'annual'  then a := date_trunc('year', p_day)::date; b := (a + interval '1 year - 1 day')::date;
    else a := p_day; b := p_day;
  end case;
  if p_kind in ('daily','weekly','monthly','annual') then
    v := jsonb_build_object(
      'by_category', (select coalesce(jsonb_agg(to_jsonb(x) order by x.total desc), '[]') from public.contribution_totals(a, b, 'parish') x),
      'by_kigango',  (select coalesce(jsonb_agg(to_jsonb(x)), '[]') from public.contribution_totals(a, b, 'kigango') x),
      'income',   (select coalesce(sum(net_amount), 0) from public.finance_transactions where status = 'posted' and kind = 'income' and txn_date between a and b),
      'expenses', (select coalesce(sum(net_amount), 0) from public.finance_transactions where status = 'posted' and kind = 'expense' and txn_date between a and b),
      'receipts', (select count(*) from public.receipts r join public.finance_transactions t on t.id = r.transaction_id where t.txn_date between a and b and r.status = 'valid'));
  elsif p_kind = 'outstanding_pledges' then
    v := (select jsonb_build_object('total_outstanding', coalesce(sum(outstanding), 0),
           'by_campaign', coalesce(jsonb_agg(x) filter (where x is not null), '[]'))
          from (select campaign_name, sum(pledged) pledged, sum(paid) paid, sum(outstanding) outstanding
                from public.v_pledge_balances where status = 'active' group by campaign_name) x);
  else
    v := (select coalesce(jsonb_agg(to_jsonb(c)), '[]') from public.v_campaign_progress c where c.status <> 'closed');
  end if;
  insert into public.report_snapshots (parish_id, report_kind, period_start, period_end, data)
  values (v_parish, p_kind, a, b, v)
  on conflict (parish_id, report_kind, period_start, period_end) do update set data = excluded.data, generated_at = now()
  returning id into v_id;
  return v_id;
end $$;

-- source: migration/20261015_08_scheduled_reports.sql
-- schedule with pg_cron when available (times are UTC; Africa/Dar_es_Salaam = UTC+3)
do $$ begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('minga-daily',   '15 21 * * *', $c$select public.generate_report_snapshot('daily', (now() at time zone 'Africa/Dar_es_Salaam')::date)$c$);
    perform cron.schedule('minga-weekly',  '30 21 * * 0', $c$select public.generate_report_snapshot('weekly', (now() at time zone 'Africa/Dar_es_Salaam')::date)$c$);
    perform cron.schedule('minga-monthly', '45 21 28-31 * *', $c$select public.generate_report_snapshot('monthly', (now() at time zone 'Africa/Dar_es_Salaam')::date)
                                                                 where extract(day from (now() at time zone 'Africa/Dar_es_Salaam') + interval '1 day') = 1$c$);
    perform cron.schedule('minga-outstanding', '0 22 * * 0', $c$select public.generate_report_snapshot('outstanding_pledges', (now() at time zone 'Africa/Dar_es_Salaam')::date)$c$);
  end if;
end $$;

-- source: migration/20261015_11_rls_performance.sql
-- ============================================================================
-- Minga Parish Management System — migration 11: faster row level security
--   The read policies of migration 05 called has_perm(permission, unit) for
--   EVERY row; for a scoped user (jumuiya/kigango leader, member) that walks the
--   org tree once per row, which on the real ledger (5,800 transactions) is slow
--   enough to hit Supabase's statement timeout on the dashboard.
--   Now the user's allowed units are computed ONCE per query (perm_units) and
--   each row only checks membership in that list. Same rules, same results.
-- ============================================================================

-- every org unit in which the current user holds p_perm through a scoped role
-- (the unit of the role and everything below it). Parish-wide roles are covered
-- by has_perm(p_perm) and are not listed here.
create or replace function public.perm_units(p_perm text)
returns uuid[] language sql stable security definer set search_path = public as $$
  with recursive scope as (
    select ur.org_unit_id as id
      from public.parish_user_roles ur
      join public.role_permissions rp on rp.role_code = ur.role_code
     where ur.user_id = auth.uid() and rp.permission = p_perm and ur.org_unit_id is not null
    union
    select o.id from public.org_units o join scope s on o.parent_id = s.id
  )
  select coalesce(array_agg(id), '{}'::uuid[]) from scope
$$;

-- source: migration/20261015_12_settings_admin.sql
-- ============================================================================
-- Minga Parish Management System — migration 12: managing contribution types
-- and funds from the Settings screen
--   * funds can be switched off (is_active) like contribution types
--   * a contribution type or fund can be DELETED only while nothing uses it;
--     once money has been recorded against it, it can only be switched off,
--     so the history and the reports stay correct.
-- ============================================================================

alter table public.funds add column if not exists is_active boolean not null default true;

-- source: migration/20261015_12_settings_admin.sql
create or replace function public.delete_contribution_category(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c public.contribution_categories; n_tx int; n_camp int; n_env int;
begin
  select * into c from public.contribution_categories where id = p_id;
  if c.id is null then raise exception 'Aina ya mchango haipo' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.configure', null) then
    raise exception 'Huna ruhusa ya kubadilisha mipangilio ya fedha (permission denied)' using errcode = '42501';
  end if;
  select count(*) into n_tx from public.finance_transactions where category_id = p_id;
  select count(*) into n_camp from public.campaigns where category_id = p_id;
  select count(*) into n_env from public.envelope_batches where category_id = p_id;
  if n_tx > 0 then
    raise exception 'Aina "%" ina miamala % — haiwezi kufutwa. Izime (Haitumiki) ili isionekane tena kwenye malipo mapya.', c.name_sw, n_tx using errcode = 'P0001';
  end if;
  if n_camp + n_env > 0 then
    raise exception 'Aina "%" ina kampeni/bahasha zake — zifute kwanza, au izime aina hii.', c.name_sw using errcode = 'P0001';
  end if;
  delete from public.contribution_categories where id = p_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data)
  values (auth.uid(), 'delete_contribution_category', 'contribution_categories', p_id::text, to_jsonb(c));
  return jsonb_build_object('status', 'deleted');
end $$;

-- source: migration/20261015_12_settings_admin.sql
create or replace function public.delete_fund(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare f public.funds; n_cat int; n_tx int; n_acc int;
begin
  select * into f from public.funds where id = p_id;
  if f.id is null then raise exception 'Mfuko haupo' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.configure', null) then
    raise exception 'Huna ruhusa ya kubadilisha mipangilio ya fedha (permission denied)' using errcode = '42501';
  end if;
  select count(*) into n_cat from public.contribution_categories where fund_id = p_id;
  select count(*) into n_tx from public.finance_transactions where fund_id = p_id;
  select count(*) into n_acc from public.ledger_accounts where fund_id = p_id;
  if n_tx > 0 then
    raise exception 'Mfuko "%" una miamala % — hauwezi kufutwa. Uzime (Haitumiki) badala yake.', f.name, n_tx using errcode = 'P0001';
  end if;
  if n_cat > 0 then
    raise exception 'Mfuko "%" unatumiwa na aina % za michango — zihamishie mfuko mwingine kwanza.', f.name, n_cat using errcode = 'P0001';
  end if;
  if n_acc > 0 then
    raise exception 'Mfuko "%" umeunganishwa na akaunti % za uhasibu — hauwezi kufutwa. Uzime badala yake.', f.name, n_acc using errcode = 'P0001';
  end if;
  delete from public.funds where id = p_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data)
  values (auth.uid(), 'delete_fund', 'funds', p_id::text, to_jsonb(f));
  return jsonb_build_object('status', 'deleted');
end $$;

-- source: migration/20261015_13_contribution_rules.sql
-- ============================================================================
-- Minga Parish Management System — migration 13: contribution rules + summaries
--   Every campaign (a contribution type for one year, e.g. "Mavuno 2026") gets
--   its own rules, which may change from year to year:
--     giver_level  who gives:   parishioner | family | jumuiya | kigango (null = anyone)
--     amount_mode  how much:    assigned (kupangiwa) | pledge (ahadi) | free (hiari)
--     frequency    how often:   yearly | monthly
--     default_amount / relation_rates (e.g. {"BABA":5000,"MTOTO":2000})
--   assign_campaign() gives every giver of the campaign its assigned amount in
--   one go. pledges.source tells an assigned amount from a promise.
--   unit_summary() / family_summary() feed the Kigango → Jumuiya → Familia pages.
-- ============================================================================

alter table public.campaigns add column if not exists giver_level text
  check (giver_level is null or giver_level in ('parishioner','family','jumuiya','kigango'));

-- source: migration/20261015_13_contribution_rules.sql
alter table public.campaigns add column if not exists amount_mode text not null default 'pledge'
  check (amount_mode in ('assigned','pledge','free'));

-- source: migration/20261015_13_contribution_rules.sql
alter table public.campaigns add column if not exists frequency text not null default 'yearly'
  check (frequency in ('yearly','monthly'));

-- source: migration/20261015_13_contribution_rules.sql
alter table public.campaigns add column if not exists default_amount numeric(14,2)
  check (default_amount is null or default_amount >= 0);

-- source: migration/20261015_13_contribution_rules.sql
alter table public.campaigns add column if not exists relation_rates jsonb not null default '{}'::jsonb;

-- source: migration/20261015_13_contribution_rules.sql
alter table public.pledges add column if not exists source text not null default 'pledge'
  check (source in ('pledge','assigned'));

-- source: migration/20261015_13_contribution_rules.sql
-- amounts imported from the workbook (PANGIWA columns) were assigned, not promised
create or replace function public.pledges_legacy_source() returns trigger language plpgsql set search_path = public as $$
begin
  if new.legacy_ref is not null and new.source = 'pledge' then new.source := 'assigned'; end if;
  return new;
end $$;

-- source: migration/20261015_13_contribution_rules.sql
drop trigger if exists pledges_legacy_source on public.pledges;

-- source: migration/20261015_13_contribution_rules.sql
create trigger pledges_legacy_source before insert on public.pledges for each row execute function public.pledges_legacy_source();

-- source: migration/20261015_13_contribution_rules.sql
-- what the Excel workbook did (only for campaigns nobody has configured yet)
do $$
begin
  -- the register's PANGIWA columns were amounts set by the parish, not promises
  update public.pledges set source = 'assigned' where legacy_ref is not null and source = 'pledge';

  update public.campaigns cp set giver_level = 'family', amount_mode = 'assigned'
    from public.contribution_categories c
   where c.id = cp.category_id and c.code in ('MAVUNO','UJENZI') and cp.giver_level is null;

  update public.campaigns cp set giver_level = 'parishioner', amount_mode = 'assigned',
         relation_rates = '{"BABA":5000,"MAMA":5000,"SHANGAZI":5000,"MJOMBA":5000,"KAKA":5000,"DADA":5000,"BIBI":5000,"BABU":5000,"MTOTO":2000,"MPWA":2000,"MKAMWANA":2000,"MJUKUU":2000}'::jsonb
    from public.contribution_categories c
   where c.id = cp.category_id and c.code in ('MTOTO_YESU','KRISTO_MFUFUKA') and cp.giver_level is null;

  update public.campaigns cp set amount_mode = 'free'
    from public.contribution_categories c
   where c.id = cp.category_id and c.kind not in ('mavuno','ujenzi')
     and c.code not in ('MTOTO_YESU','KRISTO_MFUFUKA') and cp.giver_level is null and cp.amount_mode = 'pledge'
     and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id);
end $$;

-- source: migration/20261015_13_contribution_rules.sql
-- pledges: what kind of obligation (columns appended at the end of the view)
create or replace view public.v_pledge_balances as
select pl.id as pledge_id, pl.parish_id, pl.campaign_id, cp.name as campaign_name, cp.campaign_year,
       cp.category_id, c.code as category_code, c.name_sw as category_name,
       pl.parishioner_id, pr.full_name as parishioner_name, pl.family_id, fam.family_name,
       pl.org_unit_id, ou.name as org_unit_name,
       coalesce(pl.jumuiya_id, ou.id) as jumuiya_id, pl.kigango_id,
       pl.amount as pledged, pl.status, pl.pledged_on, pl.due_on, pl.carried_from_id,
       coalesce(x.received, 0) as received,
       least(coalesce(x.received, 0), pl.amount) as paid,
       case when pl.status = 'active' then greatest(pl.amount - coalesce(x.received, 0), 0) else 0 end as outstanding,
       greatest(coalesce(x.received, 0) - pl.amount, 0) as excess,
       round(least(coalesce(x.received, 0) / pl.amount, 1) * 100, 2) as completion_pct,
       x.payment_count, x.last_payment_on,
       (pl.status = 'active' and pl.due_on is not null and pl.due_on < current_date
        and coalesce(x.received, 0) < pl.amount) as is_overdue,
       pl.source, cp.giver_level, cp.amount_mode, cp.frequency
from public.pledges pl
join public.campaigns cp on cp.id = pl.campaign_id
join public.contribution_categories c on c.id = cp.category_id
left join public.parishioners pr on pr.id = pl.parishioner_id
left join public.families fam on fam.id = pl.family_id
left join public.org_units ou on ou.id = pl.org_unit_id
left join lateral (
  select sum(a.amount * t.sign) as received,
         count(*) filter (where t.sign = 1) - count(*) filter (where t.sign = -1) as payment_count,
         max(t.txn_date) filter (where t.sign = 1) as last_payment_on
  from public.payment_allocations a
  join public.finance_transactions t on t.id = a.transaction_id and t.status = 'posted'
  where a.pledge_id = pl.id
) x on true
where pl.status <> 'cancelled';

-- source: migration/20261015_13_contribution_rules.sql
-- create_pledge: may record an assigned amount (source = 'assigned')
create or replace function public.create_pledge(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_parish uuid := coalesce((p->>'parish_id')::uuid, public.default_parish_id());
  v_attr record; v_pl public.pledges; c public.campaigns;
begin
  select * into c from public.campaigns where id = (p->>'campaign_id')::uuid and parish_id = v_parish;
  if c.id is null then raise exception 'Kampeni haipo' using errcode = 'P0001'; end if;
  if c.status = 'closed' then raise exception 'Kampeni imefungwa' using errcode = 'P0001'; end if;
  select * into v_attr from public.resolve_attribution((p->>'parishioner_id')::uuid, (p->>'family_id')::uuid, (p->>'org_unit_id')::uuid);
  if not public.has_perm('finance.pledge', coalesce(v_attr.org_unit_id, v_attr.jumuiya_id)) then
    raise exception 'Huna ruhusa ya kuweka ahadi' using errcode = '42501';
  end if;
  insert into public.pledges (parish_id, campaign_id, parishioner_id, family_id, org_unit_id, amount, pledged_on, due_on,
                              jumuiya_id, kigango_id, created_by, source)
  values (v_parish, c.id, (p->>'parishioner_id')::uuid,
          case when nullif(p->>'parishioner_id','') is null then (p->>'family_id')::uuid end,
          case when nullif(p->>'parishioner_id','') is null and nullif(p->>'family_id','') is null then (p->>'org_unit_id')::uuid end,
          round((p->>'amount')::numeric, 2), coalesce((p->>'pledged_on')::date, current_date), (p->>'due_on')::date,
          v_attr.jumuiya_id, v_attr.kigango_id, auth.uid(),
          case when p->>'source' = 'assigned' then 'assigned' else 'pledge' end)
  returning * into v_pl;
  return jsonb_build_object('status','created','pledge_id',v_pl.id);
exception when unique_violation then
  raise exception 'Mlipaji huyu tayari ana ahadi hai kwenye kampeni hii (active pledge exists)' using errcode = 'P0001';
end $$;

-- source: migration/20261015_13_contribution_rules.sql
-- post_payment: monthly campaigns record the month the payment is for
create or replace function public.post_payment(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := (p->>'idempotency_key')::uuid;
  v_amount numeric(14,2) := round((p->>'amount')::numeric, 2);
  v_date date := coalesce((p->>'txn_date')::date, current_date);
  v_parish uuid := coalesce((p->>'parish_id')::uuid, public.default_parish_id());
  v_cat public.contribution_categories;
  v_campaign public.campaigns;
  v_pledge public.pledges;
  v_attr record;
  v_fy uuid;
  v_txn public.finance_transactions;
  v_dup public.finance_transactions;
  v_receipt public.receipts;
  v_method text := coalesce(nullif(p->>'payment_method',''), 'cash');
  v_period date;
  v_alloc jsonb; v_alloc_total numeric := 0;
  v_payer text;
begin
  if v_key is null then raise exception 'idempotency_key inahitajika' using errcode = 'P0001'; end if;

  -- 1. same submission already processed → return the original result (retry / double click)
  select * into v_txn from public.finance_transactions where idempotency_key = v_key;
  if v_txn.id is not null then
    select * into v_receipt from public.receipts where transaction_id = v_txn.id;
    return jsonb_build_object('status','already_posted','transaction_id',v_txn.id,'txn_no',v_txn.txn_no,
                              'receipt_no',v_receipt.receipt_no);
  end if;

  -- 2. validation
  if v_amount is null or v_amount <= 0 then raise exception 'Kiasi lazima kiwe zaidi ya sifuri (amount must be positive)' using errcode = 'P0001'; end if;
  if v_amount > 1000000000 then raise exception 'Kiasi ni kikubwa mno (amount too large)' using errcode = 'P0001'; end if;
  select * into v_cat from public.contribution_categories
   where id = (p->>'category_id')::uuid and parish_id = v_parish and is_active;
  if v_cat.id is null then raise exception 'Aina ya mchango haijulikani (unknown category)' using errcode = 'P0001'; end if;
  if v_cat.kind = 'expense' then raise exception 'Tumia record_expense kwa matumizi' using errcode = 'P0001'; end if;
  if v_method not in ('cash','cheque','bank_transfer','mobile_money','envelope','other') then
    raise exception 'Njia ya malipo si sahihi (invalid payment method)' using errcode = 'P0001';
  end if;
  if v_method in ('bank_transfer','mobile_money') and coalesce(btrim(p->>'reference_no'),'') = '' then
    raise exception 'Namba ya kumbukumbu inahitajika kwa malipo ya benki/simu (reference required)' using errcode = 'P0001';
  end if;
  if nullif(p->>'parishioner_id','') is null and nullif(p->>'family_id','') is null
     and nullif(p->>'org_unit_id','') is null and coalesce(btrim(p->>'payer_name'),'') = '' then
    raise exception 'Mlipaji anahitajika (payer required)' using errcode = 'P0001';
  end if;

  select * into v_attr from public.resolve_attribution((p->>'parishioner_id')::uuid, (p->>'family_id')::uuid, (p->>'org_unit_id')::uuid);

  if not public.has_perm('finance.record', coalesce(v_attr.org_unit_id, v_attr.jumuiya_id)) then
    raise exception 'Huna ruhusa ya kurekodi malipo (permission denied)' using errcode = '42501';
  end if;

  v_fy := public.assert_period_open(v_parish, v_date);

  if nullif(p->>'campaign_id','') is not null then
    select * into v_campaign from public.campaigns where id = (p->>'campaign_id')::uuid and parish_id = v_parish;
    if v_campaign.id is null or v_campaign.category_id <> v_cat.id then
      raise exception 'Kampeni hailingani na aina ya mchango (campaign/category mismatch)' using errcode = 'P0001';
    end if;
    if v_campaign.status = 'closed' then raise exception 'Kampeni % imefungwa', v_campaign.name using errcode = 'P0001'; end if;
  end if;

  if v_cat.uses_period_month or coalesce(v_campaign.frequency, 'yearly') = 'monthly' then
    v_period := date_trunc('month', coalesce((p->>'period_month')::date, v_date))::date;
  end if;

  -- 3. obligation (pledge) the payment is taken against
  if nullif(p->>'pledge_id','') is not null then
    select * into v_pledge from public.pledges where id = (p->>'pledge_id')::uuid and parish_id = v_parish;
    if v_pledge.id is null or v_pledge.status <> 'active' then
      raise exception 'Ahadi haipo au haiko hai (pledge not active)' using errcode = 'P0001';
    end if;
    if v_campaign.id is null then select * into v_campaign from public.campaigns where id = v_pledge.campaign_id; end if;
    if v_pledge.campaign_id <> v_campaign.id then raise exception 'Ahadi si ya kampeni hii' using errcode = 'P0001'; end if;
  elsif v_campaign.id is not null then
    -- most specific obligation first: the person's own pledge, then their family's,
    -- then (for a payment made by a community itself) the community's
    select * into v_pledge from public.pledges
     where campaign_id = v_campaign.id and status = 'active'
       and ((nullif(p->>'parishioner_id','') is not null and parishioner_id = (p->>'parishioner_id')::uuid)
         or (v_attr.family_id is not null and family_id = v_attr.family_id)
         or (nullif(p->>'parishioner_id','') is null and v_attr.family_id is null and nullif(p->>'org_unit_id','') is not null
             and org_unit_id = (p->>'org_unit_id')::uuid))
     order by (parishioner_id is not null) desc, (family_id is not null) desc
     limit 1;
  end if;

  v_payer := coalesce(nullif(btrim(p->>'payer_name'),''),
                      (select full_name from public.parishioners where id = (p->>'parishioner_id')::uuid),
                      (select family_name from public.families where id = v_attr.family_id),
                      (select name from public.org_units where id = v_attr.org_unit_id));

  -- 4. possible duplicate (same payer, amount, category and day) — ask the user to confirm
  if not coalesce((p->>'confirm_duplicate')::boolean, false) then
    select * into v_dup from public.finance_transactions t
     where t.parish_id = v_parish and t.sign = 1 and t.reversed_by_id is null and t.status <> 'rejected'
       and t.category_id = v_cat.id and t.amount = v_amount and t.txn_date = v_date
       and t.campaign_id is not distinct from v_campaign.id
       and t.parishioner_id is not distinct from (p->>'parishioner_id')::uuid
       and t.family_id is not distinct from v_attr.family_id
       and t.org_unit_id is not distinct from v_attr.org_unit_id
       and t.period_month is not distinct from v_period
       and lower(coalesce(t.payer_name,'')) = lower(coalesce(v_payer,''))
     limit 1;
    if v_dup.id is not null then
      return jsonb_build_object('status','possible_duplicate','existing_transaction_id',v_dup.id,'existing_txn_no',v_dup.txn_no,
        'message','Malipo kama haya yamesharekodiwa leo. Thibitisha kama ni malipo mapya.');
    end if;
  end if;

  -- 5. ledger row
  insert into public.finance_transactions (
    parish_id, idempotency_key, kind, amount, status, txn_date, financial_year_id, period_month,
    category_id, campaign_id, pledge_id, fund_id, money_account_id,
    parishioner_id, family_id, org_unit_id, jumuiya_id, kigango_id, payer_name,
    payment_method, reference_no, description, event_id, envelope_id, recorded_by, approved_by, posted_at)
  values (
    v_parish, v_key, 'income', v_amount, 'posted', v_date, v_fy, v_period,
    v_cat.id, v_campaign.id, v_pledge.id, v_cat.fund_id, public.money_account_for(v_parish, v_method, (p->>'money_account_id')::uuid),
    (p->>'parishioner_id')::uuid, v_attr.family_id, v_attr.org_unit_id, v_attr.jumuiya_id, v_attr.kigango_id,
    v_payer, v_method, nullif(btrim(p->>'reference_no'),''), nullif(btrim(p->>'description'),''),
    (p->>'event_id')::uuid, (p->>'envelope_id')::uuid, auth.uid(), auth.uid(), now())
  returning * into v_txn;

  -- 6. allocation to obligations
  if jsonb_typeof(p->'allocations') = 'array' and jsonb_array_length(p->'allocations') > 0 then
    for v_alloc in select * from jsonb_array_elements(p->'allocations') loop
      perform 1 from public.pledges pl where pl.id = (v_alloc->>'pledge_id')::uuid and pl.status = 'active' and pl.parish_id = v_parish;
      if not found then raise exception 'Ahadi % haipo/haiko hai', v_alloc->>'pledge_id' using errcode = 'P0001'; end if;
      insert into public.payment_allocations (transaction_id, pledge_id, amount)
      values (v_txn.id, (v_alloc->>'pledge_id')::uuid, round((v_alloc->>'amount')::numeric, 2));
      v_alloc_total := v_alloc_total + round((v_alloc->>'amount')::numeric, 2);
    end loop;
    if v_alloc_total > v_amount then raise exception 'Mgawanyo unazidi kiasi kilicholipwa (allocations exceed amount)' using errcode = 'P0001'; end if;
  elsif v_pledge.id is not null then
    insert into public.payment_allocations (transaction_id, pledge_id, amount) values (v_txn.id, v_pledge.id, v_amount);
  end if;

  -- 7. accounting, receipt, envelope, audit
  perform public.write_journal(v_txn.id);
  v_receipt := public.issue_receipt(v_txn.id, nullif(p->>'receiving_officer',''));
  if v_txn.envelope_id is not null then
    update public.envelopes set status = 'returned', returned_on = v_date, transaction_id = v_txn.id where id = v_txn.envelope_id;
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'post_payment', 'finance_transactions', v_txn.id::text, to_jsonb(v_txn));

  return jsonb_build_object('status','posted','transaction_id',v_txn.id,'txn_no',v_txn.txn_no,
    'receipt_no',v_receipt.receipt_no,'receipt_id',v_receipt.id,'pledge_id',v_pledge.id,
    'pledge', (select to_jsonb(b) from public.v_pledge_balances b where b.pledge_id = v_pledge.id));
end $$;

-- source: migration/20261015_13_contribution_rules.sql
-- ---------------------------------------------------------------------------
-- Give every giver of a campaign its assigned amount ("Pangia wote").
-- Givers that already have an amount are left as they are. p_scope limits it
-- to one kigango/jumuiya (null = whole parish). Monthly campaigns: the yearly
-- obligation is 12 × the monthly amount.
-- ---------------------------------------------------------------------------
create or replace function public.assign_campaign(p_campaign uuid, p_amount numeric default null, p_scope uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  cp public.campaigns; n int := 0; skipped int := 0; v_amt numeric; r record;
  v_mult int; v_units uuid[];
begin
  select * into cp from public.campaigns where id = p_campaign;
  if cp.id is null then raise exception 'Kampeni haipo' using errcode = 'P0001'; end if;
  if cp.status = 'closed' then raise exception 'Kampeni imefungwa' using errcode = 'P0001'; end if;
  if cp.giver_level is null then raise exception 'Weka kwanza "nani anatoa" kwenye kanuni za kampeni hii' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.pledge', p_scope) then
    raise exception 'Huna ruhusa ya kupangia michango (permission denied)' using errcode = '42501';
  end if;
  if p_amount is not null and p_amount <= 0 then raise exception 'Kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
  v_mult := case when cp.frequency = 'monthly' then 12 else 1 end;
  v_units := case when p_scope is null then null else public.units_within(p_scope) end;

  if cp.giver_level = 'parishioner' then
    for r in select p.id, p.relationship, p.jumuiya_id from public.parishioners p
              where p.parish_id = cp.parish_id and p.membership_status = 'active'
                and (v_units is null or p.jumuiya_id = any (v_units))
                and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id and pl.parishioner_id = p.id and pl.status = 'active')
    loop
      v_amt := coalesce(p_amount, (cp.relation_rates ->> upper(btrim(coalesce(r.relationship, ''))))::numeric, cp.default_amount);
      if v_amt is null or v_amt <= 0 then skipped := skipped + 1; continue; end if;
      insert into public.pledges (parish_id, campaign_id, parishioner_id, amount, jumuiya_id, kigango_id, source, created_by)
      values (cp.parish_id, cp.id, r.id, v_amt * v_mult, r.jumuiya_id, public.org_ancestor_of_type(r.jumuiya_id, 'kigango'), 'assigned', auth.uid());
      n := n + 1;
    end loop;
  elsif cp.giver_level = 'family' then
    v_amt := coalesce(p_amount, cp.default_amount);
    if v_amt is null then raise exception 'Weka kiasi cha kupangia kila familia' using errcode = 'P0001'; end if;
    for r in select f.id, f.jumuiya_id from public.families f
              where f.parish_id = cp.parish_id and f.status = 'active'
                and (v_units is null or f.jumuiya_id = any (v_units))
                and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id and pl.family_id = f.id and pl.status = 'active')
    loop
      insert into public.pledges (parish_id, campaign_id, family_id, amount, jumuiya_id, kigango_id, source, created_by)
      values (cp.parish_id, cp.id, r.id, v_amt * v_mult, r.jumuiya_id, public.org_ancestor_of_type(r.jumuiya_id, 'kigango'), 'assigned', auth.uid());
      n := n + 1;
    end loop;
  else
    v_amt := coalesce(p_amount, cp.default_amount);
    if v_amt is null then raise exception 'Weka kiasi cha kupangia kila %', cp.giver_level using errcode = 'P0001'; end if;
    for r in select o.id from public.org_units o
              where o.parish_id = cp.parish_id and o.unit_type = cp.giver_level and o.is_active
                and (v_units is null or o.id = any (v_units))
                and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id and pl.org_unit_id = o.id and pl.status = 'active')
    loop
      insert into public.pledges (parish_id, campaign_id, org_unit_id, amount, jumuiya_id, kigango_id, source, created_by)
      values (cp.parish_id, cp.id, r.id, v_amt * v_mult,
              case when cp.giver_level = 'jumuiya' then r.id end,
              public.org_ancestor_of_type(r.id, 'kigango'), 'assigned', auth.uid());
      n := n + 1;
    end loop;
  end if;

  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), 'assign_campaign', 'campaigns', cp.id::text,
          format('%s waliopangiwa (%s); kiasi %s; eneo %s', n, cp.giver_level, coalesce(p_amount::text, 'kanuni'), coalesce(p_scope::text, 'parokia')));
  return jsonb_build_object('status', 'assigned', 'created', n, 'skipped_no_rate', skipped);
end $$;

-- source: migration/20261015_13_contribution_rules.sql
-- ---------------------------------------------------------------------------
-- Summary per child unit for one year: the kigango list (p_parent null) or the
-- jumuiya of one kigango. Runs with the caller's rights (RLS applies).
-- ---------------------------------------------------------------------------
create or replace function public.unit_summary(p_year int, p_parent uuid default null)
returns table (unit_id uuid, unit_name text, unit_type text, ordinal int, families bigint, parishioners bigint,
               zaka numeric, mavuno numeric, ujenzi numeric, sadaka numeric, special numeric, other numeric, income numeric,
               pledged numeric, paid numeric, outstanding numeric)
language sql stable set search_path = public as $$
  with recursive kids as (
    select o.id as child, o.id as unit from public.org_units o
     where o.is_active and (case when p_parent is null
                                 then o.unit_type = 'kigango' and o.parent_id = (select id from public.org_units where unit_type = 'parish' limit 1)
                                 else o.parent_id = p_parent and o.unit_type in ('kigango','jumuiya') end)
    union all
    select k.child, o.id from public.org_units o join kids k on o.parent_id = k.unit
  ),
  tx as (
    select k.child, c.kind as ck, sum(t.net_amount) as amt
      from public.finance_transactions t
      join public.contribution_categories c on c.id = t.category_id
      join kids k on k.unit = coalesce(t.org_unit_id, t.jumuiya_id)
     where t.status = 'posted' and t.kind = 'income'
       and t.txn_date >= make_date(p_year, 1, 1) and t.txn_date < make_date(p_year + 1, 1, 1)
     group by 1, 2
  ),
  pl as (
    select k.child, sum(b.pledged) as pledged, sum(b.paid) as paid, sum(b.outstanding) as outstanding
      from public.v_pledge_balances b join kids k on k.unit = coalesce(b.org_unit_id, b.jumuiya_id)
     where b.campaign_year = p_year and b.status = 'active'
     group by 1
  ),
  fam as (select k.child, count(*) as n from public.families f join kids k on k.unit = f.jumuiya_id where f.status = 'active' group by 1),
  ppl as (select k.child, count(*) as n from public.parishioners p join kids k on k.unit = p.jumuiya_id where p.membership_status = 'active' group by 1)
  select o.id, o.name, o.unit_type, o.ordinal,
         coalesce((select n from fam where fam.child = o.id), 0),
         coalesce((select n from ppl where ppl.child = o.id), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'zaka'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'mavuno'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'ujenzi'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'sadaka'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck in ('special','shukrani')), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck not in ('zaka','mavuno','ujenzi','sadaka','special','shukrani')), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id), 0),
         coalesce((select pledged from pl where pl.child = o.id), 0),
         coalesce((select paid from pl where pl.child = o.id), 0),
         coalesce((select outstanding from pl where pl.child = o.id), 0)
    from public.org_units o
   where o.id in (select child from kids)
   order by o.ordinal nulls last, o.name
$$;

-- source: migration/20261015_13_contribution_rules.sql
-- per family of one jumuiya for one year (register + giving)
create or replace function public.family_summary(p_year int, p_jumuiya uuid)
returns table (family_id uuid, family_name text, family_code text, members bigint, head_name text,
               zaka numeric, income numeric, pledged numeric, paid numeric, outstanding numeric, last_payment date)
language sql stable set search_path = public as $$
  with fams as (select f.* from public.families f where f.jumuiya_id = p_jumuiya and f.status = 'active'),
  tx as (
    select t.family_id, c.kind as ck, sum(t.net_amount) as amt, max(t.txn_date) as last_on
      from public.finance_transactions t join public.contribution_categories c on c.id = t.category_id
     where t.family_id in (select id from fams) and t.status = 'posted' and t.kind = 'income'
       and t.txn_date >= make_date(p_year, 1, 1) and t.txn_date < make_date(p_year + 1, 1, 1)
     group by 1, 2
  ),
  pl as (
    select coalesce(b.family_id, p.family_id) as family_id, sum(b.pledged) as pledged, sum(b.paid) as paid, sum(b.outstanding) as outstanding
      from public.v_pledge_balances b left join public.parishioners p on p.id = b.parishioner_id
     where b.campaign_year = p_year and b.status = 'active'
       and coalesce(b.family_id, p.family_id) in (select id from fams)
     group by 1
  )
  select f.id, f.family_name, f.family_code,
         (select count(*) from public.parishioners p where p.family_id = f.id and p.membership_status = 'active'),
         (select full_name from public.parishioners p where p.id = f.head_parishioner_id),
         coalesce((select sum(amt) from tx where tx.family_id = f.id and ck = 'zaka'), 0),
         coalesce((select sum(amt) from tx where tx.family_id = f.id), 0),
         coalesce((select pledged from pl where pl.family_id = f.id), 0),
         coalesce((select paid from pl where pl.family_id = f.id), 0),
         coalesce((select outstanding from pl where pl.family_id = f.id), 0),
         (select max(last_on) from tx where tx.family_id = f.id)
    from fams f
   order by nullif(regexp_replace(coalesce(f.family_code, ''), '\D', '', 'g'), '')::int nulls last, f.family_name
$$;

-- source: migration/20261015_13_contribution_rules.sql
-- month grid for any contribution (campaign), like the Zaka grid
create or replace function public.campaign_month_grid(p_campaign uuid, p_level text default 'parishioner', p_scope uuid default null)
returns table (group_id uuid, group_name text, jumuiya_name text,
               m01 numeric, m02 numeric, m03 numeric, m04 numeric, m05 numeric, m06 numeric,
               m07 numeric, m08 numeric, m09 numeric, m10 numeric, m11 numeric, m12 numeric, total numeric)
language sql stable set search_path = public as $$
  with z as (
    select case p_level when 'parishioner' then t.parishioner_id when 'family' then t.family_id
                        when 'jumuiya' then t.jumuiya_id else t.kigango_id end as gid,
           extract(month from coalesce(t.period_month, t.txn_date))::int as m, sum(t.net_amount) as amt
      from public.finance_transactions t
     where t.campaign_id = p_campaign and t.status = 'posted' and t.kind = 'income'
       and (case when p_scope is null then true else coalesce(t.org_unit_id, t.jumuiya_id) = any ((select public.units_within(p_scope))::uuid[]) end)
     group by 1, 2
  )
  select z.gid,
         case p_level when 'parishioner' then (select full_name from public.parishioners where id = z.gid)
                      when 'family' then (select family_name from public.families where id = z.gid)
                      else (select name from public.org_units where id = z.gid) end,
         case p_level when 'parishioner' then (select o.name from public.parishioners p join public.org_units o on o.id = p.jumuiya_id where p.id = z.gid)
                      when 'family' then (select o.name from public.families f join public.org_units o on o.id = f.jumuiya_id where f.id = z.gid)
                      else null end,
         sum(amt) filter (where m = 1), sum(amt) filter (where m = 2), sum(amt) filter (where m = 3),
         sum(amt) filter (where m = 4), sum(amt) filter (where m = 5), sum(amt) filter (where m = 6),
         sum(amt) filter (where m = 7), sum(amt) filter (where m = 8), sum(amt) filter (where m = 9),
         sum(amt) filter (where m = 10), sum(amt) filter (where m = 11), sum(amt) filter (where m = 12),
         sum(amt)
    from z group by z.gid order by 3 nulls last, 2
$$;

-- source: migration/20261015_13_contribution_rules.sql
-- ---------------------------------------------------------------------------
-- Zaka grid with the jumuiya and kigango of every row, so the parish page can
-- be grouped Kigango → Jumuiya → (Familia) like the rest of the system.
-- ---------------------------------------------------------------------------
create or replace function public.zaka_grid_tree(p_year int, p_level text default 'jumuiya', p_scope uuid default null)
returns table (group_id uuid, group_name text, jumuiya_id uuid, kigango_id uuid, family_id uuid,
               m01 numeric, m02 numeric, m03 numeric, m04 numeric, m05 numeric, m06 numeric,
               m07 numeric, m08 numeric, m09 numeric, m10 numeric, m11 numeric, m12 numeric,
               total numeric, months_paid int, months_unpaid int)
language sql stable set search_path = public as $$
  select g.group_id, g.group_name, u.jid, coalesce(case when p_level = 'kigango' then g.group_id end, public.org_ancestor_of_type(u.jid, 'kigango')),
         u.fid, g.m01, g.m02, g.m03, g.m04, g.m05, g.m06, g.m07, g.m08, g.m09, g.m10, g.m11, g.m12, g.total, g.months_paid, g.months_unpaid
    from public.zaka_grid(p_year, p_level, p_scope) g
    left join lateral (
      select case p_level when 'parishioner' then (select p.jumuiya_id from public.parishioners p where p.id = g.group_id)
                          when 'family' then (select f.jumuiya_id from public.families f where f.id = g.group_id)
                          when 'jumuiya' then g.group_id end as jid,
             case p_level when 'parishioner' then (select p.family_id from public.parishioners p where p.id = g.group_id)
                          when 'family' then g.group_id end as fid
    ) u on true
$$;

-- source: migration/20261015_14_unit_assignments.sql
-- ============================================================================
-- Minga Parish Management System — migration 14: what a jumuiya / kigango is
-- assigned (kupangiwa) and how far it has paid, the way the workbook works:
--   * Zaka                       → per muumini, every month
--   * Mavuno / Ujenzi            → per familia (PANGIWA → TOA → BADO)
--   * michango maalumu (Posho ya Makatekista, Radio Maria, …) → the jumuiya is
--     given an amount (the 2026 MALENGO sheet) and pays it; the % is computed.
-- A jumuiya (or the parish for it) records an assignment: which contribution,
-- how much, from when and by when. unit_contributions() returns, for one
-- jumuiya or kigango and one year, every contribution it owes or has paid.
-- ============================================================================

alter table public.campaign_targets add column if not exists starts_on  date;

-- source: migration/20261015_14_unit_assignments.sql
alter table public.campaign_targets add column if not exists due_on     date;

-- source: migration/20261015_14_unit_assignments.sql
alter table public.campaign_targets add column if not exists created_by uuid;

-- source: migration/20261015_14_unit_assignments.sql
alter table public.campaign_targets add column if not exists created_at timestamptz not null default now();

-- source: migration/20261015_14_unit_assignments.sql
-- contribution types that are only headings in the workbook (no money ever
-- recorded) are switched off: hidden everywhere, can be switched on in Settings
update public.contribution_categories c set is_active = false
 where c.code in ('KAPU_LA_MAMA', 'RAFIKI_WA_PAPA') and c.is_active
   and not exists (select 1 from public.finance_transactions t where t.category_id = c.id);

-- source: migration/20261015_14_unit_assignments.sql
-- ---------------------------------------------------------------------------
-- set_unit_target: give a jumuiya / kigango an amount for one contribution
--   p = { org_unit_id, campaign_id | (category_id, year, name), amount,
--         starts_on, due_on, notes }
--   amount 0 / null removes the assignment (only while nothing is paid).
-- ---------------------------------------------------------------------------
create or replace function public.set_unit_target(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_unit public.org_units; v_cat public.contribution_categories; v_camp public.campaigns;
  v_year int; v_name text; v_amount numeric; v_id uuid; v_old public.campaign_targets;
begin
  select * into v_unit from public.org_units where id = (p->>'org_unit_id')::uuid;
  if v_unit.id is null or v_unit.unit_type not in ('jumuiya', 'kigango', 'group') then
    raise exception 'Chagua jumuiya au kigango' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.pledge', v_unit.id) then
    raise exception 'Huna ruhusa ya kupangia michango kwa %', v_unit.name using errcode = '42501';
  end if;
  if p->>'campaign_id' is not null then
    select * into v_camp from public.campaigns where id = (p->>'campaign_id')::uuid and parish_id = v_unit.parish_id;
    if v_camp.id is null then raise exception 'Mchango haupo' using errcode = 'P0001'; end if;
  else
    select * into v_cat from public.contribution_categories where id = (p->>'category_id')::uuid and parish_id = v_unit.parish_id;
    if v_cat.id is null or v_cat.kind in ('zaka', 'expense') then raise exception 'Chagua aina ya mchango' using errcode = 'P0001'; end if;
    v_year := coalesce((p->>'year')::int, extract(year from current_date)::int);
    v_name := coalesce(nullif(trim(p->>'name'), ''), v_cat.name_sw || ' ' || v_year);
    select * into v_camp from public.campaigns
     where parish_id = v_unit.parish_id and category_id = v_cat.id and campaign_year = v_year and lower(name) = lower(v_name);
    if v_camp.id is null then
      insert into public.campaigns (parish_id, category_id, financial_year_id, campaign_year, name, starts_on, ends_on,
                                    giver_level, amount_mode, frequency)
      values (v_unit.parish_id, v_cat.id,
              (select id from public.financial_years where parish_id = v_unit.parish_id and label = v_year::text),
              v_year, v_name, make_date(v_year, 1, 1), make_date(v_year, 12, 31), 'jumuiya', 'assigned', 'yearly')
      returning * into v_camp;
    end if;
  end if;
  v_amount := nullif((p->>'amount')::numeric, 0);
  select * into v_old from public.campaign_targets where campaign_id = v_camp.id and org_unit_id = v_unit.id;
  if v_amount is null then
    if v_old.id is not null then
      delete from public.campaign_targets where id = v_old.id;
      insert into public.audit_log (actor_id, action, table_name, row_id, old_data)
      values (auth.uid(), 'remove_unit_target', 'campaign_targets', v_old.id::text, to_jsonb(v_old));
    end if;
    return jsonb_build_object('status', 'removed', 'campaign_id', v_camp.id);
  end if;
  if v_amount < 0 then raise exception 'Kiasi si sahihi' using errcode = 'P0001'; end if;
  insert into public.campaign_targets (campaign_id, org_unit_id, basis, fixed_amount, starts_on, due_on, notes, created_by)
  values (v_camp.id, v_unit.id, 'fixed', v_amount, (p->>'starts_on')::date, (p->>'due_on')::date, nullif(p->>'notes', ''), auth.uid())
  on conflict (campaign_id, org_unit_id) do update
     set basis = 'fixed', fixed_amount = excluded.fixed_amount, unit_count = null, unit_rate = null,
         starts_on = excluded.starts_on, due_on = excluded.due_on, notes = excluded.notes
  returning id into v_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data)
  values (auth.uid(), 'set_unit_target', 'campaign_targets', v_id::text, to_jsonb(v_old), p);
  return jsonb_build_object('status', 'saved', 'campaign_id', v_camp.id, 'target_id', v_id);
end $$;

-- source: migration/20261015_14_unit_assignments.sql
-- ---------------------------------------------------------------------------
-- unit_contributions: every contribution (except Zaka) a jumuiya / kigango owes
-- or has paid in one year — assigned amount (lengo), family/person amounts,
-- what came in, what is left and the %.
-- ---------------------------------------------------------------------------
create or replace function public.unit_contributions(p_year int, p_unit uuid)
returns table (campaign_id uuid, campaign_name text, category_id uuid, category_code text, category_name text, category_kind text,
               giver_level text, amount_mode text, frequency text,
               target numeric, starts_on date, due_on date, notes text, own_target boolean,
               pledged numeric, paid numeric, collected numeric, obligation numeric, balance numeric, pct numeric, payers bigint)
language sql stable set search_path = public as $$
  with u as (select unnest(public.units_within(p_unit)) as id),
  cps as (
    select cp.*, c.code, c.name_sw, c.kind
      from public.campaigns cp join public.contribution_categories c on c.id = cp.category_id
     where cp.campaign_year = p_year and c.kind not in ('zaka', 'expense')
  ),
  tg as (
    select ct.campaign_id, sum(ct.target_amount) as target, min(ct.starts_on) as s, max(ct.due_on) as d,
           string_agg(ct.notes, '; ') as notes, bool_or(ct.org_unit_id = p_unit) as own
      from public.campaign_targets ct
     where ct.org_unit_id in (select id from u) and ct.campaign_id in (select id from cps)
     group by 1
  ),
  pl as (
    select b.campaign_id, sum(b.pledged) as pledged, sum(b.paid) as paid
      from public.v_pledge_balances b
     where b.status = 'active' and b.campaign_id in (select id from cps)
       and coalesce(b.org_unit_id, b.jumuiya_id) in (select id from u)
     group by 1
  ),
  col as (
    select t.campaign_id, sum(t.net_amount) as collected,
           count(distinct coalesce(t.parishioner_id::text, t.family_id::text, lower(t.payer_name))) as payers
      from public.finance_transactions t
     where t.status = 'posted' and t.kind = 'income' and t.campaign_id in (select id from cps)
       and coalesce(t.org_unit_id, t.jumuiya_id) in (select id from u)
     group by 1
  )
  select cps.id, cps.name, cps.category_id, cps.code, cps.name_sw, cps.kind, cps.giver_level, cps.amount_mode, cps.frequency,
         coalesce(tg.target, 0), coalesce(tg.s, cps.starts_on), coalesce(tg.d, cps.ends_on), tg.notes, coalesce(tg.own, false),
         coalesce(pl.pledged, 0), coalesce(pl.paid, 0), coalesce(col.collected, 0),
         greatest(coalesce(tg.target, 0), coalesce(pl.pledged, 0)),
         case when coalesce(tg.target, 0) > 0 then greatest(tg.target - coalesce(col.collected, 0), 0)
              else greatest(coalesce(pl.pledged, 0) - greatest(coalesce(pl.paid, 0), coalesce(col.collected, 0)), 0) end,
         -- money handed in by the jumuiya as a lump also counts, not only what is linked to each family
         case when coalesce(tg.target, 0) > 0 then round(least(coalesce(col.collected, 0) / tg.target, 9.99) * 100, 1)
              when coalesce(pl.pledged, 0) > 0 then round(least(greatest(coalesce(pl.paid, 0), coalesce(col.collected, 0)) / pl.pledged, 9.99) * 100, 1) end,
         coalesce(col.payers, 0)
    from cps
    left join tg on tg.campaign_id = cps.id
    left join pl on pl.campaign_id = cps.id
    left join col on col.campaign_id = cps.id
   where tg.campaign_id is not null or pl.campaign_id is not null or col.campaign_id is not null
   order by (coalesce(tg.target, 0) + coalesce(pl.pledged, 0)) desc, cps.name
$$;

-- source: migration/20261015_14_unit_assignments.sql
-- ---------------------------------------------------------------------------
-- unit_summary: "pangiwa / bado" now also counts what the jumuiya itself was
-- assigned (lengo), not only family and personal amounts
-- ---------------------------------------------------------------------------
create or replace function public.unit_summary(p_year int, p_parent uuid default null)
returns table (unit_id uuid, unit_name text, unit_type text, ordinal int, families bigint, parishioners bigint,
               zaka numeric, mavuno numeric, ujenzi numeric, sadaka numeric, special numeric, other numeric, income numeric,
               pledged numeric, paid numeric, outstanding numeric)
language sql stable set search_path = public as $$
  with recursive kids as (
    select o.id as child, o.id as unit from public.org_units o
     where o.is_active and (case when p_parent is null
                                 then o.unit_type = 'kigango' and o.parent_id = (select id from public.org_units where unit_type = 'parish' limit 1)
                                 else o.parent_id = p_parent and o.unit_type in ('kigango','jumuiya') end)
    union all
    select k.child, o.id from public.org_units o join kids k on o.parent_id = k.unit
  ),
  tx as (
    select k.child, c.kind as ck, sum(t.net_amount) as amt
      from public.finance_transactions t
      join public.contribution_categories c on c.id = t.category_id
      join kids k on k.unit = coalesce(t.org_unit_id, t.jumuiya_id)
     where t.status = 'posted' and t.kind = 'income'
       and t.txn_date >= make_date(p_year, 1, 1) and t.txn_date < make_date(p_year + 1, 1, 1)
     group by 1, 2
  ),
  pl as (
    select k.child, sum(b.pledged) as pledged, sum(b.paid) as paid, sum(b.outstanding) as outstanding
      from public.v_pledge_balances b join kids k on k.unit = coalesce(b.org_unit_id, b.jumuiya_id)
     where b.campaign_year = p_year and b.status = 'active'
     group by 1
  ),
  tg as (
    select k.child, ct.campaign_id, sum(ct.target_amount) as target
      from public.campaign_targets ct
      join public.campaigns cp on cp.id = ct.campaign_id and cp.campaign_year = p_year
      join kids k on k.unit = ct.org_unit_id
     group by 1, 2
  ),
  tc as (
    select k.child, t.campaign_id, sum(t.net_amount) as col
      from public.finance_transactions t join kids k on k.unit = coalesce(t.org_unit_id, t.jumuiya_id)
     where t.status = 'posted' and t.kind = 'income' and t.campaign_id in (select campaign_id from tg)
     group by 1, 2
  ),
  tgs as (
    select tg.child, sum(tg.target) as target, sum(least(coalesce(tc.col, 0), tg.target)) as paid
      from tg left join tc on tc.child = tg.child and tc.campaign_id = tg.campaign_id
     group by 1
  ),
  fam as (select k.child, count(*) as n from public.families f join kids k on k.unit = f.jumuiya_id where f.status = 'active' group by 1),
  ppl as (select k.child, count(*) as n from public.parishioners p join kids k on k.unit = p.jumuiya_id where p.membership_status = 'active' group by 1)
  select o.id, o.name, o.unit_type, o.ordinal,
         coalesce((select n from fam where fam.child = o.id), 0),
         coalesce((select n from ppl where ppl.child = o.id), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'zaka'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'mavuno'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'ujenzi'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'sadaka'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck in ('special','shukrani')), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck not in ('zaka','mavuno','ujenzi','sadaka','special','shukrani')), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id), 0),
         coalesce((select pledged from pl where pl.child = o.id), 0) + coalesce((select target from tgs where tgs.child = o.id), 0),
         coalesce((select paid from pl where pl.child = o.id), 0) + coalesce((select paid from tgs where tgs.child = o.id), 0),
         coalesce((select outstanding from pl where pl.child = o.id), 0)
           + coalesce((select target - paid from tgs where tgs.child = o.id), 0)
    from public.org_units o
   where o.id in (select child from kids)
   order by o.ordinal nulls last, o.name
$$;

-- source: migration/20261015_15_ledger_tree.sql
-- ============================================================================
-- Minga Parish Management System — migration 15: Miamala by level
--   Vigango → Kigango → Jumuiya → Familia → Muumini → the payments themselves.
-- v_ledger_tree: every ledger line with the kigango and jumuiya it belongs to,
--   also when the payer is the kigango / jumuiya itself (org_unit_id).
-- ledger_tree(): totals for one level, computed in the database (no row limit).
-- ============================================================================

create or replace view public.v_ledger_tree as
select l.*,
       coalesce(l.kigango_id, case when ou.unit_type = 'kigango' then ou.id when pu.unit_type = 'kigango' then pu.id end) as tree_kigango_id,
       coalesce(l.jumuiya_id, case when ou.unit_type in ('jumuiya', 'group') then ou.id end) as tree_jumuiya_id
  from public.v_ledger l
  left join public.org_units ou on ou.id = l.org_unit_id
  left join public.org_units pu on pu.id = ou.parent_id;

-- source: migration/20261015_15_ledger_tree.sql
-- p_level: 'kigango' (all vigango) | 'jumuiya' (of kigango p_parent) |
--          'family' (of jumuiya p_parent) | 'parishioner' (of family p_parent)
-- the row with group_id null is "the level itself": paid at the parish /
-- by the kigango / by the jumuiya / by the family, not by someone below it.
create or replace function public.ledger_tree(p_from date, p_to date, p_level text, p_parent uuid default null,
                                              p_category uuid default null, p_status text default 'posted')
returns table (group_id uuid, group_name text, n bigint, zaka numeric, mavuno numeric, ujenzi numeric, sadaka numeric, other numeric, total numeric)
language sql stable set search_path = public as $$
  with b as (
    select case p_level when 'kigango' then l.tree_kigango_id when 'jumuiya' then l.tree_jumuiya_id
                        when 'family' then l.family_id else l.parishioner_id end as gid,
           l.category_kind as ck, l.net_amount as amt
      from public.v_ledger_tree l
     where l.kind = 'income' and l.txn_date between p_from and p_to
       and (case p_status when 'all' then l.status <> 'rejected' else l.status = p_status end)
       and (p_category is null or l.category_id = p_category)
       and (case p_level when 'kigango' then true
                         when 'jumuiya' then l.tree_kigango_id = p_parent
                         when 'family' then l.tree_jumuiya_id = p_parent
                         else l.family_id = p_parent end)
  )
  select b.gid,
         case p_level when 'kigango' then (select name from public.org_units where id = b.gid)
                      when 'jumuiya' then (select name from public.org_units where id = b.gid)
                      when 'family' then (select family_name from public.families where id = b.gid)
                      else (select full_name from public.parishioners where id = b.gid) end,
         count(*),
         coalesce(sum(amt) filter (where ck = 'zaka'), 0),
         coalesce(sum(amt) filter (where ck = 'mavuno'), 0),
         coalesce(sum(amt) filter (where ck = 'ujenzi'), 0),
         coalesce(sum(amt) filter (where ck = 'sadaka'), 0),
         coalesce(sum(amt) filter (where ck not in ('zaka', 'mavuno', 'ujenzi', 'sadaka')), 0),
         coalesce(sum(amt), 0)
    from b group by b.gid
$$;

-- source: migration/20261015_15_ledger_tree.sql
-- contributions for which the workbook gave every jumuiya an amount (MALENGO)
-- are "kila jumuiya · kupangiwa", not free giving
update public.campaigns cp set giver_level = 'jumuiya', amount_mode = 'assigned'
 where exists (select 1 from public.campaign_targets ct join public.org_units o on o.id = ct.org_unit_id
                where ct.campaign_id = cp.id and o.unit_type in ('jumuiya', 'group'))
   and (cp.giver_level is null or cp.amount_mode = 'free')
   and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id);

-- source: migration/20261015_15_ledger_tree.sql
-- the same when the amounts arrive later (the workbook import runs after setup)
create or replace function public.campaign_targets_rules() returns trigger language plpgsql set search_path = public as $$
begin
  update public.campaigns cp set giver_level = 'jumuiya', amount_mode = 'assigned'
   where cp.id = new.campaign_id and (cp.giver_level is null or cp.amount_mode = 'free')
     and exists (select 1 from public.org_units o where o.id = new.org_unit_id and o.unit_type in ('jumuiya', 'group'))
     and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id);
  return new;
end $$;

-- source: migration/20261015_15_ledger_tree.sql
drop trigger if exists campaign_targets_rules on public.campaign_targets;

-- source: migration/20261015_15_ledger_tree.sql
create trigger campaign_targets_rules after insert on public.campaign_targets for each row execute function public.campaign_targets_rules();

-- source: migration/20261015_16_new_contribution_types.sql
-- ============================================================================
-- Minga Parish Management System — migration 16: a new contribution type can be
-- added wherever a contribution is chosen (recording a payment, assigning a
-- jumuiya, a new campaign) — not only in Settings. If a type with the same name
-- already exists (or exists switched off) it is used / switched back on instead
-- of creating a duplicate.
-- ============================================================================

create or replace function public.create_contribution_type(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_parish uuid := public.default_parish_id();
  v_name text := trim(regexp_replace(coalesce(p->>'name', ''), '\s+', ' ', 'g'));
  v_kind text := coalesce(nullif(p->>'kind', ''), 'special');
  v_cat public.contribution_categories;
  v_code text; v_n int := 1;
begin
  if not (public.has_perm_anywhere('finance.record') or public.has_perm_anywhere('finance.pledge') or public.has_perm_anywhere('finance.configure')) then
    raise exception 'Huna ruhusa ya kuongeza aina ya mchango (permission denied)' using errcode = '42501';
  end if;
  if length(v_name) < 3 then raise exception 'Andika jina la mchango (herufi 3 au zaidi)' using errcode = 'P0001'; end if;
  if v_kind not in ('mavuno','ujenzi','sadaka','special','shukrani','income_other') then
    raise exception 'Aina si sahihi' using errcode = 'P0001';
  end if;
  select * into v_cat from public.contribution_categories
   where parish_id = v_parish and (lower(name_sw) = lower(v_name) or lower(coalesce(name_en, '')) = lower(v_name)) limit 1;
  if v_cat.id is not null then
    if not v_cat.is_active then update public.contribution_categories set is_active = true where id = v_cat.id; end if;
    return jsonb_build_object('id', v_cat.id, 'code', v_cat.code, 'name', v_cat.name_sw, 'created', false);
  end if;
  v_code := left(upper(trim(both '_' from regexp_replace(upper(v_name), '[^A-Z0-9]+', '_', 'g'))), 30);
  if v_code = '' then v_code := 'MCHANGO'; end if;
  while exists (select 1 from public.contribution_categories where parish_id = v_parish and code = v_code || case when v_n = 1 then '' else '_' || v_n end) loop
    v_n := v_n + 1;
  end loop;
  v_code := v_code || case when v_n = 1 then '' else '_' || v_n end;
  insert into public.contribution_categories (parish_id, code, name_sw, kind, is_pledgeable, uses_period_month, fund_id, sort_order)
  values (v_parish, v_code, v_name, v_kind, true, false,
          coalesce((select fund_id from public.contribution_categories where parish_id = v_parish and kind = v_kind and fund_id is not null order by sort_order limit 1),
                   (select id from public.funds where parish_id = v_parish and code = 'SPECIAL')),
          500)
  returning * into v_cat;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'create_contribution_type', 'contribution_categories', v_cat.id::text, to_jsonb(v_cat));
  return jsonb_build_object('id', v_cat.id, 'code', v_cat.code, 'name', v_cat.name_sw, 'created', true);
end $$;

-- source: migration/20261015_17_relation_ticks.sql
-- ============================================================================
-- Minga Parish Management System — migration 17: simpler contribution rules
--   The form ticks who in a family is assigned (Baba, Mama, Mtoto, Mjukuu,
--   Wengine) with an amount each. "Pangia wote" now assigns ONLY the ticked
--   relationships; "WENGINE" covers everyone else (also people with no
--   relationship recorded). With nothing ticked, everyone gets the amount.
-- ============================================================================

create or replace function public.assign_campaign(p_campaign uuid, p_amount numeric default null, p_scope uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  cp public.campaigns; n int := 0; skipped int := 0; v_amt numeric; r record;
  v_mult int; v_units uuid[]; v_rate numeric;
begin
  select * into cp from public.campaigns where id = p_campaign;
  if cp.id is null then raise exception 'Kampeni haipo' using errcode = 'P0001'; end if;
  if cp.status = 'closed' then raise exception 'Kampeni imefungwa' using errcode = 'P0001'; end if;
  if cp.giver_level is null then raise exception 'Weka kwanza "nani anatoa" kwenye kanuni za kampeni hii' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.pledge', p_scope) then
    raise exception 'Huna ruhusa ya kupangia michango (permission denied)' using errcode = '42501';
  end if;
  if p_amount is not null and p_amount <= 0 then raise exception 'Kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
  v_mult := case when cp.frequency = 'monthly' then 12 else 1 end;
  v_units := case when p_scope is null then null else public.units_within(p_scope) end;

  if cp.giver_level = 'parishioner' then
    for r in select p.id, p.relationship, p.jumuiya_id from public.parishioners p
              where p.parish_id = cp.parish_id and p.membership_status = 'active'
                and (v_units is null or p.jumuiya_id = any (v_units))
                and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id and pl.parishioner_id = p.id and pl.status = 'active')
    loop
      if cp.relation_rates <> '{}'::jsonb then
        -- only the relationships ticked on the form (Baba, Mama, Mtoto, … "Wengine" = everyone else)
        v_rate := coalesce((cp.relation_rates ->> upper(btrim(coalesce(r.relationship, ''))))::numeric,
                           (cp.relation_rates ->> 'WENGINE')::numeric);
        if v_rate is null then skipped := skipped + 1; continue; end if;
        v_amt := coalesce(p_amount, v_rate);
      else
        v_amt := coalesce(p_amount, cp.default_amount);
      end if;
      if v_amt is null or v_amt <= 0 then skipped := skipped + 1; continue; end if;
      insert into public.pledges (parish_id, campaign_id, parishioner_id, amount, jumuiya_id, kigango_id, source, created_by)
      values (cp.parish_id, cp.id, r.id, v_amt * v_mult, r.jumuiya_id, public.org_ancestor_of_type(r.jumuiya_id, 'kigango'), 'assigned', auth.uid());
      n := n + 1;
    end loop;
  elsif cp.giver_level = 'family' then
    v_amt := coalesce(p_amount, cp.default_amount);
    if v_amt is null then raise exception 'Weka kiasi cha kupangia kila familia' using errcode = 'P0001'; end if;
    for r in select f.id, f.jumuiya_id from public.families f
              where f.parish_id = cp.parish_id and f.status = 'active'
                and (v_units is null or f.jumuiya_id = any (v_units))
                and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id and pl.family_id = f.id and pl.status = 'active')
    loop
      insert into public.pledges (parish_id, campaign_id, family_id, amount, jumuiya_id, kigango_id, source, created_by)
      values (cp.parish_id, cp.id, r.id, v_amt * v_mult, r.jumuiya_id, public.org_ancestor_of_type(r.jumuiya_id, 'kigango'), 'assigned', auth.uid());
      n := n + 1;
    end loop;
  else
    v_amt := coalesce(p_amount, cp.default_amount);
    if v_amt is null then raise exception 'Weka kiasi cha kupangia kila %', cp.giver_level using errcode = 'P0001'; end if;
    for r in select o.id from public.org_units o
              where o.parish_id = cp.parish_id and o.unit_type = cp.giver_level and o.is_active
                and (v_units is null or o.id = any (v_units))
                and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id and pl.org_unit_id = o.id and pl.status = 'active')
    loop
      insert into public.pledges (parish_id, campaign_id, org_unit_id, amount, jumuiya_id, kigango_id, source, created_by)
      values (cp.parish_id, cp.id, r.id, v_amt * v_mult,
              case when cp.giver_level = 'jumuiya' then r.id end,
              public.org_ancestor_of_type(r.id, 'kigango'), 'assigned', auth.uid());
      n := n + 1;
    end loop;
  end if;

  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), 'assign_campaign', 'campaigns', cp.id::text,
          format('%s waliopangiwa (%s); kiasi %s; eneo %s', n, cp.giver_level, coalesce(p_amount::text, 'kanuni'), coalesce(p_scope::text, 'parokia')));
  return jsonb_build_object('status', 'assigned', 'created', n, 'skipped_no_rate', skipped);
end $$;

-- source: migration/20261015_18_campaign_tree.sql
-- ============================================================================
-- Minga Parish Management System — migration 18: ONE contribution, level by level
--   Radio Maria 2026 → vigango → jumuiya of a kigango → families of a jumuiya →
--   members of a family. Each line: assigned (lengo / pangiwa), given, left, %.
--   The line with group_id null is what belongs to the level itself (paid at
--   the parish, by the kigango, by the jumuiya as a whole, by the family).
-- ============================================================================

create or replace function public.campaign_tree(p_campaign uuid, p_level text, p_parent uuid default null)
returns table (group_id uuid, group_name text, target numeric, pledged numeric, paid numeric, collected numeric,
               obligation numeric, gave numeric, balance numeric, pct numeric, payers bigint, pledges bigint)
language sql stable set search_path = public as $$
  with src as (
    -- what each jumuiya / kigango was given (MALENGO / "Pangia mchango")
    select coalesce(case when ou.unit_type = 'kigango' then ou.id end, public.org_ancestor_of_type(ou.id, 'kigango')) as kg,
           case when ou.unit_type in ('jumuiya', 'group') then ou.id end as jm, null::uuid as fam, null::uuid as per,
           ct.target_amount as target, 0::numeric as pledged, 0::numeric as paid, 0::numeric as collected, null::text as payer, 0 as pl
      from public.campaign_targets ct join public.org_units ou on ou.id = ct.org_unit_id
     where ct.campaign_id = p_campaign
    union all
    -- what each family / person was assigned or promised
    select coalesce(b.kigango_id, public.org_ancestor_of_type(b.jumuiya_id, 'kigango')),
           case when b.org_unit_id is not null and ou.unit_type = 'kigango' then null else b.jumuiya_id end,
           coalesce(b.family_id, pr.family_id), b.parishioner_id,
           0, b.pledged, b.paid, 0, null, 1
      from public.v_pledge_balances b
      left join public.parishioners pr on pr.id = b.parishioner_id
      left join public.org_units ou on ou.id = b.org_unit_id
     where b.campaign_id = p_campaign and b.status = 'active'
    union all
    -- what came in
    select l.tree_kigango_id, l.tree_jumuiya_id, l.family_id, l.parishioner_id,
           0, 0, 0, l.net_amount, coalesce(l.parishioner_id::text, l.family_id::text, lower(l.payer_name)), 0
      from public.v_ledger_tree l
     where l.campaign_id = p_campaign and l.status = 'posted' and l.kind = 'income'
  ),
  lvl as (
    select case p_level when 'kigango' then kg when 'jumuiya' then jm when 'family' then fam else per end as gid, src.*
      from src
     where case p_level when 'kigango' then true when 'jumuiya' then kg = p_parent
                        when 'family' then jm = p_parent else fam = p_parent end
  ),
  agg as (
    select gid, sum(target) as target, sum(pledged) as pledged, sum(paid) as paid, sum(collected) as collected,
           count(distinct payer) as payers, sum(pl) as pledges
      from lvl group by gid
  )
  select a.gid,
         case p_level when 'family' then (select family_name from public.families where id = a.gid)
                      when 'parishioner' then (select full_name from public.parishioners where id = a.gid)
                      else (select name from public.org_units where id = a.gid) end,
         a.target, a.pledged, a.paid, a.collected,
         greatest(a.target, a.pledged),
         case when a.target > 0 then a.collected else greatest(a.paid, a.collected) end,
         greatest(greatest(a.target, a.pledged) - case when a.target > 0 then a.collected else greatest(a.paid, a.collected) end, 0),
         case when greatest(a.target, a.pledged) > 0
              then round(least((case when a.target > 0 then a.collected else greatest(a.paid, a.collected) end) / greatest(a.target, a.pledged), 9.99) * 100, 1) end,
         a.payers, a.pledges
    from agg a
$$;

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
-- ============================================================================
-- Minga Parish Management System — migration 19: split a kigango target
--   Optional jumuiya portions are stored separately from existing targets.
--   They remain part of the kigango total and are not counted twice.
-- ============================================================================

create table if not exists public.kigango_target_allocations (
  id               uuid primary key default gen_random_uuid(),
  parent_target_id uuid not null references public.campaign_targets(id) on delete cascade,
  campaign_id      uuid not null references public.campaigns(id) on delete cascade,
  kigango_id       uuid not null references public.org_units(id) on delete cascade,
  jumuiya_id       uuid not null references public.org_units(id) on delete cascade,
  amount           numeric(14,2) not null check (amount > 0),
  starts_on        date,
  due_on           date,
  notes            text,
  created_by       uuid,
  created_at       timestamptz not null default now(),
  unique (parent_target_id, jumuiya_id)
);

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
create index if not exists kigango_target_allocations_campaign_idx
  on public.kigango_target_allocations(campaign_id, kigango_id, jumuiya_id);

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
-- Save the kigango total and its optional jumuiya portions atomically.
-- The database checks scope permissions and rejects allocations over the total.
create or replace function public.set_kigango_targets(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_kigango public.org_units;
  v_child public.org_units;
  v_old public.kigango_target_allocations;
  v_parent_target_id uuid;
  v_child_id uuid;
  v_saved jsonb;
  v_allocations jsonb;
  v_item jsonb;
  v_amount numeric;
  v_total numeric;
  v_allocated numeric := 0;
  v_distribute boolean;
begin
  select * into v_kigango from public.org_units where id = (p->>'org_unit_id')::uuid;
  if v_kigango.id is null or v_kigango.unit_type <> 'kigango' or not v_kigango.is_active then
    raise exception 'Chagua kigango kinachotumika' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.pledge', v_kigango.id) then
    raise exception 'Huna ruhusa ya kupangia michango kwa %', v_kigango.name using errcode = '42501';
  end if;

  v_distribute := coalesce((p->>'distribute_to_jumuiya')::boolean, false);
  v_allocations := coalesce(p->'allocations', '[]'::jsonb);
  if jsonb_typeof(v_allocations) <> 'array' then
    raise exception 'Orodha ya mgao wa jumuiya si sahihi' using errcode = 'P0001';
  end if;
  v_total := coalesce(nullif(p->>'amount', '')::numeric, 0);
  if v_total < 0 then raise exception 'Kiasi si sahihi' using errcode = 'P0001'; end if;

  if v_distribute then
    if exists (
      select 1 from jsonb_array_elements(v_allocations) as x(item)
       group by x.item->>'org_unit_id' having count(*) > 1
    ) then
      raise exception 'Jumuiya imerudiwa kwenye mgao' using errcode = 'P0001';
    end if;
    for v_item in select value from jsonb_array_elements(v_allocations) loop
      begin
        v_child_id := (v_item->>'org_unit_id')::uuid;
        v_amount := coalesce(nullif(v_item->>'amount', '')::numeric, 0);
      exception when others then
        raise exception 'Jumuiya au kiasi cha mgao si sahihi' using errcode = 'P0001';
      end;
      if v_amount < 0 then raise exception 'Kiasi cha jumuiya hakiwezi kuwa hasi' using errcode = 'P0001'; end if;
      select * into v_child from public.org_units where id = v_child_id;
      if v_child.id is null or not v_child.is_active or v_child.parent_id <> v_kigango.id
         or v_child.unit_type not in ('jumuiya', 'group') or v_child.parish_id <> v_kigango.parish_id then
        raise exception 'Jumuiya lazima iwe chini ya kigango hiki' using errcode = 'P0001';
      end if;
      if v_amount > 0 and not public.has_perm('finance.pledge', v_child.id) then
        raise exception 'Huna ruhusa ya kupangia jumuiya ya %', v_child.name using errcode = '42501';
      end if;
      v_allocated := v_allocated + v_amount;
    end loop;
    if v_allocated > v_total then
      raise exception 'Jumla ya mgao wa jumuiya haiwezi kuzidi kiasi cha kigango' using errcode = 'P0001';
    end if;
  end if;

  v_saved := public.set_unit_target(p);
  v_parent_target_id := nullif(v_saved->>'target_id', '')::uuid;
  if v_parent_target_id is null then
    -- Removing the parent target cascades to any portions linked to it.
    return v_saved;
  end if;

  if not v_distribute then
    for v_old in select * from public.kigango_target_allocations where parent_target_id = v_parent_target_id for update loop
      if not public.has_perm('finance.pledge', v_old.jumuiya_id) then
        raise exception 'Huna ruhusa ya kubadilisha mgao wa jumuiya' using errcode = '42501';
      end if;
      delete from public.kigango_target_allocations where id = v_old.id;
      insert into public.audit_log (actor_id, action, table_name, row_id, old_data)
      values (auth.uid(), 'remove_kigango_allocation', 'kigango_target_allocations', v_old.id::text, to_jsonb(v_old));
    end loop;
    return v_saved || jsonb_build_object('allocated', 0);
  end if;

  -- Remove old portions omitted from the form or set to zero.
  for v_old in
    select * from public.kigango_target_allocations a
     where a.parent_target_id = v_parent_target_id
       and not exists (
         select 1 from jsonb_array_elements(v_allocations) as x(item)
          where x.item->>'org_unit_id' = a.jumuiya_id::text
            and coalesce(nullif(x.item->>'amount', '')::numeric, 0) > 0
       )
     for update
  loop
    if not public.has_perm('finance.pledge', v_old.jumuiya_id) then
      raise exception 'Huna ruhusa ya kubadilisha mgao wa jumuiya' using errcode = '42501';
    end if;
    delete from public.kigango_target_allocations where id = v_old.id;
    insert into public.audit_log (actor_id, action, table_name, row_id, old_data)
    values (auth.uid(), 'remove_kigango_allocation', 'kigango_target_allocations', v_old.id::text, to_jsonb(v_old));
  end loop;

  for v_item in select value from jsonb_array_elements(v_allocations) loop
    v_child_id := (v_item->>'org_unit_id')::uuid;
    v_amount := coalesce(nullif(v_item->>'amount', '')::numeric, 0);
    if v_amount <= 0 then continue; end if;
    select * into v_child from public.org_units where id = v_child_id;
    select * into v_old from public.kigango_target_allocations
     where parent_target_id = v_parent_target_id and jumuiya_id = v_child.id for update;
    insert into public.kigango_target_allocations (parent_target_id, campaign_id, kigango_id, jumuiya_id,
      amount, starts_on, due_on, notes, created_by)
    values (v_parent_target_id, (v_saved->>'campaign_id')::uuid, v_kigango.id, v_child.id,
      v_amount, (p->>'starts_on')::date, (p->>'due_on')::date, nullif(p->>'notes', ''), auth.uid())
    on conflict (parent_target_id, jumuiya_id) do update
       set amount = excluded.amount, starts_on = excluded.starts_on, due_on = excluded.due_on, notes = excluded.notes
    returning id into v_child_id;
    insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data)
    values (auth.uid(), 'set_kigango_allocation', 'kigango_target_allocations', v_child_id::text, to_jsonb(v_old), v_item);
  end loop;
  return v_saved || jsonb_build_object('allocated', v_allocated);
end $$;

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
-- Jumuiya portions count under their own lines. The kigango line remains the
-- total less portions already assigned to its jumuiya.
create or replace function public.campaign_tree(p_campaign uuid, p_level text, p_parent uuid default null)
returns table (group_id uuid, group_name text, target numeric, pledged numeric, paid numeric, collected numeric,
               obligation numeric, gave numeric, balance numeric, pct numeric, payers bigint, pledges bigint)
language sql stable set search_path = public as $$
  with src as (
    select coalesce(case when ou.unit_type = 'kigango' then ou.id end, public.org_ancestor_of_type(ou.id, 'kigango')) as kg,
           case when ou.unit_type in ('jumuiya', 'group') then ou.id end as jm, null::uuid as fam, null::uuid as per,
           case when p_level = 'jumuiya' and ou.unit_type = 'kigango'
             then greatest(ct.target_amount - coalesce((select sum(a.amount) from public.kigango_target_allocations a where a.parent_target_id = ct.id), 0), 0)
             else ct.target_amount end as target,
           0::numeric as pledged, 0::numeric as paid, 0::numeric as collected, null::text as payer, 0 as pl
      from public.campaign_targets ct join public.org_units ou on ou.id = ct.org_unit_id
     where ct.campaign_id = p_campaign
    union all
    select a.kigango_id, a.jumuiya_id, null::uuid, null::uuid,
           case when p_level = 'kigango' then 0::numeric else a.amount end,
           0::numeric, 0::numeric, 0::numeric, null::text, 0
      from public.kigango_target_allocations a
     where a.campaign_id = p_campaign
    union all
    select coalesce(b.kigango_id, public.org_ancestor_of_type(b.jumuiya_id, 'kigango')),
           case when b.org_unit_id is not null and ou.unit_type = 'kigango' then null else b.jumuiya_id end,
           coalesce(b.family_id, pr.family_id), b.parishioner_id,
           0, b.pledged, b.paid, 0, null, 1
      from public.v_pledge_balances b
      left join public.parishioners pr on pr.id = b.parishioner_id
      left join public.org_units ou on ou.id = b.org_unit_id
     where b.campaign_id = p_campaign and b.status = 'active'
    union all
    select l.tree_kigango_id, l.tree_jumuiya_id, l.family_id, l.parishioner_id,
           0, 0, 0, l.net_amount, coalesce(l.parishioner_id::text, l.family_id::text, lower(l.payer_name)), 0
      from public.v_ledger_tree l
     where l.campaign_id = p_campaign and l.status = 'posted' and l.kind = 'income'
  ),
  lvl as (
    select case p_level when 'kigango' then kg when 'jumuiya' then jm when 'family' then fam else per end as gid, src.*
      from src
     where case p_level when 'kigango' then true when 'jumuiya' then kg = p_parent
                        when 'family' then jm = p_parent else fam = p_parent end
  ),
  agg as (
    select gid, sum(target) as target, sum(pledged) as pledged, sum(paid) as paid, sum(collected) as collected,
           count(distinct payer) as payers, sum(pl) as pledges
      from lvl group by gid
  )
  select a.gid,
         case p_level when 'family' then (select family_name from public.families where id = a.gid)
                      when 'parishioner' then (select full_name from public.parishioners where id = a.gid)
                      else (select name from public.org_units where id = a.gid) end,
         a.target, a.pledged, a.paid, a.collected,
         greatest(a.target, a.pledged),
         case when a.target > 0 then a.collected else greatest(a.paid, a.collected) end,
         greatest(greatest(a.target, a.pledged) - case when a.target > 0 then a.collected else greatest(a.paid, a.collected) end, 0),
         case when greatest(a.target, a.pledged) > 0
              then round(least((case when a.target > 0 then a.collected else greatest(a.paid, a.collected) end) / greatest(a.target, a.pledged), 9.99) * 100, 1) end,
         a.payers, a.pledges
    from agg a
$$;

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
-- An allocation is part of a kigango target, not an extra target in a kigango
-- total. At a jumuiya scope it is included in that jumuiya's assigned amount.
create or replace function public.unit_contributions(p_year int, p_unit uuid)
returns table (campaign_id uuid, campaign_name text, category_id uuid, category_code text, category_name text, category_kind text,
               giver_level text, amount_mode text, frequency text,
               target numeric, starts_on date, due_on date, notes text, own_target boolean,
               pledged numeric, paid numeric, collected numeric, obligation numeric, balance numeric, pct numeric, payers bigint)
language sql stable set search_path = public as $$
  with u as (select unnest(public.units_within(p_unit)) as id),
  unit as (select unit_type from public.org_units where id = p_unit),
  cps as (
    select cp.*, c.code, c.name_sw, c.kind from public.campaigns cp join public.contribution_categories c on c.id = cp.category_id
     where cp.campaign_year = p_year and c.kind not in ('zaka', 'expense')
  ),
  target_rows as (
    select ct.campaign_id, ct.target_amount as target, ct.starts_on, ct.due_on, ct.notes, ct.org_unit_id = p_unit as own
      from public.campaign_targets ct
     where ct.org_unit_id in (select id from u) and ct.campaign_id in (select id from cps)
    union all
    select a.campaign_id, a.amount, a.starts_on, a.due_on, a.notes, a.jumuiya_id = p_unit
      from public.kigango_target_allocations a
     where (select unit_type from unit) <> 'kigango' and a.jumuiya_id in (select id from u)
       and a.campaign_id in (select id from cps)
  ),
  tg as (
    select campaign_id, sum(target) as target, min(starts_on) as s, max(due_on) as d,
           string_agg(notes, '; ') as notes, bool_or(own) as own
      from target_rows group by campaign_id
  ),
  pl as (
    select b.campaign_id, sum(b.pledged) as pledged, sum(b.paid) as paid
      from public.v_pledge_balances b
     where b.status = 'active' and b.campaign_id in (select id from cps)
       and coalesce(b.org_unit_id, b.jumuiya_id) in (select id from u)
     group by b.campaign_id
  ),
  col as (
    select t.campaign_id, sum(t.net_amount) as collected,
           count(distinct coalesce(t.parishioner_id::text, t.family_id::text, lower(t.payer_name))) as payers
      from public.finance_transactions t
     where t.status = 'posted' and t.kind = 'income' and t.campaign_id in (select id from cps)
       and coalesce(t.org_unit_id, t.jumuiya_id) in (select id from u)
     group by t.campaign_id
  )
  select cps.id, cps.name, cps.category_id, cps.code, cps.name_sw, cps.kind, cps.giver_level, cps.amount_mode, cps.frequency,
         coalesce(tg.target, 0), coalesce(tg.s, cps.starts_on), coalesce(tg.d, cps.ends_on), tg.notes, coalesce(tg.own, false),
         coalesce(pl.pledged, 0), coalesce(pl.paid, 0), coalesce(col.collected, 0),
         greatest(coalesce(tg.target, 0), coalesce(pl.pledged, 0)),
         case when coalesce(tg.target, 0) > 0 then greatest(tg.target - coalesce(col.collected, 0), 0)
              else greatest(coalesce(pl.pledged, 0) - greatest(coalesce(pl.paid, 0), coalesce(col.collected, 0)), 0) end,
         case when coalesce(tg.target, 0) > 0 then round(least(coalesce(col.collected, 0) / tg.target, 9.99) * 100, 1)
              when coalesce(pl.pledged, 0) > 0 then round(least(greatest(coalesce(pl.paid, 0), coalesce(col.collected, 0)) / pl.pledged, 9.99) * 100, 1) end,
         coalesce(col.payers, 0)
    from cps left join tg on tg.campaign_id = cps.id left join pl on pl.campaign_id = cps.id left join col on col.campaign_id = cps.id
   where tg.campaign_id is not null or pl.campaign_id is not null or col.campaign_id is not null
   order by (coalesce(tg.target, 0) + coalesce(pl.pledged, 0)) desc, cps.name
$$;

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
-- In kigango summaries, keep the parent target as the total. When a specific
-- kigango's jumuiya are listed, show each of their allocation portions.
create or replace function public.unit_summary(p_year int, p_parent uuid default null)
returns table (unit_id uuid, unit_name text, unit_type text, ordinal int, families bigint, parishioners bigint,
               zaka numeric, mavuno numeric, ujenzi numeric, sadaka numeric, special numeric, other numeric, income numeric,
               pledged numeric, paid numeric, outstanding numeric)
language sql stable set search_path = public as $$
  with recursive kids as (
    select o.id as child, o.id as unit
      from public.org_units o
     where o.is_active and (case when p_parent is null
       then o.unit_type = 'kigango' and o.parent_id = (select id from public.org_units where unit_type = 'parish' limit 1)
       else o.parent_id = p_parent and o.unit_type in ('kigango','jumuiya') end)
    union all
    select k.child, o.id from public.org_units o join kids k on o.parent_id = k.unit
  ),
  tx as (
    select k.child, c.kind as ck, sum(t.net_amount) as amt
      from public.finance_transactions t join public.contribution_categories c on c.id = t.category_id
      join kids k on k.unit = coalesce(t.org_unit_id, t.jumuiya_id)
     where t.status = 'posted' and t.kind = 'income' and t.txn_date >= make_date(p_year, 1, 1) and t.txn_date < make_date(p_year + 1, 1, 1)
     group by k.child, c.kind
  ),
  pl as (
    select k.child, sum(b.pledged) as pledged, sum(b.paid) as paid, sum(b.outstanding) as outstanding
      from public.v_pledge_balances b join kids k on k.unit = coalesce(b.org_unit_id, b.jumuiya_id)
     where b.campaign_year = p_year and b.status = 'active' group by k.child
  ),
  target_rows as (
    select k.child, ct.campaign_id, ct.target_amount as target
      from public.campaign_targets ct join public.campaigns cp on cp.id = ct.campaign_id and cp.campaign_year = p_year
      join kids k on k.unit = ct.org_unit_id
    union all
    select k.child, a.campaign_id, a.amount
      from public.kigango_target_allocations a
      join public.campaigns cp on cp.id = a.campaign_id and cp.campaign_year = p_year
      join kids k on k.unit = a.jumuiya_id
     where p_parent is not null
  ),
  tg as (select child, campaign_id, sum(target) as target from target_rows group by child, campaign_id),
  tc as (
    select k.child, t.campaign_id, sum(t.net_amount) as col
      from public.finance_transactions t join kids k on k.unit = coalesce(t.org_unit_id, t.jumuiya_id)
     where t.status = 'posted' and t.kind = 'income' and t.campaign_id in (select campaign_id from tg)
     group by k.child, t.campaign_id
  ),
  tgs as (
    select tg.child, sum(tg.target) as target, sum(least(coalesce(tc.col, 0), tg.target)) as paid
      from tg left join tc on tc.child = tg.child and tc.campaign_id = tg.campaign_id group by tg.child
  ),
  fam as (select k.child, count(*) as n from public.families f join kids k on k.unit = f.jumuiya_id where f.status = 'active' group by k.child),
  ppl as (select k.child, count(*) as n from public.parishioners p join kids k on k.unit = p.jumuiya_id where p.membership_status = 'active' group by k.child)
  select o.id, o.name, o.unit_type, o.ordinal,
         coalesce((select n from fam where fam.child = o.id), 0), coalesce((select n from ppl where ppl.child = o.id), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'zaka'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'mavuno'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'ujenzi'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck = 'sadaka'), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck in ('special','shukrani')), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id and ck not in ('zaka','mavuno','ujenzi','sadaka','special','shukrani')), 0),
         coalesce((select sum(amt) from tx where tx.child = o.id), 0),
         coalesce((select pledged from pl where pl.child = o.id), 0) + coalesce((select target from tgs where tgs.child = o.id), 0),
         coalesce((select paid from pl where pl.child = o.id), 0) + coalesce((select paid from tgs where tgs.child = o.id), 0),
         coalesce((select outstanding from pl where pl.child = o.id), 0) + coalesce((select target - paid from tgs where tgs.child = o.id), 0)
    from public.org_units o where o.id in (select child from kids) order by o.ordinal nulls last, o.name
$$;

-- source: migration/20261015_20_self_assessed_campaigns.sql
-- ============================================================================
-- Minga Parish Management System — migration 20: open contribution targets
-- A contribution may be recorded for a jumuiya without fixing its amount.
-- In that case target_amount remains zero, but the target row keeps the
-- contribution visible so the jumuiya can decide what to give.
-- ============================================================================

alter table public.campaign_targets
  add column if not exists self_assessed boolean not null default false;

-- source: migration/20261015_20_self_assessed_campaigns.sql
-- Keep the existing zero-means-remove behavior unless the form explicitly
-- marks this as an open contribution for the community to decide.
create or replace function public.set_unit_target(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_unit public.org_units; v_cat public.contribution_categories; v_camp public.campaigns;
  v_year int; v_name text; v_amount numeric; v_id uuid; v_old public.campaign_targets;
  v_self_assessed boolean := coalesce((p->>'self_assessed')::boolean, false);
begin
  select * into v_unit from public.org_units where id = (p->>'org_unit_id')::uuid;
  if v_unit.id is null or v_unit.unit_type not in ('jumuiya', 'kigango', 'group') then
    raise exception 'Chagua jumuiya au kigango' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.pledge', v_unit.id) then
    raise exception 'Huna ruhusa ya kupangia michango kwa %', v_unit.name using errcode = '42501';
  end if;
  if p->>'campaign_id' is not null then
    select * into v_camp from public.campaigns where id = (p->>'campaign_id')::uuid and parish_id = v_unit.parish_id;
    if v_camp.id is null then raise exception 'Mchango haupo' using errcode = 'P0001'; end if;
  else
    select * into v_cat from public.contribution_categories where id = (p->>'category_id')::uuid and parish_id = v_unit.parish_id;
    if v_cat.id is null or v_cat.kind in ('zaka', 'expense') then raise exception 'Chagua aina ya mchango' using errcode = 'P0001'; end if;
    v_year := coalesce((p->>'year')::int, extract(year from current_date)::int);
    v_name := coalesce(nullif(trim(p->>'name'), ''), v_cat.name_sw || ' ' || v_year);
    select * into v_camp from public.campaigns
     where parish_id = v_unit.parish_id and category_id = v_cat.id and campaign_year = v_year and lower(name) = lower(v_name);
    if v_camp.id is null then
      insert into public.campaigns (parish_id, category_id, financial_year_id, campaign_year, name, starts_on, ends_on,
                                    giver_level, amount_mode, frequency)
      values (v_unit.parish_id, v_cat.id,
              (select id from public.financial_years where parish_id = v_unit.parish_id and label = v_year::text),
              v_year, v_name, make_date(v_year, 1, 1), make_date(v_year, 12, 31), 'jumuiya',
              case when v_self_assessed then 'free' else 'assigned' end, 'yearly')
      returning * into v_camp;
    end if;
  end if;
  v_amount := coalesce(nullif(p->>'amount', '')::numeric, 0);
  if v_self_assessed then v_amount := 0; end if;
  select * into v_old from public.campaign_targets where campaign_id = v_camp.id and org_unit_id = v_unit.id;
  if v_amount = 0 and not v_self_assessed then
    if v_old.id is not null then
      delete from public.campaign_targets where id = v_old.id;
      insert into public.audit_log (actor_id, action, table_name, row_id, old_data)
      values (auth.uid(), 'remove_unit_target', 'campaign_targets', v_old.id::text, to_jsonb(v_old));
    end if;
    return jsonb_build_object('status', 'removed', 'campaign_id', v_camp.id);
  end if;
  if v_amount < 0 then raise exception 'Kiasi si sahihi' using errcode = 'P0001'; end if;
  insert into public.campaign_targets (campaign_id, org_unit_id, basis, fixed_amount, starts_on, due_on, notes, created_by, self_assessed)
  values (v_camp.id, v_unit.id, 'fixed', v_amount, (p->>'starts_on')::date, (p->>'due_on')::date, nullif(p->>'notes', ''), auth.uid(), v_self_assessed)
  on conflict (campaign_id, org_unit_id) do update
     set basis = 'fixed', fixed_amount = excluded.fixed_amount, unit_count = null, unit_rate = null,
         starts_on = excluded.starts_on, due_on = excluded.due_on, notes = excluded.notes,
         self_assessed = excluded.self_assessed
  returning id into v_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data)
  values (auth.uid(), 'set_unit_target', 'campaign_targets', v_id::text, to_jsonb(v_old), p);
  return jsonb_build_object('status', 'saved', 'campaign_id', v_camp.id, 'target_id', v_id, 'self_assessed', v_self_assessed);
end $$;

-- source: migration/20261015_20_self_assessed_campaigns.sql
-- An open target should not switch a free-giving campaign into assigned mode.
create or replace function public.campaign_targets_rules() returns trigger language plpgsql set search_path = public as $$
begin
  if new.self_assessed then return new; end if;
  update public.campaigns cp set giver_level = 'jumuiya', amount_mode = 'assigned'
   where cp.id = new.campaign_id and (cp.giver_level is null or cp.amount_mode = 'free')
     and exists (select 1 from public.org_units o where o.id = new.org_unit_id and o.unit_type in ('jumuiya', 'group'))
     and not exists (select 1 from public.pledges pl where pl.campaign_id = cp.id);
  return new;
end $$;

-- source: migration/20261015_20_self_assessed_campaigns.sql
drop trigger if exists campaign_targets_rules on public.campaign_targets;

-- source: migration/20261015_20_self_assessed_campaigns.sql
create trigger campaign_targets_rules after insert on public.campaign_targets for each row execute function public.campaign_targets_rules();

-- source: migration/20261015_21_campaign_admin.sql
-- Campaign names can be corrected in the UI. Deletion is allowed only while
-- the campaign has no financial history or issued envelope batches.
create or replace function public.rename_campaign(p_id uuid, p_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  c public.campaigns;
  v_name text := trim(coalesce(p_name, ''));
  v_old_name text;
begin
  select * into c from public.campaigns where id = p_id;
  if c.id is null then
    raise exception 'Mchango haupo' using errcode = 'P0001';
  end if;
  v_old_name := c.name;

  if not public.is_platform_admin() and not exists (
    select 1
      from public.parish_user_roles ur
      join public.role_permissions rp on rp.role_code = ur.role_code
     where ur.user_id = auth.uid()
       and ur.parish_id = c.parish_id
       and ur.org_unit_id is null
       and rp.permission = 'finance.configure'
  ) then
    raise exception 'Huna ruhusa ya kubadilisha mipangilio ya fedha katika parokia hii (permission denied)' using errcode = '42501';
  end if;
  if v_name = '' or length(v_name) > 160 then
    raise exception 'Jina la mchango linahitajika (herufi zisizozidi 160)' using errcode = 'P0001';
  end if;

  update public.campaigns set name = v_name where id = p_id returning * into c;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data)
  values (auth.uid(), 'rename_campaign', 'campaigns', p_id::text,
          jsonb_build_object('name', v_old_name),
          jsonb_build_object('name', v_name));
  return jsonb_build_object('status', 'renamed', 'name', v_name);
end $$;

-- source: migration/20261015_21_campaign_admin.sql
create or replace function public.delete_campaign(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  c public.campaigns;
  n_tx bigint;
  n_pledges bigint;
  n_envelopes bigint;
begin
  select * into c from public.campaigns where id = p_id;
  if c.id is null then
    raise exception 'Mchango haupo' using errcode = 'P0001';
  end if;

  if not public.is_platform_admin() and not exists (
    select 1
      from public.parish_user_roles ur
      join public.role_permissions rp on rp.role_code = ur.role_code
     where ur.user_id = auth.uid()
       and ur.parish_id = c.parish_id
       and ur.org_unit_id is null
       and rp.permission = 'finance.configure'
  ) then
    raise exception 'Huna ruhusa ya kubadilisha mipangilio ya fedha katika parokia hii (permission denied)' using errcode = '42501';
  end if;

  select count(*) into n_tx from public.finance_transactions where campaign_id = p_id;
  if n_tx > 0 then
    raise exception 'Mchango "%" una miamala % — hauwezi kufutwa ili historia ya malipo ibaki salama.', c.name, n_tx using errcode = 'P0001';
  end if;

  select count(*) into n_pledges from public.pledges where campaign_id = p_id;
  if n_pledges > 0 then
    raise exception 'Mchango "%" una ahadi % — hauwezi kufutwa ili taarifa za ahadi zibaki salama.', c.name, n_pledges using errcode = 'P0001';
  end if;

  select count(*) into n_envelopes from public.envelope_batches where campaign_id = p_id;
  if n_envelopes > 0 then
    raise exception 'Mchango "%" una bahasha % — hauwezi kufutwa. Zima kampeni badala yake.', c.name, n_envelopes using errcode = 'P0001';
  end if;

  if exists (select 1 from public.campaigns where previous_campaign_id = p_id) then
    raise exception 'Kampeni hii imeunganishwa na kampeni nyingine — haiwezi kufutwa.' using errcode = 'P0001';
  end if;

  -- Targets are plans, not payments; they are removed by the campaign's
  -- ON DELETE CASCADE foreign key only after all history checks pass.
  delete from public.campaigns where id = p_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data)
  values (auth.uid(), 'delete_campaign', 'campaigns', p_id::text, to_jsonb(c));
  return jsonb_build_object('status', 'deleted');
end $$;

-- source: migration/20261015_22_zaka_split.sql
-- Zaka brought by a jumuiya, divided among its families and members.
-- A jumuiya representative brings one sum (e.g. 200,000) with a list of who
-- paid it. The sum is split into lines — a family, or members of a family —
-- and every line becomes its own payment (own receipt) in ONE transaction:
-- either every line is posted or none is. The lines must add up exactly to
-- the sum that was brought.
--   p: idempotency_key, jumuiya_id, amount, txn_date, payment_method,
--      reference_no, period_month, brought_by, receiving_officer,
--      lines: [{ family_id | parishioner_id, amount }]
create or replace function public.post_zaka_split(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := (p->>'idempotency_key')::uuid;
  v_parish uuid := public.default_parish_id();
  v_total numeric(14,2) := round((p->>'amount')::numeric, 2);
  v_jum public.org_units;
  v_cat uuid;
  v_line jsonb; v_idx bigint;
  v_sum numeric := 0;
  v_fam uuid; v_per uuid; v_amt numeric(14,2);
  v_seen text[] := '{}';
  v_desc text;
  v_r jsonb;
  v_receipts jsonb := '[]'::jsonb;
begin
  if v_key is null then raise exception 'idempotency_key inahitajika' using errcode = 'P0001'; end if;
  select * into v_jum from public.org_units where id = (p->>'jumuiya_id')::uuid and parish_id = v_parish;
  if v_jum.id is null or v_jum.unit_type not in ('jumuiya', 'group') then
    raise exception 'Jumuiya haijulikani' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.record', v_jum.id) then
    raise exception 'Huna ruhusa ya kurekodi malipo (permission denied)' using errcode = '42501';
  end if;
  select id into v_cat from public.contribution_categories where parish_id = v_parish and code = 'ZAKA' and is_active;
  if v_cat is null then raise exception 'Aina ya mchango "Zaka" haipo' using errcode = 'P0001'; end if;
  if v_total is null or v_total <= 0 then raise exception 'Kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 then
    raise exception 'Gawanya kiasi kwa angalau familia moja' using errcode = 'P0001';
  end if;

  -- same submission already processed (retry / double click) → its receipts
  if exists (select 1 from public.finance_transactions where idempotency_key = md5(v_key::text || ':1')::uuid) then
    select coalesce(jsonb_agg(jsonb_build_object('payer', t.payer_name, 'amount', t.amount, 'receipt_no', r.receipt_no, 'receipt_id', r.id) order by i), '[]')
      into v_receipts
      from generate_series(1, jsonb_array_length(p->'lines')) i
      join public.finance_transactions t on t.idempotency_key = md5(v_key::text || ':' || i)::uuid
      left join public.receipts r on r.transaction_id = t.id;
    return jsonb_build_object('status', 'already_posted', 'receipts', v_receipts);
  end if;

  -- every line: one payer of this jumuiya, a positive amount, nobody twice
  for v_line in select * from jsonb_array_elements(p->'lines') loop
    v_fam := nullif(v_line->>'family_id', '')::uuid;
    v_per := nullif(v_line->>'parishioner_id', '')::uuid;
    v_amt := round((v_line->>'amount')::numeric, 2);
    if (v_fam is null) = (v_per is null) then
      raise exception 'Kila mstari ni familia au muumini mmoja' using errcode = 'P0001';
    end if;
    if v_amt is null or v_amt <= 0 then raise exception 'Kila kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
    if v_fam is not null and not exists (select 1 from public.families where id = v_fam and jumuiya_id = v_jum.id) then
      raise exception 'Familia si ya Jumuiya ya %', v_jum.name using errcode = 'P0001';
    end if;
    if v_per is not null and not exists (select 1 from public.parishioners where id = v_per and jumuiya_id = v_jum.id) then
      raise exception 'Muumini si wa Jumuiya ya %', v_jum.name using errcode = 'P0001';
    end if;
    if coalesce(v_fam, v_per)::text = any (v_seen) then
      raise exception 'Mlipaji mmoja ameandikwa mara mbili' using errcode = 'P0001';
    end if;
    v_seen := v_seen || coalesce(v_fam, v_per)::text;
    v_sum := v_sum + v_amt;
  end loop;
  if v_sum <> v_total then
    raise exception 'Mgawanyo (TZS %) haulingani na kiasi kilicholetwa (TZS %)', v_sum, v_total using errcode = 'P0001';
  end if;

  v_desc := left(concat_ws(' — ', 'Zaka ya Jumuiya ya ' || v_jum.name,
                 'imeletwa na ' || nullif(btrim(p->>'brought_by'), ''),
                 'jumla TZS ' || to_char(v_total, 'FM999,999,999,990')), 300);

  for v_line, v_idx in select * from jsonb_array_elements(p->'lines') with ordinality loop
    v_r := public.post_payment(jsonb_build_object(
      'idempotency_key', md5(v_key::text || ':' || v_idx)::uuid,
      'amount', v_line->'amount', 'txn_date', p->'txn_date', 'category_id', v_cat,
      'payment_method', p->'payment_method', 'reference_no', p->'reference_no',
      'period_month', p->'period_month', 'description', v_desc,
      'family_id', nullif(v_line->>'family_id', ''), 'parishioner_id', nullif(v_line->>'parishioner_id', ''),
      'receiving_officer', p->'receiving_officer', 'confirm_duplicate', true));
    v_receipts := v_receipts || jsonb_build_object('payer', (select payer_name from public.finance_transactions where id = (v_r->>'transaction_id')::uuid),
      'amount', v_line->'amount', 'receipt_no', v_r->>'receipt_no', 'receipt_id', v_r->>'receipt_id');
  end loop;

  return jsonb_build_object('status', 'posted', 'total', v_total, 'count', jsonb_array_length(v_receipts), 'receipts', v_receipts);
end $$;

-- source: migration/20261015_23_payment_attachments.sql
-- ============================================================================
-- Minga Parish Management System — migration 23: proof of payment (optional)
--   A photo of the bank slip or a PDF can be attached to any payment, when it
--   is recorded or later. Files live in the private Storage bucket
--   "payment-proofs" under <transaction id>/…; this table says which payment a
--   file belongs to. Whoever can see the payment can see its proof.
-- ============================================================================

create table if not exists public.transaction_attachments (
  id              uuid primary key default gen_random_uuid(),
  transaction_id  uuid not null references public.finance_transactions(id),
  storage_path    text not null,                 -- path inside the bucket payment-proofs
  file_name       text not null,
  mime_type       text,
  size_bytes      bigint,
  uploaded_by     uuid default auth.uid(),
  created_at      timestamptz not null default now()
);

-- source: migration/20261015_23_payment_attachments.sql
create index if not exists transaction_attachments_txn_idx on public.transaction_attachments (transaction_id);

-- source: migration/20261015_23_payment_attachments.sql
-- record an uploaded file against one payment, or every line of one batch
--   p: transaction_ids: [uuid], storage_path, file_name, mime_type, size_bytes
create or replace function public.add_payment_attachment(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_path text := btrim(coalesce(p->>'storage_path', ''));
  v_mime text := lower(coalesce(p->>'mime_type', ''));
  v_size bigint := nullif(p->>'size_bytes', '')::bigint;
  v_id uuid; t public.finance_transactions; n int := 0;
begin
  if v_path = '' or v_path like '%..%' then raise exception 'Faili halijulikani' using errcode = 'P0001'; end if;
  if v_mime <> 'application/pdf' and v_mime not like 'image/%' then
    raise exception 'Weka picha au PDF tu' using errcode = 'P0001';
  end if;
  if v_size > 10 * 1024 * 1024 then raise exception 'Faili ni kubwa mno (mwisho MB 10)' using errcode = 'P0001'; end if;
  if jsonb_typeof(p->'transaction_ids') <> 'array' or jsonb_array_length(p->'transaction_ids') = 0 then
    raise exception 'Chagua muamala' using errcode = 'P0001';
  end if;
  for v_id in select distinct x::uuid from jsonb_array_elements_text(p->'transaction_ids') x loop
    select * into t from public.finance_transactions where id = v_id;
    if t.id is null then raise exception 'Muamala haupo' using errcode = 'P0001'; end if;
    if not public.has_perm('finance.record', coalesce(t.org_unit_id, t.jumuiya_id)) then
      raise exception 'Huna ruhusa ya kuambatisha uthibitisho (permission denied)' using errcode = '42501';
    end if;
    insert into public.transaction_attachments (transaction_id, storage_path, file_name, mime_type, size_bytes)
    values (t.id, v_path, left(coalesce(nullif(btrim(p->>'file_name'), ''), 'uthibitisho'), 200), v_mime, v_size);
    n := n + 1;
  end loop;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'add_payment_attachment', 'transaction_attachments', v_path, p);
  return jsonb_build_object('status', 'saved', 'count', n);
end $$;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- ============================================================================
-- Minga Parish Management System — migration 24
--   1. ledger_drill(): the payments behind any total on screen (a member's,
--      family's, jumuiya's or kigango's Zaka, Ujenzi, Sadaka…).
--   2. Payments recorded together (a jumuiya's zaka split among its families)
--      share a batch_id, so they can be opened and corrected together.
--   3. redistribute_payments(): a wrong distribution is corrected. The old
--      lines are reversed and the same money is posted again to the right
--      payers / months, in ONE transaction. Nothing is deleted: the reversals
--      and the new receipts stay in the ledger.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- batch: lines posted together by one form
-- ---------------------------------------------------------------------------
alter table public.finance_transactions add column if not exists batch_id uuid;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
create index if not exists ft_batch_idx on public.finance_transactions (batch_id) where batch_id is not null;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- the posting functions mark the lines of one batch through a setting that
-- lasts until the end of the database transaction (post_payment stays as it is)
create or replace function public.ft_set_batch()
returns trigger language plpgsql as $$
begin
  new.batch_id := coalesce(new.batch_id, nullif(current_setting('minga.batch_id', true), '')::uuid);
  return new;
end $$;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
drop trigger if exists finance_transactions_batch on public.finance_transactions;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
create trigger finance_transactions_batch before insert on public.finance_transactions
  for each row execute function public.ft_set_batch();

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- a posted row may still get its batch once (used below for splits posted before this migration)
create or replace function public.protect_posted_transactions()
returns trigger language plpgsql as $$
begin
  if tg_op = 'DELETE' then
    if old.status = 'posted' then
      raise exception 'Muamala uliothibitishwa hauwezi kufutwa — tumia reversal' using errcode = '42501';
    end if;
    return old;
  end if;
  if old.status = 'posted' then
    -- only the reversal link (and a first batch_id) may be set on a posted row
    -- (net_amount is generated: it is still NULL in NEW inside a BEFORE trigger)
    if (to_jsonb(new) - 'reversed_by_id' - 'reversal_reason' - 'net_amount' - case when old.batch_id is null then 'batch_id' else '' end)
       is distinct from (to_jsonb(old) - 'reversed_by_id' - 'reversal_reason' - 'net_amount' - case when old.batch_id is null then 'batch_id' else '' end) then
      raise exception 'Muamala uliothibitishwa hauwezi kubadilishwa — tumia reversal au adjustment' using errcode = '42501';
    end if;
  end if;
  return new;
end $$;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- splits already posted: their lines were written in one database transaction (same posted_at)
update public.finance_transactions t set batch_id = g.batch
  from (select posted_at, recorded_by, (array_agg(id order by txn_no))[1] as batch
          from public.finance_transactions
         where batch_id is null and sign = 1 and description like 'Zaka ya Jumuiya ya % — %'
         group by posted_at, recorded_by having count(*) > 1) g
 where t.batch_id is null and t.sign = 1 and t.description like 'Zaka ya Jumuiya ya % — %'
   and t.posted_at = g.posted_at and t.recorded_by is not distinct from g.recorded_by;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- One external reference (bank / mobile money) = one payment. The lines of one
-- batch share their reference, and a reversed payment frees it for the
-- corrected entry. The index covers single payments; the trigger covers batches.
drop index if exists public.ft_unique_external_ref;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
create unique index if not exists ft_unique_external_ref
  on public.finance_transactions (payment_method, lower(btrim(reference_no)))
  where reference_no is not null and btrim(reference_no) <> '' and sign = 1 and status <> 'rejected'
        and payment_method in ('cheque','bank_transfer','mobile_money') and batch_id is null and reversed_by_id is null;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
create or replace function public.ft_guard_external_ref()
returns trigger language plpgsql as $$
begin
  if new.sign = 1 and new.status <> 'rejected' and new.payment_method in ('cheque','bank_transfer','mobile_money')
     and coalesce(btrim(new.reference_no), '') <> ''
     and exists (select 1 from public.finance_transactions t
                  where t.payment_method = new.payment_method and lower(btrim(t.reference_no)) = lower(btrim(new.reference_no))
                    and t.sign = 1 and t.status <> 'rejected' and t.reversed_by_id is null
                    and (new.batch_id is null or t.batch_id is distinct from new.batch_id)) then
    raise exception 'duplicate key value violates unique constraint "ft_unique_external_ref"' using errcode = '23505';
  end if;
  return new;
end $$;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
drop trigger if exists finance_transactions_external_ref on public.finance_transactions;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
create trigger finance_transactions_external_ref before insert on public.finance_transactions
  for each row execute function public.ft_guard_external_ref();

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- ---------------------------------------------------------------------------
-- ledger_drill: the payments behind a total. Each screen totals by its own
-- rule, and the filter mirrors it:
--   unit         kigango / jumuiya: coalesce(org_unit_id, jumuiya_id) inside it (unit_summary, zaka_grid)
--   unit_self    only what the unit paid itself (org_unit_id = unit)
--   family       family_id (a member's payment carries the family too)
--   parishioner  parishioner_id
--   kinds / not_kinds   contribution groups (zaka, mavuno, ujenzi, sadaka, special, shukrani, income_other)
--   category, campaign, pledge, batch (lines posted together)
--   campaign_year  payments to that year's campaigns (Mavuno / Ujenzi amounts)
--   year         txn_date in the year;  zaka_year   period_month in the year (Zaka grids)
--   period_month one Zaka month;  from / to  a date range
-- Row Level Security applies (SECURITY INVOKER): nobody sees more than before.
-- ---------------------------------------------------------------------------
create or replace function public.ledger_drill(p jsonb)
returns jsonb language sql stable set search_path = public as $$
  with f as (
    select nullif(p->>'unit', '')::uuid as unit, nullif(p->>'unit_self', '')::uuid as unit_self,
           nullif(p->>'family', '')::uuid as family, nullif(p->>'parishioner', '')::uuid as parishioner,
           case when jsonb_typeof(p->'kinds') = 'array' then array(select jsonb_array_elements_text(p->'kinds')) end as kinds,
           case when jsonb_typeof(p->'not_kinds') = 'array' then array(select jsonb_array_elements_text(p->'not_kinds')) end as not_kinds,
           nullif(p->>'category', '')::uuid as category, nullif(p->>'campaign', '')::uuid as campaign,
           nullif(p->>'pledge', '')::uuid as pledge, nullif(p->>'batch', '')::uuid as batch,
           nullif(p->>'year', '')::int as yr, nullif(p->>'campaign_year', '')::int as cyr, nullif(p->>'zaka_year', '')::int as zyr,
           date_trunc('month', nullif(p->>'period_month', '')::date)::date as pm,
           nullif(p->>'from', '')::date as dfrom, nullif(p->>'to', '')::date as dto,
           coalesce(nullif(p->>'status', ''), 'posted') as st
  ),
  rows as (
    select l.*, t.batch_id,
           (select count(*) from public.transaction_attachments a where a.transaction_id = t.id) as attachments
      from public.v_ledger l
      join public.finance_transactions t on t.id = l.id
      cross join f
     where l.kind = 'income'
       and (case f.st when 'all' then l.status <> 'rejected' else l.status = f.st end)
       and (f.unit is null or coalesce(l.org_unit_id, l.jumuiya_id) = any (public.units_within(f.unit)))
       and (f.unit_self is null or l.org_unit_id = f.unit_self)
       and (f.family is null or l.family_id = f.family)
       and (f.parishioner is null or l.parishioner_id = f.parishioner)
       and (f.kinds is null or l.category_kind = any (f.kinds))
       and (f.not_kinds is null or l.category_kind <> all (f.not_kinds))
       and (f.category is null or l.category_id = f.category)
       and (f.campaign is null or l.campaign_id = f.campaign)
       and (f.pledge is null or l.pledge_id = f.pledge)
       and (f.batch is null or t.batch_id = f.batch)
       and (f.yr is null or (l.txn_date >= make_date(f.yr, 1, 1) and l.txn_date < make_date(f.yr + 1, 1, 1)))
       and (f.cyr is null or l.campaign_year = f.cyr)
       and (f.zyr is null or (l.period_month >= make_date(f.zyr, 1, 1) and l.period_month < make_date(f.zyr + 1, 1, 1)))
       and (f.pm is null or l.period_month = f.pm)
       and (f.dfrom is null or l.txn_date >= f.dfrom)
       and (f.dto is null or l.txn_date <= f.dto)
     order by l.txn_date desc, l.txn_no desc
     limit 3000
  )
  select coalesce(jsonb_agg(to_jsonb(rows) order by rows.txn_date desc, rows.txn_no desc), '[]'::jsonb) from rows
$$;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- ---------------------------------------------------------------------------
-- Reversal: the work itself is shared by reverse_transaction (a person with
-- finance.reverse) and redistribute_payments (also the clerk who recorded it).
-- ---------------------------------------------------------------------------
create or replace function public._reverse_txn(p_txn uuid, p_reason text, p_idempotency_key uuid, p_date date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o public.finance_transactions; r public.finance_transactions; v_fy uuid;
begin
  select * into r from public.finance_transactions where idempotency_key = p_idempotency_key;
  if r.id is not null then return jsonb_build_object('status','already_posted','transaction_id',r.id,'txn_no',r.txn_no); end if;
  select * into o from public.finance_transactions where id = p_txn for update;
  if o.id is null then raise exception 'Muamala haupo' using errcode = 'P0001'; end if;
  if o.status <> 'posted' then raise exception 'Muamala haujathibitishwa — hauwezi kurudishwa' using errcode = 'P0001'; end if;
  if o.sign = -1 then raise exception 'Huu tayari ni muamala wa kurudisha (already a reversal)' using errcode = 'P0001'; end if;
  if o.reversed_by_id is not null then raise exception 'Muamala Na. % umesharudishwa (already reversed)', o.txn_no using errcode = 'P0001'; end if;
  if coalesce(btrim(p_reason),'') = '' then raise exception 'Sababu inahitajika (reason required)' using errcode = 'P0001'; end if;
  v_fy := public.assert_period_open(o.parish_id, p_date);

  insert into public.finance_transactions (
    parish_id, idempotency_key, kind, sign, amount, status, txn_date, financial_year_id, period_month,
    category_id, campaign_id, pledge_id, fund_id, money_account_id, to_account_id,
    parishioner_id, family_id, org_unit_id, jumuiya_id, kigango_id, payer_name, payment_method, reference_no,
    description, reverses_id, reversal_reason, event_id, recorded_by, approved_by, posted_at, legacy_receipt_no)
  values (
    o.parish_id, p_idempotency_key, o.kind, -1, o.amount, 'posted', p_date, v_fy, o.period_month,
    o.category_id, o.campaign_id, o.pledge_id, o.fund_id, o.money_account_id, o.to_account_id,
    o.parishioner_id, o.family_id, o.org_unit_id, o.jumuiya_id, o.kigango_id, o.payer_name, o.payment_method, o.reference_no,
    'Kurudisha muamala #' || o.txn_no || ': ' || p_reason, o.id, p_reason, o.event_id, auth.uid(), auth.uid(), now(), o.legacy_receipt_no)
  returning * into r;

  update public.finance_transactions set reversed_by_id = r.id, reversal_reason = p_reason where id = o.id;
  -- mirror allocations: views multiply allocation amounts by the transaction sign
  insert into public.payment_allocations (transaction_id, pledge_id, amount)
    select r.id, pledge_id, amount from public.payment_allocations where transaction_id = o.id;
  perform public.write_journal(r.id);
  update public.receipts set status = 'void', void_reason = p_reason where transaction_id = o.id;
  update public.envelopes set status = 'distributed', returned_on = null, transaction_id = null where transaction_id = o.id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data, note)
  values (auth.uid(), 'reverse_transaction', 'finance_transactions', o.id::text, to_jsonb(o), to_jsonb(r), p_reason);
  return jsonb_build_object('status','posted','transaction_id',r.id,'txn_no',r.txn_no,'reverses_txn_no',o.txn_no);
end $$;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
create or replace function public.reverse_transaction(p_txn uuid, p_reason text, p_idempotency_key uuid, p_date date default current_date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o public.finance_transactions;
begin
  if exists (select 1 from public.finance_transactions where idempotency_key = p_idempotency_key) then
    return public._reverse_txn(p_txn, p_reason, p_idempotency_key, p_date);
  end if;
  select * into o from public.finance_transactions where id = p_txn;
  if o.id is null then raise exception 'Muamala haupo' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.reverse', coalesce(o.org_unit_id, o.jumuiya_id)) then
    raise exception 'Huna ruhusa ya kufuta/kurekebisha muamala (permission denied)' using errcode = '42501';
  end if;
  return public._reverse_txn(p_txn, p_reason, p_idempotency_key, p_date);
end $$;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- ---------------------------------------------------------------------------
-- post_zaka_split (migration 22) — its lines now form one batch
-- ---------------------------------------------------------------------------
create or replace function public.post_zaka_split(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := (p->>'idempotency_key')::uuid;
  v_parish uuid := public.default_parish_id();
  v_total numeric(14,2) := round((p->>'amount')::numeric, 2);
  v_jum public.org_units;
  v_cat uuid;
  v_line jsonb; v_idx bigint;
  v_sum numeric := 0;
  v_fam uuid; v_per uuid; v_amt numeric(14,2);
  v_seen text[] := '{}';
  v_desc text;
  v_r jsonb;
  v_receipts jsonb := '[]'::jsonb;
begin
  if v_key is null then raise exception 'idempotency_key inahitajika' using errcode = 'P0001'; end if;
  select * into v_jum from public.org_units where id = (p->>'jumuiya_id')::uuid and parish_id = v_parish;
  if v_jum.id is null or v_jum.unit_type not in ('jumuiya', 'group') then
    raise exception 'Jumuiya haijulikani' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.record', v_jum.id) then
    raise exception 'Huna ruhusa ya kurekodi malipo (permission denied)' using errcode = '42501';
  end if;
  select id into v_cat from public.contribution_categories where parish_id = v_parish and code = 'ZAKA' and is_active;
  if v_cat is null then raise exception 'Aina ya mchango "Zaka" haipo' using errcode = 'P0001'; end if;
  if v_total is null or v_total <= 0 then raise exception 'Kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 then
    raise exception 'Gawanya kiasi kwa angalau familia moja' using errcode = 'P0001';
  end if;

  -- same submission already processed (retry / double click) → its receipts
  if exists (select 1 from public.finance_transactions where idempotency_key = md5(v_key::text || ':1')::uuid) then
    select coalesce(jsonb_agg(jsonb_build_object('payer', t.payer_name, 'amount', t.amount, 'receipt_no', r.receipt_no, 'receipt_id', r.id, 'transaction_id', t.id) order by i), '[]')
      into v_receipts
      from generate_series(1, jsonb_array_length(p->'lines')) i
      join public.finance_transactions t on t.idempotency_key = md5(v_key::text || ':' || i)::uuid
      left join public.receipts r on r.transaction_id = t.id;
    return jsonb_build_object('status', 'already_posted', 'batch_id', v_key, 'receipts', v_receipts);
  end if;

  -- every line: one payer of this jumuiya, a positive amount, nobody twice
  for v_line in select * from jsonb_array_elements(p->'lines') loop
    v_fam := nullif(v_line->>'family_id', '')::uuid;
    v_per := nullif(v_line->>'parishioner_id', '')::uuid;
    v_amt := round((v_line->>'amount')::numeric, 2);
    if (v_fam is null) = (v_per is null) then
      raise exception 'Kila mstari ni familia au muumini mmoja' using errcode = 'P0001';
    end if;
    if v_amt is null or v_amt <= 0 then raise exception 'Kila kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
    if v_fam is not null and not exists (select 1 from public.families where id = v_fam and jumuiya_id = v_jum.id) then
      raise exception 'Familia si ya Jumuiya ya %', v_jum.name using errcode = 'P0001';
    end if;
    if v_per is not null and not exists (select 1 from public.parishioners where id = v_per and jumuiya_id = v_jum.id) then
      raise exception 'Muumini si wa Jumuiya ya %', v_jum.name using errcode = 'P0001';
    end if;
    if coalesce(v_fam, v_per)::text = any (v_seen) then
      raise exception 'Mlipaji mmoja ameandikwa mara mbili' using errcode = 'P0001';
    end if;
    v_seen := v_seen || coalesce(v_fam, v_per)::text;
    v_sum := v_sum + v_amt;
  end loop;
  if v_sum <> v_total then
    raise exception 'Mgawanyo (TZS %) haulingani na kiasi kilicholetwa (TZS %)', v_sum, v_total using errcode = 'P0001';
  end if;

  v_desc := left(concat_ws(' — ', 'Zaka ya Jumuiya ya ' || v_jum.name,
                 'imeletwa na ' || nullif(btrim(p->>'brought_by'), ''),
                 'jumla TZS ' || to_char(v_total, 'FM999,999,999,990')), 300);

  perform set_config('minga.batch_id', v_key::text, true);
  for v_line, v_idx in select * from jsonb_array_elements(p->'lines') with ordinality loop
    v_r := public.post_payment(jsonb_build_object(
      'idempotency_key', md5(v_key::text || ':' || v_idx)::uuid,
      'amount', v_line->'amount', 'txn_date', p->'txn_date', 'category_id', v_cat,
      'payment_method', p->'payment_method', 'reference_no', p->'reference_no',
      'period_month', p->'period_month', 'description', v_desc,
      'family_id', nullif(v_line->>'family_id', ''), 'parishioner_id', nullif(v_line->>'parishioner_id', ''),
      'receiving_officer', p->'receiving_officer', 'confirm_duplicate', true));
    v_receipts := v_receipts || jsonb_build_object('payer', (select payer_name from public.finance_transactions where id = (v_r->>'transaction_id')::uuid),
      'amount', v_line->'amount', 'receipt_no', v_r->>'receipt_no', 'receipt_id', v_r->>'receipt_id', 'transaction_id', v_r->>'transaction_id');
  end loop;
  perform set_config('minga.batch_id', '', true);

  return jsonb_build_object('status', 'posted', 'batch_id', v_key, 'total', v_total, 'count', jsonb_array_length(v_receipts), 'receipts', v_receipts);
end $$;

-- source: migration/20261015_24_ledger_drill_redistribute.sql
-- ---------------------------------------------------------------------------
-- redistribute_payments: correct who (or which month) a sum was given for.
--   p: idempotency_key, transaction_ids: [uuid], reason,
--      lines: [{ family_id | parishioner_id | org_unit_id, amount, period_month? }],
--      receiving_officer
-- The old lines must be of one kind (same contribution, campaign, payment
-- method and reference); the new lines must add up exactly to them. Allowed to
-- whoever may reverse payments, and to the clerk who recorded them.
-- ---------------------------------------------------------------------------
create or replace function public.redistribute_payments(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := (p->>'idempotency_key')::uuid;
  v_reason text := btrim(coalesce(p->>'reason', ''));
  v_ids uuid[];
  o public.finance_transactions;
  v_first public.finance_transactions;
  v_total numeric(14,2) := 0;
  v_sum numeric(14,2) := 0;
  v_date date;
  v_line jsonb; v_idx bigint;
  v_kinds int; v_amt numeric(14,2);
  v_seen text[] := '{}'; v_who text;
  v_r jsonb;
  v_receipts jsonb := '[]'::jsonb;
  v_desc text;
  i int := 0;
begin
  if v_key is null then raise exception 'idempotency_key inahitajika' using errcode = 'P0001'; end if;

  -- same submission already processed (retry / double click) → its receipts
  if exists (select 1 from public.finance_transactions where idempotency_key = md5(v_key::text || ':1')::uuid) then
    select coalesce(jsonb_agg(jsonb_build_object('payer', t.payer_name, 'amount', t.amount, 'receipt_no', r.receipt_no, 'receipt_id', r.id, 'transaction_id', t.id) order by t.txn_no), '[]')
      into v_receipts
      from public.finance_transactions t left join public.receipts r on r.transaction_id = t.id
     where t.batch_id = v_key;
    return jsonb_build_object('status', 'already_posted', 'batch_id', v_key, 'receipts', v_receipts);
  end if;

  if length(v_reason) < 3 then raise exception 'Andika sababu ya kurekebisha' using errcode = 'P0001'; end if;
  if jsonb_typeof(p->'transaction_ids') <> 'array' or jsonb_array_length(p->'transaction_ids') = 0 then
    raise exception 'Chagua miamala ya kurekebisha' using errcode = 'P0001';
  end if;
  select array_agg(distinct x::uuid) into v_ids from jsonb_array_elements_text(p->'transaction_ids') x;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 then
    raise exception 'Mgawanyo mpya hauna mstari wowote' using errcode = 'P0001';
  end if;

  -- the old lines
  for o in select * from public.finance_transactions where id = any (v_ids) order by txn_no for update loop
    i := i + 1;
    if o.kind <> 'income' or o.status <> 'posted' or o.sign <> 1 then
      raise exception 'Muamala Na. % hauwezi kurekebishwa', o.txn_no using errcode = 'P0001';
    end if;
    if o.reversed_by_id is not null then raise exception 'Muamala Na. % umesharudishwa', o.txn_no using errcode = 'P0001'; end if;
    if not (public.has_perm('finance.reverse', coalesce(o.org_unit_id, o.jumuiya_id))
            or (o.recorded_by = auth.uid() and public.has_perm('finance.record', coalesce(o.org_unit_id, o.jumuiya_id)))) then
      raise exception 'Huna ruhusa ya kurekebisha muamala Na. % (permission denied)', o.txn_no using errcode = '42501';
    end if;
    if v_first.id is null then v_first := o;
    elsif o.category_id <> v_first.category_id or o.campaign_id is distinct from v_first.campaign_id
       or o.payment_method <> v_first.payment_method
       or lower(btrim(coalesce(o.reference_no, ''))) <> lower(btrim(coalesce(v_first.reference_no, ''))) then
      raise exception 'Miamala ya kurekebisha pamoja lazima iwe ya aina moja, njia moja ya malipo na kumbukumbu moja' using errcode = 'P0001';
    end if;
    v_total := v_total + o.amount;
    v_date := least(coalesce(v_date, o.txn_date), o.txn_date);
  end loop;
  if i <> coalesce(array_length(v_ids, 1), 0) then raise exception 'Muamala mmojawapo haupo' using errcode = 'P0001'; end if;

  -- the new lines
  for v_line in select * from jsonb_array_elements(p->'lines') loop
    v_kinds := (nullif(v_line->>'family_id', '') is not null)::int + (nullif(v_line->>'parishioner_id', '') is not null)::int
             + (nullif(v_line->>'org_unit_id', '') is not null)::int;
    if v_kinds <> 1 then raise exception 'Kila mstari ni mlipaji mmoja (muumini, familia au jumuiya)' using errcode = 'P0001'; end if;
    v_amt := round((v_line->>'amount')::numeric, 2);
    if v_amt is null or v_amt <= 0 then raise exception 'Kila kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
    v_who := concat_ws(':', v_line->>'family_id', v_line->>'parishioner_id', v_line->>'org_unit_id',
                       date_trunc('month', coalesce(nullif(v_line->>'period_month', '')::date, v_first.period_month))::date);
    if v_who = any (v_seen) then raise exception 'Mlipaji mmoja ameandikwa mara mbili kwa mwezi mmoja' using errcode = 'P0001'; end if;
    v_seen := v_seen || v_who;
    v_sum := v_sum + v_amt;
  end loop;
  if v_sum <> v_total then
    raise exception 'Mgawanyo mpya (TZS %) lazima ulingane na kiasi cha awali (TZS %)', v_sum, v_total using errcode = 'P0001';
  end if;

  -- reverse the old lines on their own date (reports of that day / month stay right)
  i := 0;
  for o in select * from public.finance_transactions where id = any (v_ids) order by txn_no loop
    i := i + 1;
    perform public._reverse_txn(o.id, 'Marekebisho ya mgawanyo: ' || v_reason, md5(v_key::text || ':r' || i)::uuid, o.txn_date);
  end loop;

  -- post the same money again, as one batch
  v_desc := left('Marekebisho ya mgawanyo: ' || v_reason || coalesce(' — ' || nullif(v_first.description, ''), ''), 300);
  perform set_config('minga.batch_id', v_key::text, true);
  for v_line, v_idx in select * from jsonb_array_elements(p->'lines') with ordinality loop
    v_r := public.post_payment(jsonb_build_object(
      'idempotency_key', md5(v_key::text || ':' || v_idx)::uuid,
      'amount', v_line->'amount', 'txn_date', v_date, 'category_id', v_first.category_id, 'campaign_id', v_first.campaign_id,
      'payment_method', v_first.payment_method, 'reference_no', v_first.reference_no,
      'period_month', coalesce(nullif(v_line->>'period_month', '')::date, v_first.period_month),
      'description', v_desc, 'money_account_id', v_first.money_account_id,
      'family_id', nullif(v_line->>'family_id', ''), 'parishioner_id', nullif(v_line->>'parishioner_id', ''),
      'org_unit_id', nullif(v_line->>'org_unit_id', ''),
      'receiving_officer', p->'receiving_officer', 'confirm_duplicate', true));
    v_receipts := v_receipts || jsonb_build_object('payer', (select payer_name from public.finance_transactions where id = (v_r->>'transaction_id')::uuid),
      'amount', v_line->'amount', 'receipt_no', v_r->>'receipt_no', 'receipt_id', v_r->>'receipt_id', 'transaction_id', v_r->>'transaction_id');
  end loop;
  perform set_config('minga.batch_id', '', true);

  -- proof documents follow the money
  insert into public.transaction_attachments (transaction_id, storage_path, file_name, mime_type, size_bytes, uploaded_by)
  select (r->>'transaction_id')::uuid, a.storage_path, a.file_name, a.mime_type, a.size_bytes, a.uploaded_by
    from jsonb_array_elements(v_receipts) r
    cross join (select distinct on (storage_path) * from public.transaction_attachments where transaction_id = any (v_ids)) a;

  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data, note)
  values (auth.uid(), 'redistribute_payments', 'finance_transactions', v_key::text, to_jsonb(v_ids), v_receipts, v_reason);

  return jsonb_build_object('status', 'posted', 'batch_id', v_key, 'total', v_total, 'count', jsonb_array_length(v_receipts), 'receipts', v_receipts);
end $$;

-- source: migration/20261015_25_person_titles.sql
-- ============================================================================
-- Minga Parish Management System — migration 25: titles (vyeo) in the register
--   The system administrator keeps the list of titles (Katibu, Mwenyekiti,
--   Mhazini…, migration 06 seeds the usual ones). When a member is registered
--   or edited, any number of titles can be given to them: each one is a
--   leadership assignment in the member's own jumuiya (or its kigango, or the
--   parish, by the title's level). A title taken away is ended, not deleted.
-- ============================================================================

alter table public.leadership_positions add column if not exists is_active boolean not null default true;

-- source: migration/20261015_25_person_titles.sql
-- RLS: parish.configure writes

-- the unit a title of this level is held in, for a member of p_jumuiya
create or replace function public.title_unit(p_level text, p_jumuiya uuid)
returns uuid language sql stable set search_path = public as $$
  select case p_level
           when 'jumuiya' then p_jumuiya
           when 'kigango' then public.org_ancestor_of_type(p_jumuiya, 'kigango')
           when 'parish'  then (select id from public.org_units where unit_type = 'parish' order by created_at limit 1)
         end
$$;

-- source: migration/20261015_25_person_titles.sql
-- set the titles a member holds: p_positions is the full list (others are ended today)
create or replace function public.set_person_titles(p_parishioner uuid, p_positions uuid[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  per public.parishioners;
  pos public.leadership_positions;
  a record;
  v_unit uuid;
  n_add int := 0; n_end int := 0;
begin
  select * into per from public.parishioners where id = p_parishioner;
  if per.id is null then raise exception 'Muumini hayupo' using errcode = 'P0001'; end if;
  p_positions := coalesce(p_positions, '{}');

  -- titles taken away
  for a in select la.id, la.org_unit_id from public.leadership_assignments la
            where la.parishioner_id = per.id and la.status = 'active' and la.position_id <> all (p_positions) loop
    if not public.has_perm('registry.write', a.org_unit_id) then
      raise exception 'Huna ruhusa ya kubadilisha cheo hiki (permission denied)' using errcode = '42501';
    end if;
    update public.leadership_assignments set status = 'ended', ends_on = greatest(coalesce(starts_on, current_date), current_date) where id = a.id;
    n_end := n_end + 1;
  end loop;

  -- titles given
  for pos in select * from public.leadership_positions where id = any (p_positions) loop
    continue when exists (select 1 from public.leadership_assignments
                           where parishioner_id = per.id and position_id = pos.id and status = 'active');
    if not pos.is_active then raise exception 'Cheo "%" hakitumiki tena', pos.title_sw using errcode = 'P0001'; end if;
    v_unit := public.title_unit(pos.level, per.jumuiya_id);
    if v_unit is null then
      raise exception 'Cheo "%" kinahitaji muumini awe kwenye jumuiya', pos.title_sw using errcode = 'P0001';
    end if;
    if not public.has_perm('registry.write', v_unit) then
      raise exception 'Huna ruhusa ya kutoa cheo "%" (permission denied)', pos.title_sw using errcode = '42501';
    end if;
    insert into public.leadership_assignments (position_id, org_unit_id, parishioner_id, holder_name, phone, starts_on, status)
    values (pos.id, v_unit, per.id, per.full_name, per.phone, current_date, 'active');
    n_add := n_add + 1;
  end loop;
  return jsonb_build_object('added', n_add, 'ended', n_end);
end $$;

-- source: migration/20261015_25_person_titles.sql
-- a title can be deleted only while nobody has ever held it; otherwise it is switched off
create or replace function public.delete_leadership_position(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('parish.configure') then
    raise exception 'Huna ruhusa (permission denied)' using errcode = '42501';
  end if;
  if exists (select 1 from public.leadership_assignments where position_id = p_id) then
    update public.leadership_positions set is_active = false where id = p_id;
    return jsonb_build_object('status', 'deactivated');
  end if;
  delete from public.leadership_positions where id = p_id;
  return jsonb_build_object('status', 'deleted');
end $$;

-- source: migration/20261015_26_member_move_delete.sql
-- ============================================================================
-- Minga Parish Management System — migration 26: moving and removing members
--   * A member (or a whole family) who moves to another jumuiya takes their
--     record with them, and — when asked — their money too: the jumuiya /
--     kigango a past payment is credited to follows them, so their giving
--     shows under the new jumuiya. Amounts, dates and receipts never change.
--   * A member who is removed from the register leaves their payments behind:
--     the payments stay (with the payer's name and family), only the link to
--     the deleted person is cleared.
--   Posted ledger rows stay immutable: only these functions may change the
--   attribution columns, and they log what they did in audit_log.
-- ============================================================================

-- posted rows: the attribution columns may change only inside the functions below
create or replace function public.protect_posted_transactions()
returns trigger language plpgsql as $$
declare
  v_keep text[] := array['reversed_by_id', 'reversal_reason', 'net_amount'];
begin
  if tg_op = 'DELETE' then
    if old.status = 'posted' then
      raise exception 'Muamala uliothibitishwa hauwezi kufutwa — tumia reversal' using errcode = '42501';
    end if;
    return old;
  end if;
  if old.status = 'posted' then
    -- set by move_parishioner / move_family / delete_parishioner (security definer)
    if coalesce(current_setting('minga.reattribute', true), '') = 'on' then
      v_keep := v_keep || array['parishioner_id', 'family_id', 'jumuiya_id', 'kigango_id', 'org_unit_id', 'payer_name'];
    end if;
    -- only the reversal link may be set on a posted row
    -- (net_amount is generated: it is still NULL in NEW inside a BEFORE trigger)
    if (to_jsonb(new) - v_keep) is distinct from (to_jsonb(old) - v_keep) then
      raise exception 'Muamala uliothibitishwa hauwezi kubadilishwa — tumia reversal au adjustment' using errcode = '42501';
    end if;
  end if;
  return new;
end $$;

-- source: migration/20261015_26_member_move_delete.sql
-- payments / pledges of a set of rows follow the new jumuiya.
-- Only rows credited to the old jumuiya itself move (money given to a kigango
-- or a group directly stays there).
create or replace function public.reattribute_money(p_parishioner uuid, p_family uuid, p_from uuid, p_to uuid, p_new_family uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  v_k uuid := public.org_ancestor_of_type(p_to, 'kigango');
  n int;
begin
  perform set_config('minga.reattribute', 'on', true);
  update public.finance_transactions t
     set jumuiya_id = p_to,
         kigango_id = v_k,
         org_unit_id = case when t.org_unit_id is not distinct from p_from then p_to else t.org_unit_id end,
         family_id = case when p_parishioner is not null and p_new_family is not null then p_new_family else t.family_id end
   where (case when p_parishioner is not null then t.parishioner_id = p_parishioner
               else t.family_id = p_family end)
     and t.jumuiya_id is not distinct from p_from
     and (t.org_unit_id is null or t.org_unit_id = p_from);
  get diagnostics n = row_count;
  perform set_config('minga.reattribute', 'off', true);
  update public.pledges pl
     set jumuiya_id = p_to, kigango_id = v_k
   where (case when p_parishioner is not null then pl.parishioner_id = p_parishioner else pl.family_id = p_family end)
     and pl.jumuiya_id is not distinct from p_from;
  return n;
end $$;

-- source: migration/20261015_26_member_move_delete.sql
-- move one member to another family (and so, maybe, another jumuiya)
--   p_family: the family they join; p_new_family_name: or start a new family
--   in p_jumuiya with this name. p_move_money: their past payments follow.
create or replace function public.move_parishioner(p_parishioner uuid, p_family uuid, p_jumuiya uuid,
                                                   p_new_family_name text default null, p_move_money boolean default true,
                                                   p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  per public.parishioners;
  v_to_fam uuid := p_family;
  v_to_jum uuid := p_jumuiya;
  v_from_jum uuid;
  n int := 0;
begin
  select * into per from public.parishioners where id = p_parishioner;
  if per.id is null then raise exception 'Muumini hayupo' using errcode = 'P0001'; end if;
  v_from_jum := coalesce(per.jumuiya_id, (select jumuiya_id from public.families where id = per.family_id));
  if not public.has_perm('registry.write', v_from_jum) then
    raise exception 'Huna ruhusa ya kumhamisha muumini huyu (permission denied)' using errcode = '42501';
  end if;
  if v_to_fam is not null then
    select jumuiya_id into v_to_jum from public.families where id = v_to_fam;
    if not found then raise exception 'Familia hiyo haipo' using errcode = 'P0001'; end if;
  end if;
  if v_to_jum is null or not exists (select 1 from public.org_units where id = v_to_jum and unit_type = 'jumuiya') then
    raise exception 'Chagua jumuiya anayohamia' using errcode = 'P0001';
  end if;
  if not public.has_perm('registry.write', v_to_jum) then
    raise exception 'Huna ruhusa kwenye jumuiya anayohamia (permission denied)' using errcode = '42501';
  end if;
  if v_to_fam is null then
    if coalesce(btrim(p_new_family_name), '') = '' then
      raise exception 'Chagua familia au andika jina la familia mpya' using errcode = 'P0001';
    end if;
    insert into public.families (parish_id, family_name, jumuiya_id, phone)
    values (per.parish_id, btrim(p_new_family_name), v_to_jum, per.phone) returning id into v_to_fam;
    update public.families set head_parishioner_id = per.id where id = v_to_fam;
  end if;
  if v_to_fam is not distinct from per.family_id then
    raise exception 'Muumini yuko tayari kwenye familia hiyo' using errcode = 'P0001';
  end if;

  -- the person leaves their old family: it no longer has them as head
  update public.families set head_parishioner_id = null where id = per.family_id and head_parishioner_id = per.id;
  update public.parishioners set family_id = v_to_fam, jumuiya_id = v_to_jum,
         membership_status = case when membership_status = 'moved' then 'active' else membership_status end
   where id = per.id;
  update public.membership_history set reason = nullif(btrim(p_reason), '')
   where id = (select max(id) from public.membership_history where parishioner_id = per.id);
  -- titles held in the old jumuiya / kigango end with the move
  if v_from_jum is distinct from v_to_jum then
    update public.leadership_assignments set status = 'ended', ends_on = greatest(coalesce(starts_on, current_date), current_date)
     where parishioner_id = per.id and status = 'active' and org_unit_id in (v_from_jum, public.org_ancestor_of_type(v_from_jum, 'kigango'))
       and org_unit_id is distinct from public.org_ancestor_of_type(v_to_jum, 'kigango');
  end if;
  if p_move_money then
    n := public.reattribute_money(per.id, null, v_from_jum, v_to_jum, v_to_fam);
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data, note)
  values (auth.uid(), 'move_parishioner', 'parishioners', per.id::text,
          jsonb_build_object('from_jumuiya', v_from_jum, 'to_jumuiya', v_to_jum, 'from_family', per.family_id, 'to_family', v_to_fam,
                             'payments_moved', n, 'move_money', p_move_money), nullif(btrim(p_reason), ''));
  return jsonb_build_object('family_id', v_to_fam, 'jumuiya_id', v_to_jum, 'payments_moved', n);
end $$;

-- source: migration/20261015_26_member_move_delete.sql
-- move a whole family (and its members) to another jumuiya
create or replace function public.move_family(p_family uuid, p_jumuiya uuid, p_move_money boolean default true, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  fam public.families;
  n int := 0;
begin
  select * into fam from public.families where id = p_family;
  if fam.id is null then raise exception 'Familia haipo' using errcode = 'P0001'; end if;
  if not exists (select 1 from public.org_units where id = p_jumuiya and unit_type = 'jumuiya') then
    raise exception 'Chagua jumuiya inayohamia' using errcode = 'P0001';
  end if;
  if fam.jumuiya_id is not distinct from p_jumuiya then
    raise exception 'Familia iko tayari kwenye jumuiya hiyo' using errcode = 'P0001';
  end if;
  if not public.has_perm('registry.write', fam.jumuiya_id) or not public.has_perm('registry.write', p_jumuiya) then
    raise exception 'Huna ruhusa ya kuhamisha familia hii (permission denied)' using errcode = '42501';
  end if;
  -- the families trigger moves its members and writes membership_history
  update public.families set jumuiya_id = p_jumuiya,
         status = case when status = 'moved' then 'active' else status end
   where id = fam.id;
  update public.membership_history set reason = nullif(btrim(p_reason), '')
   where id = (select max(id) from public.membership_history where family_id = fam.id);
  if p_move_money then
    n := public.reattribute_money(null, fam.id, fam.jumuiya_id, p_jumuiya, null);
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data, note)
  values (auth.uid(), 'move_family', 'families', fam.id::text,
          jsonb_build_object('from_jumuiya', fam.jumuiya_id, 'to_jumuiya', p_jumuiya, 'payments_moved', n, 'move_money', p_move_money),
          nullif(btrim(p_reason), ''));
  return jsonb_build_object('jumuiya_id', p_jumuiya, 'payments_moved', n);
end $$;

-- source: migration/20261015_26_member_move_delete.sql
-- remove a member from the register. Their payments stay: they keep the
-- payer's name, family and jumuiya; only the link to the person is cleared.
-- Their pledges pass to their family (or jumuiya) so nothing paid is lost.
create or replace function public.delete_parishioner(p_parishioner uuid, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  per public.parishioners;
  pl record;
  v_jum uuid;
  n_tx int := 0; n_pl int := 0;
begin
  select * into per from public.parishioners where id = p_parishioner;
  if per.id is null then raise exception 'Muumini hayupo' using errcode = 'P0001'; end if;
  v_jum := coalesce(per.jumuiya_id, (select jumuiya_id from public.families where id = per.family_id));
  if not public.has_perm('registry.write', v_jum) then
    raise exception 'Huna ruhusa ya kumfuta muumini huyu (permission denied)' using errcode = '42501';
  end if;

  perform set_config('minga.reattribute', 'on', true);
  update public.finance_transactions
     set payer_name = coalesce(nullif(btrim(payer_name), ''), per.full_name),
         family_id = coalesce(family_id, per.family_id),
         parishioner_id = null
   where parishioner_id = per.id;
  get diagnostics n_tx = row_count;
  perform set_config('minga.reattribute', 'off', true);

  for pl in select * from public.pledges where parishioner_id = per.id loop
    -- an active pledge whose new owner already has one for the campaign is closed
    if pl.status = 'active' and exists (
         select 1 from public.pledges x where x.campaign_id = pl.campaign_id and x.status = 'active' and x.id <> pl.id
           and coalesce(x.parishioner_id, x.family_id, x.org_unit_id) = coalesce(per.family_id, v_jum)) then
      update public.pledges set status = 'cancelled', status_reason = 'Muumini amefutwa kwenye rejista' where id = pl.id;
    end if;
    update public.pledges set parishioner_id = null,
           family_id = per.family_id,
           org_unit_id = case when per.family_id is null then v_jum end
     where id = pl.id;
    n_pl := n_pl + 1;
  end loop;

  update public.envelopes set parishioner_id = null, family_id = coalesce(family_id, per.family_id) where parishioner_id = per.id;
  update public.leadership_assignments set parishioner_id = null,
         status = 'ended', ends_on = case when status = 'active' then greatest(coalesce(starts_on, current_date), current_date) else ends_on end
   where parishioner_id = per.id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, note)
  values (auth.uid(), 'delete_parishioner', 'parishioners', per.id::text, to_jsonb(per) || jsonb_build_object('payments_kept', n_tx, 'pledges_moved', n_pl),
          nullif(btrim(p_reason), ''));
  delete from public.parishioners where id = per.id;
  return jsonb_build_object('payments_kept', n_tx, 'pledges_moved', n_pl);
end $$;

-- source: migration/20261015_27_year_rollover.sql
-- ============================================================================
-- Minga Parish Management System — migration 27: the new year
--   When a new year starts, nobody has to remember to open it first: the first
--   payment dated in the new year opens its financial year (and its monthly
--   periods) by itself. Reports of the new year therefore start empty, while
--   payments for last year (e.g. December zaka paid in January, or last
--   year's Mavuno pledge) are still accepted: they are dated today and keep
--   the month / campaign they are for.
--   Only dates near today open a year (a typing mistake such as 2062 does not).
-- ============================================================================

create or replace function public.ensure_financial_year(p_parish uuid, p_date date)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := public.fin_year_for(p_parish, p_date);
  v_m int;
  v_start date;
begin
  if v_id is not null or p_parish is null or p_date is null then return v_id; end if;
  if p_date < current_date - interval '2 years' or p_date > current_date + interval '1 year' then return null; end if;
  select coalesce(fy_start_month, 1) into v_m from public.parishes where id = p_parish;
  v_start := make_date(extract(year from p_date)::int, v_m, 1);
  if v_start > p_date then v_start := (v_start - interval '1 year')::date; end if;
  -- a year that overlaps one already defined is not created automatically
  if exists (select 1 from public.financial_years where parish_id = p_parish
              and starts_on <= (v_start + interval '1 year - 1 day')::date and ends_on >= v_start) then
    return null;
  end if;
  insert into public.financial_years (parish_id, label, starts_on, ends_on)
  values (p_parish,
          case when v_m = 1 then extract(year from v_start)::text
               else extract(year from v_start)::text || '/' || extract(year from v_start + interval '1 year')::text end,
          v_start, (v_start + interval '1 year - 1 day')::date)
  on conflict (parish_id, label) do nothing
  returning id into v_id;
  if v_id is null then return public.fin_year_for(p_parish, p_date); end if;
  perform public.ensure_periods(v_id);
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), 'open_financial_year', 'financial_years', v_id::text, 'Mwaka umefunguliwa wenyewe na malipo ya kwanza');
  return v_id;
end $$;

-- source: migration/20261015_27_year_rollover.sql
-- every posting function checks the date through this: it now opens the year first
create or replace function public.assert_period_open(p_parish uuid, p_date date)
returns uuid language plpgsql volatile security definer set search_path = public as $$
declare fy public.financial_years;
begin
  perform public.ensure_financial_year(p_parish, p_date);
  select * into fy from public.financial_years
   where parish_id = p_parish and p_date between starts_on and ends_on order by starts_on desc limit 1;
  if fy.id is null then
    raise exception 'Hakuna mwaka wa fedha unaojumuisha tarehe % (No financial year covers %)', p_date, p_date using errcode = 'P0001';
  end if;
  if fy.status = 'closed' then
    raise exception 'Mwaka wa fedha % umefungwa (financial year closed)', fy.label using errcode = 'P0001';
  end if;
  if exists (select 1 from public.accounting_periods
             where financial_year_id = fy.id and p_date between period_start and period_end and is_locked) then
    raise exception 'Kipindi cha % kimefungwa (period locked)', to_char(p_date, 'YYYY-MM') using errcode = 'P0001';
  end if;
  return fy.id;
end $$;

-- source: migration/20261015_28_leader_report.sql
-- ============================================================================
-- Minga Parish Management System — migration 28: contributions of leaders
--   A report for the parish leadership only: every member who holds a title
--   (Katibu, Mwenyekiti, Mhazini… — migration 25) with what they gave in the
--   year: zaka (and in how many months), other contributions they gave
--   themselves, contributions given in their family's name, and what is still
--   owed on this year's pledges.
--   Runs with the caller's rights (RLS): a jumuiya / kigango leader sees the
--   leaders of their own community only; members (no finance.read) see nothing.
-- ============================================================================

create or replace function public.leaders_contributions(p_year int, p_scope uuid default null)
returns table (parishioner_id uuid, full_name text, phone text, titles text, levels text,
               jumuiya_id uuid, kigango_id uuid, family_id uuid, family_name text,
               zaka numeric, zaka_months int, personal numeric, family numeric,
               pledged numeric, outstanding numeric, total numeric)
language sql stable security invoker set search_path = public as $$
  with lead as (
    select p.id, p.full_name, p.phone, p.family_id, p.jumuiya_id,
           string_agg(distinct lp.title_sw, ', ') as titles,
           string_agg(distinct lp.level, ',') as levels
      from public.leadership_assignments la
      join public.leadership_positions lp on lp.id = la.position_id
      join public.parishioners p on p.id = la.parishioner_id
     where la.status = 'active'
       and (p_scope is null or p.jumuiya_id = any (public.units_within(p_scope)) or la.org_unit_id = any (public.units_within(p_scope)))
     group by p.id
  ),
  tx as (
    select t.parishioner_id, t.family_id, t.net_amount, t.period_month, c.kind as cat_kind
      from public.finance_transactions t
      join public.contribution_categories c on c.id = t.category_id
      left join public.campaigns cp on cp.id = t.campaign_id
     where t.status = 'posted' and t.kind = 'income' and c.kind <> 'expense'
       and (case when c.kind = 'zaka' then extract(year from coalesce(t.period_month, t.txn_date))
                 else coalesce(cp.campaign_year, extract(year from t.txn_date)) end) = p_year
       and (t.parishioner_id in (select id from lead) or (t.parishioner_id is null and t.family_id in (select family_id from lead)))
  ),
  per as (
    select l.id,
           coalesce(sum(tx.net_amount) filter (where tx.parishioner_id = l.id and tx.cat_kind = 'zaka'), 0) as zaka,
           count(distinct date_trunc('month', tx.period_month)) filter (where tx.parishioner_id = l.id and tx.cat_kind = 'zaka' and tx.net_amount > 0)::int as zaka_months,
           coalesce(sum(tx.net_amount) filter (where tx.parishioner_id = l.id and tx.cat_kind <> 'zaka'), 0) as personal,
           coalesce(sum(tx.net_amount) filter (where tx.parishioner_id is null and tx.family_id = l.family_id and tx.cat_kind <> 'zaka'), 0) as family
      from lead l left join tx on tx.parishioner_id = l.id or (tx.parishioner_id is null and tx.family_id = l.family_id)
     group by l.id
  ),
  pl as (
    select l.id, coalesce(sum(b.pledged), 0) as pledged, coalesce(sum(b.outstanding), 0) as outstanding
      from lead l
      join public.v_pledge_balances b on b.status = 'active' and b.campaign_year = p_year
       and (b.parishioner_id = l.id or (b.family_id = l.family_id and b.parishioner_id is null))
     group by l.id
  )
  select l.id, l.full_name, l.phone, l.titles, l.levels,
         l.jumuiya_id, public.org_ancestor_of_type(l.jumuiya_id, 'kigango'), l.family_id, f.family_name,
         per.zaka, per.zaka_months, per.personal, per.family,
         coalesce(pl.pledged, 0), coalesce(pl.outstanding, 0),
         per.zaka + per.personal + per.family
    from lead l
    join per on per.id = l.id
    left join pl on pl.id = l.id
    left join public.families f on f.id = l.family_id
   where (select public.has_perm_anywhere('finance.read'))
   order by l.full_name
$$;

-- source: migration/20261015_29_user_admin.sql
-- ============================================================================
-- Minga Parish Management System — migration 29: accounts by phone number
--   * People sign in with their PHONE NUMBER and a password (no e-mail
--     needed). Supabase signs in by e-mail, so an account made for a phone
--     number gets a private sign-in address made from the number:
--       0712 345 678  →  255712345678@simu.parokia.local
--     The login page turns the number typed into the same address, so nobody
--     ever sees it. No SMS is sent, so no SMS provider is needed for this.
--   * The administrator creates accounts here (name, phone, password, role),
--     sets a new password for anyone who forgot theirs, and can switch an
--     existing e-mail account to sign in by phone.
--   Only users.manage (Msimamizi wa Parokia) or the system administrator.
--   Nobody but the system administrator may touch a system administrator's
--   account.
-- ============================================================================

-- '0712 345 678', '+255 712…', '712345678' → '255712345678' (null when not a phone number)
create or replace function public.normalize_phone(p text)
returns text language plpgsql immutable as $$
declare d text := regexp_replace(coalesce(p, ''), '\D', '', 'g');
begin
  if d ~ '^0[67]\d{8}$' then d := '255' || substr(d, 2);
  elsif d ~ '^[67]\d{8}$' then d := '255' || d;
  end if;
  if d !~ '^\d{10,15}$' then return null; end if;
  return d;
end $$;

-- source: migration/20261015_29_user_admin.sql
create or replace function public.phone_login_email(p_phone text)
returns text language sql immutable as $$
  select public.normalize_phone(p_phone) || '@simu.parokia.local'
$$;

-- source: migration/20261015_29_user_admin.sql
-- who may manage this account
create or replace function public.assert_can_manage_user(p_user uuid)
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if not (public.is_platform_admin() or public.has_perm('users.manage', null)) then
    raise exception 'Huna ruhusa ya kusimamia akaunti (permission denied)' using errcode = '42501';
  end if;
  if p_user is not null and not public.is_platform_admin()
     and exists (select 1 from public.profiles where id = p_user and role = 'super_admin') then
    raise exception 'Akaunti ya Msimamizi wa Mfumo inabadilishwa na yeye mwenyewe tu' using errcode = '42501';
  end if;
end $$;

-- source: migration/20261015_29_user_admin.sql
create or replace function public.check_new_password(p_password text)
returns void language plpgsql immutable as $$
begin
  if length(coalesce(p_password, '')) < 6 then
    raise exception 'Nenosiri liwe na herufi/namba 6 au zaidi' using errcode = 'P0001';
  end if;
end $$;

-- source: migration/20261015_29_user_admin.sql
-- create an account. p: full_name, phone, email (optional: then signs in by
-- e-mail instead), password, role_code, org_unit_id, parishioner_id (all optional)
create or replace function public.admin_create_user(p jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  v_name text := nullif(btrim(p->>'full_name'), '');
  v_phone text := public.normalize_phone(p->>'phone');
  v_email text := lower(nullif(btrim(p->>'email'), ''));
  v_login text;
  v_uid uuid := gen_random_uuid();
  v_person uuid := nullif(p->>'parishioner_id', '')::uuid;
begin
  perform public.assert_can_manage_user(null);
  if v_name is null then raise exception 'Andika jina la mtumiaji' using errcode = 'P0001'; end if;
  if nullif(btrim(p->>'phone'), '') is not null and v_phone is null then
    raise exception 'Namba ya simu si sahihi (mf. 0712345678)' using errcode = 'P0001';
  end if;
  if v_phone is null and v_email is null then
    raise exception 'Andika namba ya simu ya mtumiaji' using errcode = 'P0001';
  end if;
  perform public.check_new_password(p->>'password');
  v_login := coalesce(public.phone_login_email(v_phone), v_email);
  if exists (select 1 from auth.users where lower(email) = v_login) then
    raise exception 'Akaunti ya % ipo tayari', coalesce(v_phone, v_email) using errcode = 'P0001';
  end if;
  if v_phone is not null and exists (select 1 from public.profiles where phone = v_phone) then
    raise exception 'Namba % tayari inatumiwa na akaunti nyingine', v_phone using errcode = 'P0001';
  end if;

  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                          confirmation_token, email_change, email_change_token_new, recovery_token)
  values ('00000000-0000-0000-0000-000000000000', v_uid, 'authenticated', 'authenticated', v_login,
          extensions.crypt(p->>'password', extensions.gen_salt('bf')), now(),
          '{"provider":"email","providers":["email"]}'::jsonb,
          jsonb_build_object('full_name', v_name, 'phone', v_phone), now(), now(), '', '', '', '');
  insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (v_uid::text, v_uid, jsonb_build_object('sub', v_uid::text, 'email', v_login, 'email_verified', true),
          'email', now(), now(), now());
  -- the profile row comes from the on_auth_user_created trigger
  update public.profiles set full_name = v_name, phone = v_phone, email = coalesce(v_email, v_login) where id = v_uid;

  if nullif(p->>'role_code', '') is not null then
    insert into public.parish_user_roles (user_id, parish_id, role_code, org_unit_id)
    values (v_uid, public.default_parish_id(), p->>'role_code', nullif(p->>'org_unit_id', '')::uuid);
  end if;
  if v_person is not null then
    perform set_config('minga.approved_link', 'on', true);
    update public.parishioners set profile_id = v_uid where id = v_person and profile_id is null;
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'create_user', 'profiles', v_uid::text,
          jsonb_build_object('full_name', v_name, 'phone', v_phone, 'email', v_email, 'role', p->>'role_code'));
  return jsonb_build_object('id', v_uid, 'login', coalesce(v_phone, v_email));
end $$;

-- source: migration/20261015_29_user_admin.sql
-- a forgotten password: the administrator sets a new one and tells the person
create or replace function public.admin_set_password(p_user uuid, p_password text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public.assert_can_manage_user(p_user);
  perform public.check_new_password(p_password);
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')), updated_at = now()
   where id = p_user;
  if not found then raise exception 'Akaunti haipo' using errcode = 'P0001'; end if;
  insert into public.audit_log (actor_id, action, table_name, row_id) values (auth.uid(), 'reset_password', 'profiles', p_user::text);
  return jsonb_build_object('status', 'ok');
end $$;

-- source: migration/20261015_29_user_admin.sql
-- sign in by this phone number from now on (the e-mail stays on the profile as contact)
create or replace function public.admin_set_login_phone(p_user uuid, p_phone text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_phone text := public.normalize_phone(p_phone);
  v_login text := public.phone_login_email(p_phone);
begin
  perform public.assert_can_manage_user(p_user);
  if v_phone is null then raise exception 'Namba ya simu si sahihi (mf. 0712345678)' using errcode = 'P0001'; end if;
  if exists (select 1 from auth.users where lower(email) = v_login and id <> p_user)
     or exists (select 1 from public.profiles where phone = v_phone and id <> p_user) then
    raise exception 'Namba % tayari inatumiwa na akaunti nyingine', v_phone using errcode = 'P0001';
  end if;
  update auth.users set email = v_login, updated_at = now() where id = p_user;
  if not found then raise exception 'Akaunti haipo' using errcode = 'P0001'; end if;
  update auth.identities set identity_data = coalesce(identity_data, '{}'::jsonb) || jsonb_build_object('email', v_login)
   where user_id = p_user and provider = 'email';
  update public.profiles set phone = v_phone where id = p_user;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'set_login_phone', 'profiles', p_user::text, jsonb_build_object('phone', v_phone));
  return jsonb_build_object('status', 'ok', 'phone', v_phone);
end $$;

-- source: migration/20261015_29_user_admin.sql
-- role / status of a profile: the system administrator, or a function that has checked rights itself
create or replace function public.protect_profile_role_changes()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null
     and coalesce(current_setting('minga.user_admin', true), '') <> 'on'
     and not exists (select 1 from public.profiles where id = auth.uid() and role = 'super_admin' and status = 'active')
     and (new.role is distinct from old.role or new.status is distinct from old.status or new.id is distinct from old.id) then
    raise exception 'Huwezi kubadilisha nafasi au hali ya akaunti' using errcode = '42501';
  end if;
  if coalesce(current_setting('minga.user_admin', true), '') = 'on' and new.role is distinct from old.role then
    raise exception 'Huwezi kubadilisha nafasi ya akaunti' using errcode = '42501';
  end if;
  new.updated_at := now();
  return new;
end $$;

-- source: migration/20261015_29_user_admin.sql
-- suspend / re-activate an account (a suspended account cannot sign in to the system)
create or replace function public.admin_set_user_status(p_user uuid, p_active boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.assert_can_manage_user(p_user);
  if p_user = auth.uid() then raise exception 'Huwezi kusimamisha akaunti yako mwenyewe' using errcode = 'P0001'; end if;
  perform set_config('minga.user_admin', 'on', true);   -- protect_profile_role_changes: rights were checked above
  update public.profiles set status = case when p_active then 'active' else 'inactive' end where id = p_user;
  if not found then raise exception 'Akaunti haipo' using errcode = 'P0001'; end if;
  perform set_config('minga.user_admin', 'off', true);
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), case when p_active then 'activate_user' else 'suspend_user' end, 'profiles', p_user::text, null);
  return jsonb_build_object('status', case when p_active then 'active' else 'inactive' end);
end $$;

-- source: migration/20261015_29_user_admin.sql
-- find an account by phone number or e-mail (for giving a role / linking)
create or replace function public.find_user(p_login text)
returns uuid language sql stable security definer set search_path = public as $$
  select id from public.profiles
   where (public.is_platform_admin() or public.has_perm('users.manage', null))
     and (lower(email) = lower(btrim(p_login))
          or (public.normalize_phone(p_login) is not null and phone = public.normalize_phone(p_login)))
   order by created_at limit 1
$$;

-- source: migration/20261015_29_user_admin.sql
create index if not exists profiles_phone_idx on public.profiles (phone);

-- source: migration/20261015_30_attendance.sql
-- ============================================================================
-- Minga Parish Management System — migration 30: attendance in the jumuiya
--   The jumuiya leader records who came to each gathering (sala ya jumuiya,
--   mkutano…): one session per date, and for every member present / absent /
--   excused (ruhusa). Leaders and parish staff see each member's attendance
--   rate for the year.
--   Recording needs attendance.record in that jumuiya (jumuiya and kigango
--   leaders, parish administrator, karani); reading needs registry.read there.
-- ============================================================================

insert into public.role_permissions (role_code, permission)
select r, 'attendance.record' from unnest(array['parish_admin', 'kigango_leader', 'jumuiya_leader', 'data_entry']) r
on conflict do nothing;

-- source: migration/20261015_30_attendance.sql
create table if not exists public.attendance_sessions (
  id           uuid primary key default gen_random_uuid(),
  parish_id    uuid not null references public.parishes(id),
  org_unit_id  uuid not null references public.org_units(id),
  held_on      date not null,
  title        text not null default 'Sala ya jumuiya',
  notes        text,
  created_by   uuid,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (org_unit_id, held_on, title)
);

-- source: migration/20261015_30_attendance.sql
create index if not exists attendance_sessions_unit_idx on public.attendance_sessions (org_unit_id, held_on desc);

-- source: migration/20261015_30_attendance.sql
create table if not exists public.attendance_marks (
  session_id      uuid not null references public.attendance_sessions(id) on delete cascade,
  parishioner_id  uuid not null references public.parishioners(id) on delete cascade,
  status          text not null check (status in ('present', 'absent', 'excused')),
  primary key (session_id, parishioner_id)
);

-- source: migration/20261015_30_attendance.sql
create index if not exists attendance_marks_person_idx on public.attendance_marks (parishioner_id);

-- source: migration/20261015_30_attendance.sql
-- writes only through save_attendance / delete_attendance

-- p: id (to edit), org_unit_id, held_on, title, notes, marks: [{parishioner_id, status}]
create or replace function public.save_attendance(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := nullif(p->>'id', '')::uuid;
  v_unit uuid := nullif(p->>'org_unit_id', '')::uuid;
  v_date date := coalesce(nullif(p->>'held_on', '')::date, current_date);
  v_title text := coalesce(nullif(btrim(p->>'title'), ''), 'Sala ya jumuiya');
  m jsonb;
  n int := 0;
begin
  if v_id is not null then
    select org_unit_id into v_unit from public.attendance_sessions where id = v_id;
    if not found then raise exception 'Mahudhurio hayo hayapo' using errcode = 'P0001'; end if;
  end if;
  if v_unit is null or not exists (select 1 from public.org_units where id = v_unit and unit_type = 'jumuiya') then
    raise exception 'Chagua jumuiya' using errcode = 'P0001';
  end if;
  if not public.has_perm('attendance.record', v_unit) then
    raise exception 'Ni kiongozi wa jumuiya hii anayeweza kujaza mahudhurio (permission denied)' using errcode = '42501';
  end if;
  if v_date > current_date then raise exception 'Tarehe ya mahudhurio haiwezi kuwa ya baadaye' using errcode = 'P0001'; end if;

  if v_id is null then
    insert into public.attendance_sessions (parish_id, org_unit_id, held_on, title, notes, created_by)
    values (public.default_parish_id(), v_unit, v_date, v_title, nullif(btrim(p->>'notes'), ''), auth.uid())
    on conflict (org_unit_id, held_on, title) do update set notes = excluded.notes, updated_at = now()
    returning id into v_id;
  else
    update public.attendance_sessions set held_on = v_date, title = v_title, notes = nullif(btrim(p->>'notes'), ''), updated_at = now()
     where id = v_id;
  end if;

  delete from public.attendance_marks where session_id = v_id;
  for m in select * from jsonb_array_elements(coalesce(p->'marks', '[]'::jsonb)) loop
    if not exists (select 1 from public.parishioners where id = (m->>'parishioner_id')::uuid and jumuiya_id = v_unit) then
      raise exception 'Muumini si wa jumuiya hii' using errcode = 'P0001';
    end if;
    insert into public.attendance_marks (session_id, parishioner_id, status)
    values (v_id, (m->>'parishioner_id')::uuid, coalesce(nullif(m->>'status', ''), 'present'))
    on conflict (session_id, parishioner_id) do update set status = excluded.status;
    n := n + 1;
  end loop;
  return jsonb_build_object('id', v_id, 'marks', n);
end $$;

-- source: migration/20261015_30_attendance.sql
create or replace function public.delete_attendance(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_unit uuid;
begin
  select org_unit_id into v_unit from public.attendance_sessions where id = p_id;
  if v_unit is null then raise exception 'Mahudhurio hayo hayapo' using errcode = 'P0001'; end if;
  if not public.has_perm('attendance.record', v_unit) then
    raise exception 'Huna ruhusa (permission denied)' using errcode = '42501';
  end if;
  delete from public.attendance_sessions where id = p_id;
  return jsonb_build_object('status', 'deleted');
end $$;

-- source: migration/20261015_30_attendance.sql
-- each member of a jumuiya with their attendance in a year (caller's rights)
-- The returned columns were extended later; dropping first keeps the original
-- migration safe when the generated setup script is rerun from the beginning.
drop function if exists public.attendance_summary(uuid, int);

-- source: migration/20261015_30_attendance.sql
create function public.attendance_summary(p_unit uuid, p_year int)
returns table (parishioner_id uuid, full_name text, family_id uuid, sessions int, present int, excused int, absent int, rate numeric)
language sql stable security invoker set search_path = public as $$
  with s as (
    select id from public.attendance_sessions
     where org_unit_id = p_unit and extract(year from held_on) = p_year
  )
  select p.id, p.full_name, p.family_id,
         (select count(*) from s)::int,
         count(*) filter (where m.status = 'present')::int,
         count(*) filter (where m.status = 'excused')::int,
         ((select count(*) from s) - count(*) filter (where m.status in ('present', 'excused')))::int,
         case when (select count(*) from s) = 0 then null
              else round(100.0 * count(*) filter (where m.status = 'present') / (select count(*) from s), 0) end
    from public.parishioners p
    left join public.attendance_marks m on m.parishioner_id = p.id and m.session_id in (select id from s)
   where p.jumuiya_id = p_unit and p.membership_status = 'active'
   group by p.id
   order by p.full_name
$$;

-- source: migration/20261015_31_announcements_sms.sql
-- ============================================================================
-- Minga Parish Management System — migration 31: announcements and bulk SMS
--   * Matangazo: a notice shown on the users' first page, to everyone or to
--     some of them (staff, leaders, members, or the people of chosen vigango /
--     jumuiya), from a start date to an end date.
--   * SMS kwa wingi: a message to the phone numbers in the register — every
--     member with a phone, zaka payers only, leaders only, or the people of
--     chosen vigango / jumuiya. The list of numbers is fixed when the message
--     is created (so it can be checked and downloaded). Sending goes through
--     the SMS provider configured on the server (api/sms.js); until one is
--     configured the list can be downloaded and sent from a phone.
--   Needs comms.send (Msimamizi wa Parokia, Paroko).
-- ============================================================================

insert into public.role_permissions (role_code, permission)
select r, 'comms.send' from unnest(array['parish_admin', 'parish_priest']) r
on conflict do nothing;

-- source: migration/20261015_31_announcements_sms.sql
create table if not exists public.parish_announcements (
  id          uuid primary key default gen_random_uuid(),
  parish_id   uuid not null references public.parishes(id),
  title       text not null,
  body        text not null,
  audience    text not null default 'all' check (audience in ('all', 'staff', 'leaders', 'members', 'units')),
  unit_ids    uuid[] not null default '{}',
  starts_on   date not null default current_date,
  ends_on     date,
  is_active   boolean not null default true,
  created_by  uuid,
  created_at  timestamptz not null default now(),
  check (ends_on is null or ends_on >= starts_on),
  check (audience <> 'units' or cardinality(unit_ids) > 0)
);

-- source: migration/20261015_31_announcements_sms.sql
drop trigger if exists parish_announcements_audit on public.parish_announcements;

-- source: migration/20261015_31_announcements_sms.sql
create trigger parish_announcements_audit after insert or update or delete on public.parish_announcements for each row execute function public.audit_row();

-- source: migration/20261015_31_announcements_sms.sql
-- the notices the signed-in user should see today
create or replace function public.my_announcements()
returns setof public.parish_announcements language sql stable security definer set search_path = public as $$
  with me as (
    select public.is_platform_admin() as admin,
           exists (select 1 from public.parish_user_roles ur join public.role_permissions rp on rp.role_code = ur.role_code
                    where ur.user_id = auth.uid()) as staff,
           exists (select 1 from public.parish_user_roles ur where ur.user_id = auth.uid() and ur.role_code in ('kigango_leader', 'jumuiya_leader'))
             or exists (select 1 from public.leadership_assignments la where la.status = 'active' and la.parishioner_id = public.my_parishioner_id()) as leader,
           public.my_parishioner_id() as person,
           array(select ur.org_unit_id from public.parish_user_roles ur where ur.user_id = auth.uid() and ur.org_unit_id is not null)
             || array(select p.jumuiya_id from public.parishioners p where p.profile_id = auth.uid() and p.jumuiya_id is not null) as units
  )
  select a.* from public.parish_announcements a, me
   where a.is_active and a.starts_on <= current_date and (a.ends_on is null or a.ends_on >= current_date)
     and (me.admin or a.audience = 'all'
          or (a.audience = 'staff' and me.staff)
          or (a.audience = 'leaders' and me.leader)
          or (a.audience = 'members' and me.person is not null)
          or (a.audience = 'units' and exists (select 1 from unnest(me.units) u, unnest(a.unit_ids) t where public.org_is_within(u, t) or public.org_is_within(t, u))))
   order by a.starts_on desc, a.created_at desc
   limit 10
$$;

-- source: migration/20261015_31_announcements_sms.sql
-- ---------------------------------------------------------------------------
-- SMS
-- ---------------------------------------------------------------------------
create table if not exists public.sms_messages (
  id           uuid primary key default gen_random_uuid(),
  parish_id    uuid not null references public.parishes(id),
  body         text not null check (length(body) between 1 and 918),
  audience     text not null check (audience in ('all', 'zaka_payers', 'leaders', 'units')),
  unit_ids     uuid[] not null default '{}',
  zaka_only    boolean not null default false,
  recipients   int not null default 0,
  status       text not null default 'draft' check (status in ('draft', 'sending', 'sent', 'failed')),
  provider     text,
  result       jsonb,
  created_by   uuid,
  created_at   timestamptz not null default now(),
  claimed_at   timestamptz,
  sent_at      timestamptz
);

-- source: migration/20261015_31_announcements_sms.sql
create table if not exists public.sms_recipients (
  message_id      uuid not null references public.sms_messages(id) on delete cascade,
  phone           text not null,
  parishioner_id  uuid references public.parishioners(id) on delete set null,
  full_name       text,
  primary key (message_id, phone)
);

-- source: migration/20261015_31_announcements_sms.sql
-- the register people an SMS would go to (one row per phone number)
create or replace function public.sms_audience(p_audience text, p_units uuid[], p_zaka_only boolean)
returns table (phone text, parishioner_id uuid, full_name text)
language sql stable security definer set search_path = public as $$
  select distinct on (public.normalize_phone(p.phone)) public.normalize_phone(p.phone), p.id, p.full_name
    from public.parishioners p
   where p.membership_status = 'active'
     and public.normalize_phone(p.phone) is not null
     and (p_audience <> 'zaka_payers' or p.is_zaka_payer)
     and (not coalesce(p_zaka_only, false) or p.is_zaka_payer)
     and (p_audience <> 'leaders' or exists (select 1 from public.leadership_assignments la where la.parishioner_id = p.id and la.status = 'active'))
     and (p_audience <> 'units' or exists (select 1 from unnest(coalesce(p_units, '{}')) u where public.org_is_within(p.jumuiya_id, u)))
   order by public.normalize_phone(p.phone), p.is_zaka_payer desc, p.created_at
$$;

-- source: migration/20261015_31_announcements_sms.sql
-- how many numbers a message would reach (before creating it)
create or replace function public.sms_preview(p jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_units uuid[];
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  select coalesce(array_agg(x::uuid), '{}') into v_units from jsonb_array_elements_text(coalesce(p->'unit_ids', '[]'::jsonb)) x;
  return jsonb_build_object('recipients', (select count(*) from public.sms_audience(p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false))),
                            'without_phone', (select count(*) from public.parishioners where membership_status = 'active' and public.normalize_phone(phone) is null));
end $$;

-- source: migration/20261015_31_announcements_sms.sql
-- create the message with its fixed list of numbers. p: body, audience, unit_ids, zaka_only
create or replace function public.sms_create(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_units uuid[];
  v_id uuid;
  n int;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  if coalesce(btrim(p->>'body'), '') = '' then raise exception 'Andika ujumbe' using errcode = 'P0001'; end if;
  select coalesce(array_agg(x::uuid), '{}') into v_units from jsonb_array_elements_text(coalesce(p->'unit_ids', '[]'::jsonb)) x;
  if p->>'audience' = 'units' and cardinality(v_units) = 0 then raise exception 'Chagua kigango au jumuiya' using errcode = 'P0001'; end if;
  insert into public.sms_messages (parish_id, body, audience, unit_ids, zaka_only, created_by)
  values (public.default_parish_id(), btrim(p->>'body'), p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false), auth.uid())
  returning id into v_id;
  insert into public.sms_recipients (message_id, phone, parishioner_id, full_name)
  select v_id, a.phone, a.parishioner_id, a.full_name from public.sms_audience(p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false)) a;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'Hakuna muumini mwenye namba ya simu kwenye kundi ulilochagua' using errcode = 'P0001'; end if;
  update public.sms_messages set recipients = n where id = v_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, note) values (auth.uid(), 'sms_create', 'sms_messages', v_id::text, n || ' namba');
  return jsonb_build_object('id', v_id, 'recipients', n);
end $$;

-- source: migration/20261015_31_announcements_sms.sql
-- used by the server (api/sms.js, with the sender's own sign-in): the message and its
-- numbers, claimed for sending so that two clicks never send it twice
create or replace function public.sms_claim(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m public.sms_messages;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  select * into m from public.sms_messages where id = p_id for update;
  if m.id is null then raise exception 'Ujumbe haupo' using errcode = 'P0001'; end if;
  if m.status = 'sent' then raise exception 'Ujumbe huu umeshatumwa' using errcode = 'P0001'; end if;
  -- a send that never finished (server stopped) may be tried again after 15 minutes
  if m.status = 'sending' and m.claimed_at > now() - interval '15 minutes' then
    raise exception 'Ujumbe huu unatumwa sasa hivi — subiri' using errcode = 'P0001';
  end if;
  update public.sms_messages set status = 'sending', claimed_at = now() where id = m.id;
  return jsonb_build_object('id', m.id, 'body', m.body,
                            'phones', (select coalesce(jsonb_agg(phone order by phone), '[]'::jsonb) from public.sms_recipients where message_id = m.id));
end $$;

-- source: migration/20261015_31_announcements_sms.sql
create or replace function public.sms_finish(p_id uuid, p_ok boolean, p_provider text, p_result jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa (permission denied)' using errcode = '42501'; end if;
  update public.sms_messages set status = case when p_ok then 'sent' else 'failed' end, provider = p_provider, result = p_result,
         sent_at = case when p_ok then now() end
   where id = p_id and status = 'sending';
  if not found then raise exception 'Ujumbe haukuwa unatumwa' using errcode = 'P0001'; end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), case when p_ok then 'sms_sent' else 'sms_failed' end, 'sms_messages', p_id::text, p_provider);
  return jsonb_build_object('status', case when p_ok then 'sent' else 'failed' end);
end $$;

-- source: migration/20261015_31_announcements_sms.sql
-- a message not sent (or sent from a phone instead) can be removed
create or replace function public.sms_delete(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa (permission denied)' using errcode = '42501'; end if;
  delete from public.sms_messages where id = p_id and status in ('draft', 'failed');
  if not found then raise exception 'Ujumbe uliokwisha tumwa haufutwi' using errcode = 'P0001'; end if;
  return jsonb_build_object('status', 'deleted');
end $$;

-- source: migration/20261015_32_audit_fixes.sql
-- ============================================================================
-- Minga Parish Management System — migration 32: fixes from the system audit (2026-11-10)
--   1. A suspended account (profiles.status <> 'active') loses every parish right
--      in the database itself. Before this, only the browser signed it out: the
--      same login could still read and post through the API until its token ran out.
--   2. Removing a member from the register needs a reason (the screen asked for
--      one, the database did not).
--   Re-runnable; changes no data.
-- ============================================================================

-- 1. rights only for active accounts
create or replace function public.has_perm(p_perm text, p_org uuid default null)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_platform_admin() or exists (
    select 1
    from public.parish_user_roles ur
    join public.role_permissions rp on rp.role_code = ur.role_code
    join public.profiles pr on pr.id = ur.user_id and coalesce(pr.status, 'active') = 'active'
    where ur.user_id = auth.uid()
      and rp.permission = p_perm
      and (case when ur.org_unit_id is null then true
                when p_org is null then false
                else public.org_is_within(p_org, ur.org_unit_id) end)
  )
$$;

-- source: migration/20261015_32_audit_fixes.sql
create or replace function public.has_perm_anywhere(p_perm text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_platform_admin() or exists (
    select 1 from public.parish_user_roles ur
    join public.role_permissions rp on rp.role_code = ur.role_code
    join public.profiles pr on pr.id = ur.user_id and coalesce(pr.status, 'active') = 'active'
    where ur.user_id = auth.uid() and rp.permission = p_perm)
$$;

-- source: migration/20261015_32_audit_fixes.sql
-- 2. removing a member: a reason is required (same function as migration 26 otherwise)
create or replace function public.delete_parishioner(p_parishioner uuid, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  per public.parishioners;
  pl record;
  v_jum uuid;
  n_tx int := 0; n_pl int := 0;
begin
  select * into per from public.parishioners where id = p_parishioner;
  if per.id is null then raise exception 'Muumini hayupo' using errcode = 'P0001'; end if;
  v_jum := coalesce(per.jumuiya_id, (select jumuiya_id from public.families where id = per.family_id));
  if not public.has_perm('registry.write', v_jum) then
    raise exception 'Huna ruhusa ya kumfuta muumini huyu (permission denied)' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_reason, ''))) < 3 then
    raise exception 'Sababu ya kumfuta muumini inahitajika (reason required)' using errcode = 'P0001';
  end if;

  perform set_config('minga.reattribute', 'on', true);
  update public.finance_transactions
     set payer_name = coalesce(nullif(btrim(payer_name), ''), per.full_name),
         family_id = coalesce(family_id, per.family_id),
         parishioner_id = null
   where parishioner_id = per.id;
  get diagnostics n_tx = row_count;
  perform set_config('minga.reattribute', 'off', true);

  for pl in select * from public.pledges where parishioner_id = per.id loop
    -- an active pledge whose new owner already has one for the campaign is closed
    if pl.status = 'active' and exists (
         select 1 from public.pledges x where x.campaign_id = pl.campaign_id and x.status = 'active' and x.id <> pl.id
           and coalesce(x.parishioner_id, x.family_id, x.org_unit_id) = coalesce(per.family_id, v_jum)) then
      update public.pledges set status = 'cancelled', status_reason = 'Muumini amefutwa kwenye rejista' where id = pl.id;
    end if;
    update public.pledges set parishioner_id = null,
           family_id = per.family_id,
           org_unit_id = case when per.family_id is null then v_jum end
     where id = pl.id;
    n_pl := n_pl + 1;
  end loop;

  update public.envelopes set parishioner_id = null, family_id = coalesce(family_id, per.family_id) where parishioner_id = per.id;
  update public.leadership_assignments set parishioner_id = null,
         status = 'ended', ends_on = case when status = 'active' then greatest(coalesce(starts_on, current_date), current_date) else ends_on end
   where parishioner_id = per.id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, note)
  values (auth.uid(), 'delete_parishioner', 'parishioners', per.id::text, to_jsonb(per) || jsonb_build_object('payments_kept', n_tx, 'pledges_moved', n_pl),
          btrim(p_reason));
  delete from public.parishioners where id = per.id;
  return jsonb_build_object('payments_kept', n_tx, 'pledges_moved', n_pl);
end $$;

-- source: migration/20261015_33_maboresho.sql
-- ============================================================================
-- Minga Parish Management System — migration 33: maboresho (2026-11-10)
--   1. Kufuta muumini = kumwondoa kwenye rejista (soft delete). Rekodi yake inabaki
--      (membership_status = 'removed', lini, sababu, nani), malipo yanabaki yameunganishwa
--      naye, mahudhurio na historia ya vyeo vinabaki. Akaunti yake inatenganishwa,
--      vyeo vinamalizwa, ahadi zinazoendelea zinahamia familia (kama zamani).
--   2. SMS kwa "waliolipa zaka" (malipo halisi ya mwaka / mwezi) na "hawajalipa zaka".
--   3. Ripoti ya viongozi: kichujio cha cheo, na vyeo vilivyoisha ndani ya mwaka.
--   4. SMS iliyokwama kwenye "Inatumwa…": msimamizi anaiweka "Imetumwa" au "Imeshindikana".
--   Re-runnable; haibadilishi data iliyopo (isipokuwa safu mpya tupu).
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. soft delete
-- ---------------------------------------------------------------------------
alter table public.parishioners drop constraint if exists parishioners_membership_status_check;

-- source: migration/20261015_33_maboresho.sql
alter table public.parishioners add constraint parishioners_membership_status_check
  check (membership_status in ('active', 'inactive', 'moved', 'deceased', 'removed'));

-- source: migration/20261015_33_maboresho.sql
alter table public.parishioners add column if not exists removed_on date;

-- source: migration/20261015_33_maboresho.sql
alter table public.parishioners add column if not exists removed_reason text;

-- source: migration/20261015_33_maboresho.sql
alter table public.parishioners add column if not exists removed_by uuid;

-- source: migration/20261015_33_maboresho.sql
create or replace function public.delete_parishioner(p_parishioner uuid, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  per public.parishioners;
  pl record;
  v_jum uuid;
  n_tx int := 0; n_pl int := 0;
begin
  select * into per from public.parishioners where id = p_parishioner for update;
  if per.id is null then raise exception 'Muumini hayupo' using errcode = 'P0001'; end if;
  v_jum := coalesce(per.jumuiya_id, (select jumuiya_id from public.families where id = per.family_id));
  if not public.has_perm('registry.write', v_jum) then
    raise exception 'Huna ruhusa ya kumfuta muumini huyu (permission denied)' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_reason, ''))) < 3 then
    raise exception 'Sababu ya kumfuta muumini inahitajika (reason required)' using errcode = 'P0001';
  end if;
  if per.membership_status = 'removed' then
    raise exception 'Muumini huyu ameshaondolewa kwenye rejista' using errcode = 'P0001';
  end if;

  -- payments stay linked to the person (history); only counted here
  select count(*) into n_tx from public.finance_transactions where parishioner_id = per.id;

  -- open pledges are carried by the family (or the jumuiya when there is no family)
  for pl in select * from public.pledges where parishioner_id = per.id and status = 'active' loop
    if exists (
         select 1 from public.pledges x where x.campaign_id = pl.campaign_id and x.status = 'active' and x.id <> pl.id
           and coalesce(x.parishioner_id, x.family_id, x.org_unit_id) = coalesce(per.family_id, v_jum)) then
      update public.pledges set status = 'cancelled', status_reason = 'Muumini ameondolewa kwenye rejista' where id = pl.id;
    else
      update public.pledges set parishioner_id = null,
             family_id = per.family_id,
             org_unit_id = case when per.family_id is null then v_jum end
       where id = pl.id;
    end if;
    n_pl := n_pl + 1;
  end loop;

  update public.envelopes set parishioner_id = null, family_id = coalesce(family_id, per.family_id) where parishioner_id = per.id;
  -- titles end; the person stays on them so the history shows who held them
  update public.leadership_assignments set status = 'ended',
         ends_on = greatest(coalesce(starts_on, current_date), current_date)
   where parishioner_id = per.id and status = 'active';

  update public.parishioners
     set membership_status = 'removed', removed_on = current_date, removed_reason = btrim(p_reason),
         removed_by = auth.uid(), profile_id = null
   where id = per.id;

  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, note)
  values (auth.uid(), 'delete_parishioner', 'parishioners', per.id::text, to_jsonb(per) || jsonb_build_object('payments_kept', n_tx, 'pledges_moved', n_pl),
          btrim(p_reason));
  return jsonb_build_object('payments_kept', n_tx, 'pledges_moved', n_pl, 'status', 'removed');
end $$;

-- source: migration/20261015_33_maboresho.sql
-- bringing a removed member back clears the removal note (the audit log keeps it)
create or replace function public.parishioner_clear_removed()
returns trigger language plpgsql as $$
begin
  if old.membership_status = 'removed' and new.membership_status <> 'removed' then
    new.removed_on := null; new.removed_reason := null; new.removed_by := null;
  end if;
  return new;
end $$;

-- source: migration/20261015_33_maboresho.sql
drop trigger if exists parishioner_clear_removed on public.parishioners;

-- source: migration/20261015_33_maboresho.sql
create trigger parishioner_clear_removed before update of membership_status on public.parishioners
  for each row execute function public.parishioner_clear_removed();

-- source: migration/20261015_33_maboresho.sql
-- ---------------------------------------------------------------------------
-- 2. SMS: who actually paid zaka (or not) in a year / month
-- ---------------------------------------------------------------------------
alter table public.sms_messages drop constraint if exists sms_messages_audience_check;

-- source: migration/20261015_33_maboresho.sql
alter table public.sms_messages add constraint sms_messages_audience_check
  check (audience in ('all', 'zaka_payers', 'zaka_paid', 'zaka_unpaid', 'leaders', 'units'));

-- source: migration/20261015_33_maboresho.sql
alter table public.sms_messages add column if not exists zaka_year int;

-- source: migration/20261015_33_maboresho.sql
alter table public.sms_messages add column if not exists zaka_month int check (zaka_month between 1 and 12);

-- source: migration/20261015_33_maboresho.sql
-- zaka paid by the person, or by their family in the family's name
create or replace function public.zaka_paid_in(p_person uuid, p_family uuid, p_year int, p_month int default null)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(sum(t.net_amount), 0) > 0
    from public.finance_transactions t
    join public.contribution_categories c on c.id = t.category_id and c.kind = 'zaka'
   where t.status = 'posted'
     and (t.parishioner_id = p_person or (t.parishioner_id is null and p_family is not null and t.family_id = p_family))
     and extract(year from coalesce(t.period_month, t.txn_date)) = p_year
     and (p_month is null or extract(month from coalesce(t.period_month, t.txn_date)) = p_month)
$$;

-- source: migration/20261015_33_maboresho.sql
drop function if exists public.sms_audience(text, uuid[], boolean);

-- source: migration/20261015_33_maboresho.sql
create or replace function public.sms_audience(p_audience text, p_units uuid[], p_zaka_only boolean,
                                               p_year int default null, p_month int default null)
returns table (phone text, parishioner_id uuid, full_name text)
language sql stable security definer set search_path = public as $$
  select distinct on (public.normalize_phone(p.phone)) public.normalize_phone(p.phone), p.id, p.full_name
    from public.parishioners p
   where p.membership_status = 'active'
     and public.normalize_phone(p.phone) is not null
     and (p_audience <> 'zaka_payers' or p.is_zaka_payer)
     and (not coalesce(p_zaka_only, false) or p.is_zaka_payer)
     and (p_audience <> 'zaka_paid'
          or public.zaka_paid_in(p.id, p.family_id, coalesce(p_year, extract(year from current_date)::int), p_month))
     and (p_audience <> 'zaka_unpaid'
          or (p.is_zaka_payer and not public.zaka_paid_in(p.id, p.family_id, coalesce(p_year, extract(year from current_date)::int), p_month)))
     and (p_audience <> 'leaders' or exists (select 1 from public.leadership_assignments la where la.parishioner_id = p.id and la.status = 'active'))
     and (p_audience <> 'units' or exists (select 1 from unnest(coalesce(p_units, '{}')) u where public.org_is_within(p.jumuiya_id, u)))
   order by public.normalize_phone(p.phone), p.is_zaka_payer desc, p.created_at
$$;

-- source: migration/20261015_33_maboresho.sql
create or replace function public.sms_preview(p jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_units uuid[];
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  select coalesce(array_agg(x::uuid), '{}') into v_units from jsonb_array_elements_text(coalesce(p->'unit_ids', '[]'::jsonb)) x;
  return jsonb_build_object('recipients', (select count(*) from public.sms_audience(p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false),
                                                                                    nullif(p->>'zaka_year', '')::int, nullif(p->>'zaka_month', '')::int)),
                            'without_phone', (select count(*) from public.parishioners where membership_status = 'active' and public.normalize_phone(phone) is null));
end $$;

-- source: migration/20261015_33_maboresho.sql
-- p: body, audience, unit_ids, zaka_only, zaka_year, zaka_month
create or replace function public.sms_create(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_units uuid[];
  v_year int := nullif(p->>'zaka_year', '')::int;
  v_month int := nullif(p->>'zaka_month', '')::int;
  v_id uuid;
  n int;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  if coalesce(btrim(p->>'body'), '') = '' then raise exception 'Andika ujumbe' using errcode = 'P0001'; end if;
  select coalesce(array_agg(x::uuid), '{}') into v_units from jsonb_array_elements_text(coalesce(p->'unit_ids', '[]'::jsonb)) x;
  if p->>'audience' = 'units' and cardinality(v_units) = 0 then raise exception 'Chagua kigango au jumuiya' using errcode = 'P0001'; end if;
  if p->>'audience' in ('zaka_paid', 'zaka_unpaid') then v_year := coalesce(v_year, extract(year from current_date)::int);
  else v_year := null; v_month := null; end if;
  insert into public.sms_messages (parish_id, body, audience, unit_ids, zaka_only, zaka_year, zaka_month, created_by)
  values (public.default_parish_id(), btrim(p->>'body'), p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false), v_year, v_month, auth.uid())
  returning id into v_id;
  insert into public.sms_recipients (message_id, phone, parishioner_id, full_name)
  select v_id, a.phone, a.parishioner_id, a.full_name
    from public.sms_audience(p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false), v_year, v_month) a;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'Hakuna muumini mwenye namba ya simu kwenye kundi ulilochagua' using errcode = 'P0001'; end if;
  update public.sms_messages set recipients = n where id = v_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, note) values (auth.uid(), 'sms_create', 'sms_messages', v_id::text, n || ' namba');
  return jsonb_build_object('id', v_id, 'recipients', n);
end $$;

-- source: migration/20261015_33_maboresho.sql
-- ---------------------------------------------------------------------------
-- 4. a message stuck on "sending": the sender checks with the provider, then says what happened
-- ---------------------------------------------------------------------------
create or replace function public.sms_resolve(p_id uuid, p_sent boolean, p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa (permission denied)' using errcode = '42501'; end if;
  update public.sms_messages
     set status = case when p_sent then 'sent' else 'failed' end,
         sent_at = case when p_sent then coalesce(sent_at, now()) end,
         result = coalesce(result, '{}'::jsonb) || jsonb_build_object('resolved_by', auth.uid(), 'resolved_at', now(), 'manual', true,
                                                                      'note', nullif(btrim(coalesce(p_note, '')), ''))
   where id = p_id and status = 'sending';
  if not found then raise exception 'Ujumbe huu haujakwama kwenye "Inatumwa"' using errcode = 'P0001'; end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), case when p_sent then 'sms_resolved_sent' else 'sms_resolved_failed' end, 'sms_messages', p_id::text, nullif(btrim(coalesce(p_note, '')), ''));
  return jsonb_build_object('status', case when p_sent then 'sent' else 'failed' end);
end $$;

-- source: migration/20261015_33_maboresho.sql
-- ---------------------------------------------------------------------------
-- 3. leaders report: one title, and titles that ended during the year
-- ---------------------------------------------------------------------------
drop function if exists public.leaders_contributions(int, uuid);

-- source: migration/20261015_33_maboresho.sql
create or replace function public.leaders_contributions(p_year int, p_scope uuid default null,
                                                        p_position uuid default null, p_include_ended boolean default true)
returns table (parishioner_id uuid, full_name text, phone text, titles text, ended_titles text, levels text,
               jumuiya_id uuid, kigango_id uuid, family_id uuid, family_name text,
               zaka numeric, zaka_months int, personal numeric, family numeric,
               pledged numeric, outstanding numeric, total numeric)
language sql stable security invoker set search_path = public as $$
  with asg as (
    select la.parishioner_id, la.org_unit_id, la.ends_on, lp.title_sw, lp.level, (la.status = 'active') as is_current
      from public.leadership_assignments la
      join public.leadership_positions lp on lp.id = la.position_id
     where la.parishioner_id is not null
       and (la.status = 'active'
            or (p_include_ended and la.status = 'ended'
                and coalesce(la.ends_on, current_date) >= make_date(p_year, 1, 1)
                and coalesce(la.starts_on, la.created_at::date) <= make_date(p_year, 12, 31)))
       and (p_position is null or la.position_id = p_position)
  ),
  lead as (
    select p.id, p.full_name, p.phone, p.family_id, p.jumuiya_id,
           string_agg(distinct a.title_sw, ', ') filter (where a.is_current) as titles,
           string_agg(distinct a.title_sw || ' (hadi ' || coalesce(to_char(a.ends_on, 'DD/MM/YYYY'), '?') || ')', ', ') filter (where not a.is_current) as ended_titles,
           string_agg(distinct a.level, ',') as levels
      from asg a
      join public.parishioners p on p.id = a.parishioner_id
     where (p_scope is null or p.jumuiya_id = any (public.units_within(p_scope)) or a.org_unit_id = any (public.units_within(p_scope)))
     group by p.id
  ),
  tx as (
    select t.parishioner_id, t.family_id, t.net_amount, t.period_month, c.kind as cat_kind
      from public.finance_transactions t
      join public.contribution_categories c on c.id = t.category_id
      left join public.campaigns cp on cp.id = t.campaign_id
     where t.status = 'posted' and t.kind = 'income' and c.kind <> 'expense'
       and (case when c.kind = 'zaka' then extract(year from coalesce(t.period_month, t.txn_date))
                 else coalesce(cp.campaign_year, extract(year from t.txn_date)) end) = p_year
       and (t.parishioner_id in (select id from lead) or (t.parishioner_id is null and t.family_id in (select family_id from lead)))
  ),
  per as (
    select l.id,
           coalesce(sum(tx.net_amount) filter (where tx.parishioner_id = l.id and tx.cat_kind = 'zaka'), 0) as zaka,
           count(distinct date_trunc('month', tx.period_month)) filter (where tx.parishioner_id = l.id and tx.cat_kind = 'zaka' and tx.net_amount > 0)::int as zaka_months,
           coalesce(sum(tx.net_amount) filter (where tx.parishioner_id = l.id and tx.cat_kind <> 'zaka'), 0) as personal,
           coalesce(sum(tx.net_amount) filter (where tx.parishioner_id is null and tx.family_id = l.family_id and tx.cat_kind <> 'zaka'), 0) as family
      from lead l left join tx on tx.parishioner_id = l.id or (tx.parishioner_id is null and tx.family_id = l.family_id)
     group by l.id
  ),
  pl as (
    select l.id, coalesce(sum(b.pledged), 0) as pledged, coalesce(sum(b.outstanding), 0) as outstanding
      from lead l
      join public.v_pledge_balances b on b.status = 'active' and b.campaign_year = p_year
       and (b.parishioner_id = l.id or (b.family_id = l.family_id and b.parishioner_id is null))
     group by l.id
  )
  select l.id, l.full_name, l.phone, l.titles, l.ended_titles, l.levels,
         l.jumuiya_id, public.org_ancestor_of_type(l.jumuiya_id, 'kigango'), l.family_id, f.family_name,
         per.zaka, per.zaka_months, per.personal, per.family,
         coalesce(pl.pledged, 0), coalesce(pl.outstanding, 0),
         per.zaka + per.personal + per.family
    from lead l
    join per on per.id = l.id
    left join pl on pl.id = l.id
    left join public.families f on f.id = l.family_id
   where (select public.has_perm_anywhere('finance.read'))
   order by l.full_name
$$;

-- source: migration/20261015_33_maboresho.sql
-- ---------------------------------------------------------------------------
-- 5. ledger_drill (migration 24) with two more filters, so every total of the
--    leaders report opens exactly the payments behind it:
--      gyear        zaka by the month it is for, other giving by campaign year (else payment year)
--      family_only  payments in the family's name only (no member named)
-- ---------------------------------------------------------------------------
create or replace function public.ledger_drill(p jsonb)
returns jsonb language sql stable set search_path = public as $$
  with f as (
    select nullif(p->>'unit', '')::uuid as unit, nullif(p->>'unit_self', '')::uuid as unit_self,
           nullif(p->>'family', '')::uuid as family, nullif(p->>'parishioner', '')::uuid as parishioner,
           case when jsonb_typeof(p->'kinds') = 'array' then array(select jsonb_array_elements_text(p->'kinds')) end as kinds,
           case when jsonb_typeof(p->'not_kinds') = 'array' then array(select jsonb_array_elements_text(p->'not_kinds')) end as not_kinds,
           nullif(p->>'category', '')::uuid as category, nullif(p->>'campaign', '')::uuid as campaign,
           nullif(p->>'pledge', '')::uuid as pledge, nullif(p->>'batch', '')::uuid as batch,
           nullif(p->>'year', '')::int as yr, nullif(p->>'campaign_year', '')::int as cyr, nullif(p->>'zaka_year', '')::int as zyr,
           nullif(p->>'gyear', '')::int as gyr, coalesce((p->>'family_only')::boolean, false) as fam_only,
           date_trunc('month', nullif(p->>'period_month', '')::date)::date as pm,
           nullif(p->>'from', '')::date as dfrom, nullif(p->>'to', '')::date as dto,
           coalesce(nullif(p->>'status', ''), 'posted') as st
  ),
  rows as (
    select l.*, t.batch_id,
           (select count(*) from public.transaction_attachments a where a.transaction_id = t.id) as attachments
      from public.v_ledger l
      join public.finance_transactions t on t.id = l.id
      cross join f
     where l.kind = 'income'
       and (case f.st when 'all' then l.status <> 'rejected' else l.status = f.st end)
       and (f.unit is null or coalesce(l.org_unit_id, l.jumuiya_id) = any (public.units_within(f.unit)))
       and (f.unit_self is null or l.org_unit_id = f.unit_self)
       and (f.family is null or l.family_id = f.family)
       and (not f.fam_only or l.parishioner_id is null)
       and (f.parishioner is null or l.parishioner_id = f.parishioner)
       and (f.kinds is null or l.category_kind = any (f.kinds))
       and (f.not_kinds is null or l.category_kind <> all (f.not_kinds))
       and (f.category is null or l.category_id = f.category)
       and (f.campaign is null or l.campaign_id = f.campaign)
       and (f.pledge is null or l.pledge_id = f.pledge)
       and (f.batch is null or t.batch_id = f.batch)
       and (f.yr is null or (l.txn_date >= make_date(f.yr, 1, 1) and l.txn_date < make_date(f.yr + 1, 1, 1)))
       and (f.cyr is null or l.campaign_year = f.cyr)
       and (f.zyr is null or (l.period_month >= make_date(f.zyr, 1, 1) and l.period_month < make_date(f.zyr + 1, 1, 1)))
       and (f.gyr is null or (case when l.category_kind = 'zaka' then extract(year from coalesce(l.period_month, l.txn_date))
                                   else coalesce(l.campaign_year, extract(year from l.txn_date)) end) = f.gyr)
       and (f.pm is null or l.period_month = f.pm)
       and (f.dfrom is null or l.txn_date >= f.dfrom)
       and (f.dto is null or l.txn_date <= f.dto)
     order by l.txn_date desc, l.txn_no desc
     limit 3000
  )
  select coalesce(jsonb_agg(to_jsonb(rows) order by rows.txn_date desc, rows.txn_no desc), '[]'::jsonb) from rows
$$;

-- source: migration/20261015_34_move_family_code_collision.sql
-- A family code only needs to be unique inside its jumuiya. When a family
-- moves into a jumuiya that already uses that code, assign an available local
-- code while keeping the original in the audit record.
create or replace function public.move_family(p_family uuid, p_jumuiya uuid, p_move_money boolean default true, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  fam public.families;
  n int := 0;
  v_family_code text;
  v_suffix int := 2;
begin
  select * into fam from public.families where id = p_family;
  if fam.id is null then raise exception 'Familia haipo' using errcode = 'P0001'; end if;
  if not exists (select 1 from public.org_units where id = p_jumuiya and unit_type = 'jumuiya') then
    raise exception 'Chagua jumuiya inayohamia' using errcode = 'P0001';
  end if;
  if fam.jumuiya_id is not distinct from p_jumuiya then
    raise exception 'Familia iko tayari kwenye jumuiya hiyo' using errcode = 'P0001';
  end if;
  if not public.has_perm('registry.write', fam.jumuiya_id) or not public.has_perm('registry.write', p_jumuiya) then
    raise exception 'Huna ruhusa ya kuhamisha familia hii (permission denied)' using errcode = '42501';
  end if;

  v_family_code := fam.family_code;
  if v_family_code is not null and exists (
    select 1 from public.families f
     where f.parish_id = fam.parish_id and f.jumuiya_id = p_jumuiya and f.family_code = v_family_code
  ) then
    loop
      v_family_code := coalesce(nullif(btrim(fam.family_code), ''), 'FAM') || '-' || v_suffix::text;
      exit when not exists (
        select 1 from public.families f
         where f.parish_id = fam.parish_id and f.jumuiya_id = p_jumuiya and f.family_code = v_family_code
      );
      v_suffix := v_suffix + 1;
    end loop;
  end if;

  -- The families trigger moves members and records membership_history.
  update public.families set jumuiya_id = p_jumuiya,
         family_code = v_family_code,
         status = case when status = 'moved' then 'active' else status end
   where id = fam.id;
  update public.membership_history set reason = nullif(btrim(p_reason), '')
   where id = (select max(id) from public.membership_history where family_id = fam.id);
  if p_move_money then
    n := public.reattribute_money(null, fam.id, fam.jumuiya_id, p_jumuiya, null);
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data, note)
  values (auth.uid(), 'move_family', 'families', fam.id::text,
          jsonb_build_object('family_code', fam.family_code, 'jumuiya_id', fam.jumuiya_id),
          jsonb_build_object('family_code', v_family_code, 'jumuiya_id', p_jumuiya,
                             'payments_moved', n, 'move_money', p_move_money),
          nullif(btrim(p_reason), ''));
  return jsonb_build_object('jumuiya_id', p_jumuiya, 'payments_moved', n,
                            'previous_family_code', fam.family_code, 'family_code', v_family_code);
end $$;

-- source: migration/20261015_35_dashboard_year_scope.sql
-- ============================================================================
-- Minga Parish Management System — migration 35: keep dashboard details in year
--   The dashboard's recent payments and outstanding pledges follow its selected
--   year, just like its annual reports. Cash available remains a live balance.
-- ============================================================================

create or replace function public.parish_dashboard(p_year int default extract(year from current_date)::int, p_scope uuid default null)
returns jsonb language sql stable set search_path = public as $$
  with t as (
    select t.*, c.kind as ck from public.finance_transactions t join public.contribution_categories c on c.id = t.category_id
    where t.status = 'posted'
      and (case when p_scope is null then true else coalesce(t.org_unit_id, t.jumuiya_id) = any ((select public.units_within(p_scope))::uuid[]) end)
  ),
  y as (select * from t where extract(year from txn_date) = p_year)
  select jsonb_build_object(
    'year', p_year,
    'counts', jsonb_build_object(
       'parishioners', (select count(*) from public.parishioners where membership_status = 'active'
                          and (case when p_scope is null then true else jumuiya_id = any ((select public.units_within(p_scope))::uuid[]) end)),
       'families', (select count(*) from public.families where status = 'active'
                          and (case when p_scope is null then true else jumuiya_id = any ((select public.units_within(p_scope))::uuid[]) end)),
       'jumuiya', (select count(*) from public.org_units where unit_type = 'jumuiya' and is_active
                          and (case when p_scope is null then true else id = any ((select public.units_within(p_scope))::uuid[]) end)),
       'vigango', (select count(*) from public.org_units where unit_type = 'kigango' and is_active
                          and (case when p_scope is null then true else id = any ((select public.units_within(p_scope))::uuid[]) end))),
    'totals', jsonb_build_object(
       'income_year', coalesce((select sum(net_amount) from y where kind = 'income'), 0),
       'income_month', coalesce((select sum(net_amount) from y where kind = 'income'
                                  and date_trunc('month', txn_date) = date_trunc('month', current_date)), 0),
       'expenses_year', coalesce((select sum(net_amount) from y where kind = 'expense'), 0),
       'zaka', coalesce((select sum(net_amount) from y where kind = 'income' and ck = 'zaka'), 0),
       'mavuno', coalesce((select sum(net_amount) from y where kind = 'income' and ck = 'mavuno'), 0),
       'ujenzi', coalesce((select sum(net_amount) from y where kind = 'income' and ck = 'ujenzi'), 0),
       'sadaka', coalesce((select sum(net_amount) from y where kind = 'income' and ck = 'sadaka'), 0),
       'special', coalesce((select sum(net_amount) from y where kind = 'income' and ck in ('special','shukrani')), 0),
       'outstanding_pledges', coalesce((select sum(outstanding) from public.v_pledge_balances b where b.status = 'active'
                                        and b.campaign_year = p_year
                                        and (case when p_scope is null then true else b.jumuiya_id = any ((select public.units_within(p_scope))::uuid[]) end)), 0),
       'cash_available', coalesce((select sum(net_amount) filter (where kind in ('income','opening_balance','adjustment'))
                                   - coalesce(sum(net_amount) filter (where kind = 'expense'), 0) from t), 0)),
    'monthly', (select jsonb_agg(to_jsonb(m) order by m.month) from public.monthly_totals(p_year, p_scope) m),
    'campaigns', (select jsonb_agg(to_jsonb(v) order by v.collected desc) from public.v_campaign_progress v
                   where v.campaign_year = p_year and p_scope is null),
    'recent', (select jsonb_agg(x) from (select txn_no, txn_date, payer_name, category_name, net_amount,
                                                 coalesce(receipt_no, 'Excel #' || legacy_receipt_no) as receipt_no,
                                                 coalesce(jumuiya_name, org_unit_name, kigango_name) as jumuiya_name
                                          from public.v_ledger l where l.status = 'posted' and l.txn_date <= current_date
                                            and extract(year from l.txn_date) = p_year
                                            and (case when p_scope is null then true else coalesce(l.org_unit_id, l.jumuiya_id) = any ((select public.units_within(p_scope))::uuid[]) end)
                                          order by l.txn_date desc, l.txn_no desc limit 10) x),
    'alerts', public.dashboard_alerts()
  )
$$;

-- source: migration/20261015_36_member_self_registration.sql
-- ============================================================================
-- Minga Parish — migration 36: self-registration for ordinary parish members
--   Public sign-up creates ordinary member accounts only. Account and family
--   records are written atomically by the server's service-role endpoint.
--   Temporary passwords are generated and delivered by the configured SMS
--   provider; they are never returned to the browser or stored in this DB.
-- ============================================================================

create table if not exists public.public_registration_attempts (
  id          bigint generated always as identity primary key,
  phone_hash  text not null,
  ip_hash     text not null,
  created_at  timestamptz not null default now()
);

-- source: migration/20261015_36_member_self_registration.sql
create index if not exists public_registration_phone_time_idx
  on public.public_registration_attempts (phone_hash, created_at desc);

-- source: migration/20261015_36_member_self_registration.sql
create index if not exists public_registration_ip_time_idx
  on public.public_registration_attempts (ip_hash, created_at desc);

-- source: migration/20261015_36_member_self_registration.sql
-- Only return the minimum needed to let a member select their existing family.
create or replace function public.public_signup_families(p_jumuiya uuid)
returns table (id uuid, family_name text, family_code text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from public.org_units ou where ou.id = p_jumuiya and ou.unit_type = 'jumuiya' and ou.is_active) then
    raise exception 'Chagua jumuiya iliyo hai' using errcode = 'P0001';
  end if;
  return query
    select f.id, f.family_name, f.family_code
      from public.families f
     where f.jumuiya_id = p_jumuiya and f.status = 'active'
     order by f.family_name, f.family_code;
end $$;

-- source: migration/20261015_36_member_self_registration.sql
-- Hashes (not raw phone/IP values) are supplied by the server and retained only
-- long enough to enforce rolling 24-hour limits: 3 registrations per phone,
-- 20 member accounts per IP address.
create or replace function public.consume_registration_attempt(p_phone_hash text, p_ip_hash text)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_phone_count int; v_ip_count int;
begin
  if length(coalesce(p_phone_hash, '')) <> 64 or length(coalesce(p_ip_hash, '')) <> 64 then return false; end if;
  perform pg_advisory_xact_lock(hashtext(p_ip_hash)::bigint);
  delete from public.public_registration_attempts where created_at < now() - interval '24 hours';
  insert into public.public_registration_attempts (phone_hash, ip_hash) values (p_phone_hash, p_ip_hash);
  select count(*) into v_phone_count from public.public_registration_attempts
   where phone_hash = p_phone_hash and created_at >= now() - interval '24 hours';
  select count(*) into v_ip_count from public.public_registration_attempts
   where ip_hash = p_ip_hash and created_at >= now() - interval '24 hours';
  return v_phone_count <= 3 and v_ip_count <= 20;
end $$;

-- source: migration/20261015_36_member_self_registration.sql
-- p: kigango_id, jumuiya_id, family_id (existing) OR new_family_name/head_index,
--    members: [{full_name, phone, password, gender, birth_year, relationship}]
-- Passwords are generated server-side and passed only to this service-role RPC;
-- Auth users and member/family records are committed in one transaction.
create or replace function public.register_member_family(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_kigango uuid := nullif(p->>'kigango_id', '')::uuid;
  v_jumuiya uuid := nullif(p->>'jumuiya_id', '')::uuid;
  v_family uuid := nullif(p->>'family_id', '')::uuid;
  v_family_name text := nullif(btrim(p->>'new_family_name'), '');
  v_head_index int := nullif(p->>'head_index', '')::int;
  v_parish uuid;
  v_members jsonb := p->'members';
  v_count int;
  v_i int := 0;
  v_m jsonb;
  v_profile uuid;
  v_person uuid;
  v_head_person uuid;
  v_name text;
  v_phone text;
  v_gender text;
  v_relationship text;
  v_birth_year int;
  v_password text;
  v_login text;
  v_phones text[] := '{}';
begin
  select parish_id into v_parish from public.org_units
   where id = v_jumuiya and unit_type = 'jumuiya' and parent_id = v_kigango and is_active;
  if v_parish is null or v_parish <> public.default_parish_id() then
    raise exception 'Kigango na jumuiya hazilingani au hazitumiki' using errcode = 'P0001';
  end if;
  if jsonb_typeof(v_members) <> 'array' then raise exception 'Ongeza muumini mmoja au zaidi' using errcode = 'P0001'; end if;
  v_count := jsonb_array_length(v_members);
  if v_count < 1 or v_count > 12 then raise exception 'Usajili mmoja unaweza kuwa na waumini 1 hadi 12' using errcode = 'P0001'; end if;

  if v_family is null then
    if v_family_name is null or v_head_index is null or v_head_index < 0 or v_head_index >= v_count then
      raise exception 'Jina la familia na mkuu wa familia vinahitajika' using errcode = 'P0001';
    end if;
  else
    if v_head_index is not null then raise exception 'Familia iliyopo tayari ina mkuu wake' using errcode = 'P0001'; end if;
    if not exists (select 1 from public.families where id = v_family and jumuiya_id = v_jumuiya and status = 'active') then
      raise exception 'Familia hiyo haipo kwenye jumuiya uliyochagua' using errcode = 'P0001';
    end if;
  end if;

  -- Validate the whole set before inserting any member.
  for v_m in select value from jsonb_array_elements(v_members) loop
    v_name := nullif(btrim(v_m->>'full_name'), '');
    v_phone := public.normalize_phone(v_m->>'phone');
    v_password := coalesce(v_m->>'password', '');
    v_gender := nullif(v_m->>'gender', '');
    v_relationship := upper(btrim(coalesce(v_m->>'relationship', '')));
    v_birth_year := nullif(v_m->>'birth_year', '')::int;
    if v_name is null or v_phone is null or v_birth_year is null or length(v_password) < 12 then
      raise exception 'Jina, simu sahihi, umri na nenosiri la muda vinahitajika kwa kila muumini' using errcode = 'P0001';
    end if;
    if v_gender is not null and v_gender not in ('male','female') then raise exception 'Jinsi si sahihi' using errcode = 'P0001'; end if;
    if v_relationship not in ('BABA','MAMA','MTOTO','MJUKUU','BIBI','BABU','KAKA','DADA','MJOMBA','SHANGAZI','MWINGINE') then
      raise exception 'Chagua uhusiano wa muumini na familia' using errcode = 'P0001';
    end if;
    if v_birth_year < 1900 or v_birth_year > extract(year from current_date)::int then
      raise exception 'Mwaka wa kuzaliwa si sahihi' using errcode = 'P0001';
    end if;
    if v_phone = any(v_phones) then raise exception 'Kila muumini lazima awe na namba yake ya simu' using errcode = 'P0001'; end if;
    perform pg_advisory_xact_lock(hashtext(v_phone)::bigint);
    if exists (select 1 from public.profiles pr where public.normalize_phone(pr.phone) = v_phone)
       or exists (select 1 from public.parishioners old where public.normalize_phone(old.phone) = v_phone)
       or exists (select 1 from auth.users au where lower(au.email) = public.phone_login_email(v_phone)) then
      raise exception 'Namba % tayari ipo kwenye rejista', v_phone using errcode = 'P0001';
    end if;
    v_phones := array_append(v_phones, v_phone);
    v_i := v_i + 1;
  end loop;

  if v_family is null and exists (select 1 from public.families f
       where f.jumuiya_id = v_jumuiya and f.status = 'active' and lower(btrim(f.family_name)) = lower(v_family_name)) then
    raise exception 'Jina hilo la familia lipo tayari kwenye jumuiya. Chagua familia iliyopo.' using errcode = 'P0001';
  end if;

  if v_family is null then
    insert into public.families (parish_id, family_name, jumuiya_id, phone)
    values (v_parish, v_family_name, v_jumuiya, v_phones[v_head_index + 1]) returning id into v_family;
  end if;

  v_i := 0;
  for v_m in select value from jsonb_array_elements(v_members) loop
    v_profile := gen_random_uuid();
    v_phone := public.normalize_phone(v_m->>'phone');
    v_login := public.phone_login_email(v_phone);
    v_password := v_m->>'password';
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
      confirmation_token, email_change, email_change_token_new, recovery_token)
    values ('00000000-0000-0000-0000-000000000000', v_profile, 'authenticated', 'authenticated', v_login,
      extensions.crypt(v_password, extensions.gen_salt('bf')), now(),
      '{"provider":"email","providers":["email"]}'::jsonb,
      jsonb_build_object('full_name', btrim(v_m->>'full_name'), 'phone', v_phone, 'must_change_password', true),
      now(), now(), '', '', '', '');
    insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (v_profile::text, v_profile, jsonb_build_object('sub', v_profile::text, 'email', v_login, 'email_verified', true),
      'email', now(), now(), now());
    update public.profiles set full_name = btrim(v_m->>'full_name'), phone = v_phone, email = v_login where id = v_profile;
    insert into public.parishioners (parish_id, full_name, gender, birth_year, phone, family_id,
      relationship, jumuiya_id, profile_id, membership_status, registered_on)
    values (v_parish, btrim(v_m->>'full_name'), nullif(v_m->>'gender',''),
      (v_m->>'birth_year')::int, public.normalize_phone(v_m->>'phone'), v_family,
      upper(btrim(v_m->>'relationship')), v_jumuiya, v_profile, 'active', current_date)
    returning id into v_person;
    if v_head_index = v_i then v_head_person := v_person; end if;
    v_i := v_i + 1;
  end loop;
  if v_head_person is not null then update public.families set head_parishioner_id = v_head_person where id = v_family; end if;
  return jsonb_build_object('family_id', v_family, 'members', v_count, 'jumuiya_id', v_jumuiya);
end $$;

-- source: migration/20261015_37_receipt_sms.sql
-- ============================================================================
-- Minga Parish — migration 37: optional SMS receipt delivery
-- Receipt printing remains available; SMS is a separately requested action.
-- Every send is authorized and audited in the database.
-- ============================================================================

create table if not exists public.receipt_sms_log (
  id              uuid primary key default gen_random_uuid(),
  request_key     uuid not null unique,
  receipt_id      uuid not null references public.receipts(id),
  transaction_id  uuid not null references public.finance_transactions(id),
  parish_id       uuid not null references public.parishes(id),
  org_unit_id     uuid references public.org_units(id),
  phone           text not null,
  body            text not null check (length(body) between 1 and 918),
  status          text not null default 'sending' check (status in ('sending','sent','failed')),
  provider        text,
  result          jsonb,
  sent_by         uuid,
  created_at      timestamptz not null default now(),
  sent_at         timestamptz
);

-- source: migration/20261015_37_receipt_sms.sql
create or replace function public.receipt_sms_preview(p_receipt_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  r public.receipts;
  t public.finance_transactions;
  v_phone text;
begin
  select * into r from public.receipts where id = p_receipt_id;
  if r.id is null then raise exception 'Risiti haipatikani' using errcode = 'P0001'; end if;
  select * into t from public.finance_transactions where id = r.transaction_id;
  if not public.has_perm('finance.record', coalesce(t.org_unit_id, t.jumuiya_id, t.kigango_id)) then
    raise exception 'Huna ruhusa ya kutuma risiti kwa SMS' using errcode = '42501';
  end if;
  select coalesce(public.normalize_phone(p.phone), public.normalize_phone(f.phone), public.normalize_phone(h.phone)) into v_phone
    from (select t.parishioner_id, t.family_id) x
    left join public.parishioners p on p.id = x.parishioner_id
    left join public.families f on f.id = x.family_id
    left join public.parishioners h on h.id = f.head_parishioner_id;
  return jsonb_build_object('phone', v_phone, 'receipt_no', r.receipt_no, 'payer_name', r.payer_name);
end $$;

-- source: migration/20261015_37_receipt_sms.sql
create or replace function public.receipt_sms_claim(p_receipt_id uuid, p_phone text, p_request_key uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r public.receipts;
  t public.finance_transactions;
  c public.contribution_categories;
  v_phone text;
  v_body text;
  v_job public.receipt_sms_log;
  v_inserted int;
begin
  if p_request_key is null then raise exception 'Namba ya ombi inahitajika' using errcode = 'P0001'; end if;
  select * into r from public.receipts where id = p_receipt_id;
  if r.id is null then raise exception 'Risiti haipatikani' using errcode = 'P0001'; end if;
  select * into t from public.finance_transactions where id = r.transaction_id for share;
  if t.id is null or t.status <> 'posted' or t.sign <> 1 or t.reversed_by_id is not null or r.status <> 'valid' then
    raise exception 'Risiti hii imebatilishwa au muamala si halali' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.record', coalesce(t.org_unit_id, t.jumuiya_id, t.kigango_id)) then
    raise exception 'Huna ruhusa ya kutuma risiti kwa SMS' using errcode = '42501';
  end if;
  v_phone := coalesce(public.normalize_phone(nullif(btrim(p_phone), '')), (
    select coalesce(public.normalize_phone(p.phone), public.normalize_phone(f.phone), public.normalize_phone(h.phone))
      from public.finance_transactions x
      left join public.parishioners p on p.id = x.parishioner_id
      left join public.families f on f.id = x.family_id
      left join public.parishioners h on h.id = f.head_parishioner_id
     where x.id = t.id
  ));
  if v_phone is null then raise exception 'Namba sahihi ya simu inahitajika kwa SMS' using errcode = 'P0001'; end if;
  select * into c from public.contribution_categories where id = t.category_id;
  v_body := (select coalesce(official_name, 'Parokia') from public.parishes where id = r.parish_id)
    || ': Tumepokea ' || to_char(r.amount, 'FM999G999G999G990') || ' TZS kutoka ' || coalesce(r.payer_name, 'kwako')
    || ' kwa ' || coalesce(c.name_sw, 'mchango') || '. Risiti ' || r.receipt_no || ' (' || to_char(t.txn_date, 'DD/MM/YYYY') || '). Asante.';
  if length(v_body) > 918 then v_body := left(v_body, 915) || '...'; end if;
  insert into public.receipt_sms_log (request_key, receipt_id, transaction_id, parish_id, org_unit_id, phone, body, sent_by)
  values (p_request_key, r.id, t.id, r.parish_id, coalesce(t.org_unit_id, t.jumuiya_id, t.kigango_id), v_phone, v_body, auth.uid())
  on conflict (request_key) do nothing;
  get diagnostics v_inserted = row_count;
  select * into v_job from public.receipt_sms_log where request_key = p_request_key for update;
  if v_job.receipt_id <> r.id or v_job.phone <> v_phone then raise exception 'Namba ya ombi imetumika kwa taarifa tofauti' using errcode = 'P0001'; end if;
  if v_job.status = 'sent' then raise exception 'Risiti hii imeshatumwa kwa SMS kwa ombi hili' using errcode = 'P0001'; end if;
  if v_inserted = 0 and v_job.status = 'sending' and v_job.created_at >= now() - interval '15 minutes' then
    raise exception 'SMS hii tayari inatumwa — subiri kabla ya kujaribu tena' using errcode = 'P0001';
  end if;
  if v_inserted = 0 and v_job.status in ('sending','failed') then
    update public.receipt_sms_log set status = 'sending', created_at = now() where id = v_job.id;
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), 'receipt_sms_claim', 'receipts', r.id::text, v_phone);
  return jsonb_build_object('id', v_job.id, 'body', v_job.body, 'phones', jsonb_build_array(v_job.phone));
end $$;

-- source: migration/20261015_37_receipt_sms.sql
create or replace function public.receipt_sms_finish(p_id uuid, p_ok boolean, p_provider text, p_result jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare j public.receipt_sms_log;
begin
  select * into j from public.receipt_sms_log where id = p_id for update;
  if j.id is null then raise exception 'Ombi la SMS halipo' using errcode = 'P0001'; end if;
  if not public.has_perm('finance.record', j.org_unit_id) then raise exception 'Huna ruhusa (permission denied)' using errcode = '42501'; end if;
  if j.status <> 'sending' then raise exception 'SMS hii haikuwa inatumwa' using errcode = 'P0001'; end if;
  update public.receipt_sms_log set status = case when p_ok then 'sent' else 'failed' end,
      provider = left(p_provider, 40), result = p_result, sent_at = case when p_ok then now() end where id = j.id;
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), case when p_ok then 'receipt_sms_sent' else 'receipt_sms_failed' end, 'receipts', j.receipt_id::text, left(coalesce(p_provider, '') || ' ' || j.phone, 120));
  return jsonb_build_object('status', case when p_ok then 'sent' else 'failed' end);
end $$;

-- source: migration/20261117_39_payment_split.sql
-- Distribute one received payment across units, families, or parishioners.
-- Every recipient receives a ledger line and receipt; the batch is atomic.
create or replace function public.post_payment_split(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := nullif(p->>'idempotency_key', '')::uuid;
  v_parish uuid := public.default_parish_id();
  v_root public.org_units;
  v_units uuid[];
  v_total numeric(14,2) := round((p->>'amount')::numeric, 2);
  v_cat uuid := nullif(p->>'category_id', '')::uuid;
  v_line jsonb; v_idx bigint;
  v_sum numeric(14,2) := 0;
  v_amt numeric(14,2);
  v_kind_count int;
  v_target_unit uuid;
  v_identity text;
  v_seen text[] := '{}';
  v_desc text;
  v_r jsonb;
  v_receipts jsonb := '[]'::jsonb;
begin
  if v_key is null then raise exception 'idempotency_key inahitajika' using errcode = 'P0001'; end if;
  select * into v_root from public.org_units where id = nullif(p->>'root_unit_id', '')::uuid and parish_id = v_parish;
  if v_root.id is null or v_root.unit_type not in ('kigango','jumuiya') then
    raise exception 'Eneo la mgawanyo halijulikani' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.record', v_root.id) then
    raise exception 'Huna ruhusa ya kurekodi malipo katika eneo hili (permission denied)' using errcode = '42501';
  end if;
  if v_total is null or v_total <= 0 then raise exception 'Kiasi lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
  if v_cat is null or not exists (select 1 from public.contribution_categories where id = v_cat and parish_id = v_parish and is_active and kind <> 'expense') then
    raise exception 'Aina ya mapato haijulikani au haifanyi kazi' using errcode = 'P0001';
  end if;
  if jsonb_typeof(p->'lines') <> 'array' or jsonb_array_length(p->'lines') = 0 or jsonb_array_length(p->'lines') > 5000 then
    raise exception 'Weka angalau mpokeaji mmoja (wasiozidi 5000)' using errcode = 'P0001';
  end if;

  -- A retry returns the original receipts, even if the client resends the form.
  if exists (select 1 from public.finance_transactions where batch_id = v_key and sign = 1) then
    select coalesce(jsonb_agg(jsonb_build_object('payer', t.payer_name, 'amount', t.amount, 'receipt_no', r.receipt_no,
      'receipt_id', r.id, 'transaction_id', t.id) order by t.txn_no), '[]'::jsonb)
      into v_receipts
      from public.finance_transactions t left join public.receipts r on r.transaction_id = t.id
     where t.batch_id = v_key and t.sign = 1;
    return jsonb_build_object('status', 'already_posted', 'batch_id', v_key, 'receipts', v_receipts);
  end if;

  v_units := public.units_within(v_root.id);
  for v_line in select * from jsonb_array_elements(p->'lines') loop
    v_kind_count := (nullif(v_line->>'org_unit_id', '') is not null)::int
                  + (nullif(v_line->>'family_id', '') is not null)::int
                  + (nullif(v_line->>'parishioner_id', '') is not null)::int;
    if v_kind_count <> 1 then raise exception 'Kila mstari uwe na mpokeaji mmoja tu' using errcode = 'P0001'; end if;
    v_amt := round((v_line->>'amount')::numeric, 2);
    if v_amt is null or v_amt <= 0 then raise exception 'Kila kiasi cha mgao lazima kiwe zaidi ya sifuri' using errcode = 'P0001'; end if;
    v_identity := concat_ws(':', coalesce(nullif(v_line->>'org_unit_id',''), ''),
      coalesce(nullif(v_line->>'family_id',''), ''), coalesce(nullif(v_line->>'parishioner_id',''), ''));
    if v_identity = any(v_seen) then raise exception 'Mpokeaji amewekwa mara mbili kwenye mgao' using errcode = 'P0001'; end if;
    v_seen := array_append(v_seen, v_identity);

    if nullif(v_line->>'org_unit_id','') is not null and not exists (
      select 1 from public.org_units u where u.id = (v_line->>'org_unit_id')::uuid and u.parish_id = v_parish and u.is_active and u.id = any(v_units)) then
      raise exception 'Kigango au jumuiya si sehemu ya eneo lililochaguliwa' using errcode = 'P0001';
    end if;
    if nullif(v_line->>'family_id','') is not null and not exists (
      select 1 from public.families f where f.id = (v_line->>'family_id')::uuid and f.parish_id = v_parish and f.status = 'active' and f.jumuiya_id = any(v_units)) then
      raise exception 'Familia si sehemu ya eneo lililochaguliwa' using errcode = 'P0001';
    end if;
    if nullif(v_line->>'parishioner_id','') is not null and not exists (
      select 1 from public.parishioners m where m.id = (v_line->>'parishioner_id')::uuid and m.parish_id = v_parish
        and m.membership_status = 'active' and m.jumuiya_id = any(v_units)) then
      raise exception 'Muumini si sehemu ya eneo lililochaguliwa' using errcode = 'P0001';
    end if;
    v_target_unit := coalesce(nullif(v_line->>'org_unit_id','')::uuid,
      (select jumuiya_id from public.families where id = nullif(v_line->>'family_id','')::uuid),
      (select jumuiya_id from public.parishioners where id = nullif(v_line->>'parishioner_id','')::uuid));
    if not public.has_perm('finance.record', v_target_unit) then
      raise exception 'Huna ruhusa ya kurekodi malipo kwa mpokeaji huyu (permission denied)' using errcode = '42501';
    end if;
    v_sum := v_sum + v_amt;
  end loop;
  if v_sum <> v_total then
    raise exception 'Mgawanyo (TZS %) lazima ulingane na kiasi kilichopokelewa (TZS %)', v_sum, v_total using errcode = 'P0001';
  end if;

  v_desc := left(concat_ws(' — ', nullif(btrim(p->>'description'), ''),
    'Mgawanyo kutoka ' || v_root.unit_type || ' ya ' || v_root.name,
    case when nullif(btrim(p->>'brought_by'), '') is not null then 'imeletwa na ' || btrim(p->>'brought_by') end), 300);

  perform set_config('minga.batch_id', v_key::text, true);
  for v_line, v_idx in select * from jsonb_array_elements(p->'lines') with ordinality loop
    v_r := public.post_payment(jsonb_build_object(
      'idempotency_key', md5(v_key::text || ':' || v_idx)::uuid,
      'amount', v_line->'amount', 'txn_date', p->'txn_date', 'category_id', v_cat,
      'campaign_id', nullif(p->>'campaign_id', ''), 'payment_method', p->'payment_method',
      'reference_no', p->'reference_no', 'period_month', p->'period_month', 'description', v_desc,
      'org_unit_id', nullif(v_line->>'org_unit_id',''), 'family_id', nullif(v_line->>'family_id',''),
      'parishioner_id', nullif(v_line->>'parishioner_id',''), 'receiving_officer', p->'receiving_officer',
      'confirm_duplicate', true));
    if v_r->>'status' not in ('posted','already_posted') then
      raise exception 'Malipo ya mpokeaji mmoja hayakukubaliwa; mgao wote umeghairiwa. %', coalesce(v_r->>'message','') using errcode = 'P0001';
    end if;
    v_receipts := v_receipts || jsonb_build_array(jsonb_build_object(
      'payer', (select payer_name from public.finance_transactions where id = (v_r->>'transaction_id')::uuid),
      'amount', v_line->'amount', 'receipt_no', v_r->>'receipt_no', 'receipt_id', v_r->>'receipt_id', 'transaction_id', v_r->>'transaction_id'));
  end loop;
  perform set_config('minga.batch_id', '', true);
  return jsonb_build_object('status', 'posted', 'batch_id', v_key, 'total', v_total,
    'count', jsonb_array_length(v_receipts), 'receipts', v_receipts);
end $$;

-- source: migration/20261118_40_member_portal.sql
create table if not exists public.family_access_grants (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null references public.parishes(id),
  family_id uuid not null references public.families(id),
  parishioner_id uuid not null references public.parishioners(id),
  role text not null default 'representative' check (role = 'representative'),
  status text not null default 'pending' check (status in ('pending','active','revoked','suspended')),
  approved_by uuid references public.profiles(id), approved_at timestamptz, revoked_at timestamptz,
  created_at timestamptz not null default now()
);

-- source: migration/20261118_40_member_portal.sql
create unique index if not exists family_access_one_active_rep on public.family_access_grants(family_id, parishioner_id, role) where status = 'active';

-- source: migration/20261118_40_member_portal.sql
create index if not exists family_access_member_idx on public.family_access_grants(parishioner_id, status);

-- source: migration/20261118_40_member_portal.sql
create or replace function public.revoke_family_grants_on_move()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name='parishioners' then
    if new.family_id is distinct from old.family_id or (new.membership_status is distinct from old.membership_status and new.membership_status<>'active') then
      update public.family_access_grants set status='revoked',revoked_at=now()
       where parishioner_id=new.id and status='active';
    end if;
  elsif tg_table_name='families' then
    if new.jumuiya_id is distinct from old.jumuiya_id or new.status<>'active' then
      update public.family_access_grants set status='revoked',revoked_at=now()
       where family_id=new.id and status='active';
    end if;
  end if;
  return new;
end $$;

-- source: migration/20261118_40_member_portal.sql
drop trigger if exists family_grants_revoke_member on public.parishioners;

-- source: migration/20261118_40_member_portal.sql
create trigger family_grants_revoke_member after update of family_id,membership_status on public.parishioners
for each row execute function public.revoke_family_grants_on_move();

-- source: migration/20261118_40_member_portal.sql
drop trigger if exists family_grants_revoke_family on public.families;

-- source: migration/20261118_40_member_portal.sql
create trigger family_grants_revoke_family after update of jumuiya_id,status on public.families
for each row execute function public.revoke_family_grants_on_move();

-- source: migration/20261118_40_member_portal.sql
create table if not exists public.family_link_requests (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null references public.parishes(id),
  requested_by uuid not null references public.profiles(id),
  parishioner_id uuid not null references public.parishioners(id),
  family_id uuid not null references public.families(id),
  request_type text not null check (request_type in ('claim','representative')),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  reviewed_by uuid references public.profiles(id), reviewed_at timestamptz, review_note text,
  created_at timestamptz not null default now()
);

-- source: migration/20261118_40_member_portal.sql
create index if not exists family_link_pending_idx on public.family_link_requests(parish_id, status, created_at desc);

-- source: migration/20261118_40_member_portal.sql
create table if not exists public.family_change_requests (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null references public.parishes(id),
  family_id uuid references public.families(id),
  jumuiya_id uuid not null references public.org_units(id),
  requested_by uuid references public.profiles(id),
  request_type text not null check (request_type in ('public_registration','add_member','correct_family','move_family')),
  requested_data jsonb not null default '{}'::jsonb,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  reviewed_by uuid references public.profiles(id), reviewed_at timestamptz, review_note text,
  created_at timestamptz not null default now()
);

-- source: migration/20261118_40_member_portal.sql
create index if not exists family_change_pending_idx on public.family_change_requests(parish_id, status, created_at desc);

-- source: migration/20261118_40_member_portal.sql
-- Keep an immutable audit trail for grants and both request/review queues.
drop trigger if exists family_access_grants_audit on public.family_access_grants;

-- source: migration/20261118_40_member_portal.sql
create trigger family_access_grants_audit after insert or update or delete on public.family_access_grants for each row execute function public.audit_row();

-- source: migration/20261118_40_member_portal.sql
drop trigger if exists family_link_requests_audit on public.family_link_requests;

-- source: migration/20261118_40_member_portal.sql
create trigger family_link_requests_audit after insert or update or delete on public.family_link_requests for each row execute function public.audit_row();

-- source: migration/20261118_40_member_portal.sql
drop trigger if exists family_change_requests_audit on public.family_change_requests;

-- source: migration/20261118_40_member_portal.sql
create trigger family_change_requests_audit after insert or update or delete on public.family_change_requests for each row execute function public.audit_row();

-- source: migration/20261118_40_member_portal.sql
create or replace function public.member_portal_context()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce((select jsonb_build_object(
    'parishioner_id', p.id, 'full_name', p.full_name, 'family_id', p.family_id,
    'family_name', f.family_name, 'family_code', f.family_code, 'jumuiya_id', coalesce(p.jumuiya_id, f.jumuiya_id),
    'jumuiya_name', j.name, 'kigango_name', k.name,
    'is_representative', exists(select 1 from public.family_access_grants g where g.parishioner_id=p.id and g.family_id=p.family_id and g.status='active'),
    'family_members', coalesce((select jsonb_agg(jsonb_build_object('id',m.id,'name',m.full_name,'relationship',m.relationship) order by m.full_name)
      from public.parishioners m where m.family_id=p.family_id and m.membership_status='active'), '[]'::jsonb)
  ) from public.parishioners p
    left join public.families f on f.id=p.family_id
    left join public.org_units j on j.id=coalesce(p.jumuiya_id,f.jumuiya_id)
    left join public.org_units k on k.id=j.parent_id
    where p.profile_id=auth.uid() and p.membership_status='active'
      and exists(select 1 from public.profiles pr where pr.id=auth.uid() and pr.status='active') limit 1), '{}'::jsonb)
$$;

-- source: migration/20261118_40_member_portal.sql
create or replace function public.member_portal_summary()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_person uuid := public.my_parishioner_id();
begin
  if auth.uid() is null or v_person is null
      or not exists(select 1 from public.profiles where id=auth.uid() and status='active')
      or not exists(select 1 from public.parishioners where id=v_person and membership_status='active') then return '{}'::jsonb; end if;
  return jsonb_build_object(
    'total_paid',coalesce((select sum(net_amount) from public.finance_transactions where parishioner_id=v_person and kind='income' and status='posted'),0),
    'payment_count',coalesce((select count(*) from public.finance_transactions where parishioner_id=v_person and kind='income' and status='posted'),0),
    'last_payment', (select max(txn_date) from public.finance_transactions where parishioner_id=v_person and kind='income' and status='posted')
  );
end $$;

-- source: migration/20261118_40_member_portal.sql
create or replace function public.request_member_link(p_full_name text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_profile public.profiles; v_person public.parishioners; v_id uuid;
begin
  if auth.uid() is null then raise exception 'Ingia kwanza' using errcode='42501'; end if;
  select * into v_profile from public.profiles where id=auth.uid() and status='active';
  if v_profile.id is null or length(btrim(coalesce(p_full_name,''))) < 3 then raise exception 'Jina kamili linahitajika'; end if;
  if not exists(select 1 from auth.users u where u.id=auth.uid() and u.phone_confirmed_at is not null
      and public.normalize_phone(u.phone)=public.normalize_phone(v_profile.phone)) then
    raise exception 'Thibitisha kwanza namba ya simu ya akaunti hii kwa msimbo wa SMS.';
  end if;
  if exists(select 1 from public.parishioners where profile_id=auth.uid()) then raise exception 'Akaunti tayari imeunganishwa na rejista'; end if;
  select * into v_person from public.parishioners p where p.profile_id is null and p.membership_status='active'
    and public.normalize_phone(p.phone)=public.normalize_phone(v_profile.phone)
    and lower(regexp_replace(btrim(p.full_name),'[[:space:]]+',' ','g'))=lower(regexp_replace(btrim(p_full_name),'[[:space:]]+',' ','g'))
  order by p.created_at limit 1;
  if v_person.id is null then raise exception 'Hatukupata rekodi inayolingana na jina na simu ya akaunti hii. Wasiliana na Ofisi ya Parokia.'; end if;
  if exists(select 1 from public.family_link_requests where requested_by=auth.uid() and parishioner_id=v_person.id and status='pending') then
    raise exception 'Ombi lako linasubiri ukaguzi wa Ofisi ya Parokia';
  end if;
  insert into public.family_link_requests(parish_id,requested_by,parishioner_id,family_id,request_type)
  values(v_person.parish_id,auth.uid(),v_person.id,v_person.family_id,'claim') returning id into v_id;
  return v_id;
end $$;

-- source: migration/20261118_40_member_portal.sql
create or replace function public.request_family_link(p_type text)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_person public.parishioners; v_id uuid;
begin
  if auth.uid() is null or p_type not in ('claim','representative') then raise exception 'Ombi si sahihi' using errcode='42501'; end if;
  if not exists(select 1 from public.profiles where id=auth.uid() and status='active') then raise exception 'Akaunti haijawezeshwa'; end if;
  select * into v_person from public.parishioners where profile_id=auth.uid() and membership_status='active';
  if v_person.id is null or v_person.family_id is null then raise exception 'Akaunti yako haijaunganishwa na familia'; end if;
  if p_type='representative' and exists(select 1 from public.family_access_grants where family_id=v_person.family_id and parishioner_id=v_person.id and status='active') then
    raise exception 'Tayari una ruhusa ya mwakilishi';
  end if;
  if exists(select 1 from public.family_link_requests where requested_by=auth.uid() and request_type=p_type and status='pending') then raise exception 'Ombi hili linasubiri ukaguzi'; end if;
  insert into public.family_link_requests(parish_id,requested_by,parishioner_id,family_id,request_type)
  values(v_person.parish_id,auth.uid(),v_person.id,v_person.family_id,p_type) returning id into v_id;
  return v_id;
end $$;

-- source: migration/20261118_40_member_portal.sql
-- Server-only entry point used by the public registration form: submissions are requests, never accounts.
create or replace function public.submit_public_family_request(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_kig uuid := nullif(p->>'kigango_id','')::uuid; v_jum uuid := nullif(p->>'jumuiya_id','')::uuid; v_parish uuid; v_family uuid; v_id uuid; v_members jsonb := p->'members';
begin
  select j.parish_id into v_parish from public.org_units j join public.org_units k on k.id=j.parent_id
   where j.id=v_jum and j.unit_type='jumuiya' and j.is_active and k.id=v_kig and k.unit_type='kigango' and k.is_active;
  if v_parish is null or v_parish<>public.default_parish_id() then raise exception 'Jumuiya haijulikani'; end if;
  if jsonb_typeof(v_members)<>'array' or jsonb_array_length(v_members)<1 or jsonb_array_length(v_members)>12 then raise exception 'Orodha ya wanafamilia si sahihi'; end if;
  v_family := nullif(p->>'family_id','')::uuid;
  if v_family is not null and not exists(select 1 from public.families where id=v_family and jumuiya_id=v_jum and status='active') then raise exception 'Familia haipo kwenye jumuiya hiyo'; end if;
  if length(btrim(coalesce(p->>'contact_name','')))<3 or public.normalize_phone(p->>'contact_phone') is null then raise exception 'Jina na simu ya mawasiliano vinahitajika'; end if;
  if length(btrim(coalesce(p->>'new_family_name',''))) > 120 then raise exception 'Jina la familia ni refu mno'; end if;
  insert into public.family_change_requests(parish_id,family_id,jumuiya_id,request_type,requested_data)
  values(v_parish,v_family,v_jum,'public_registration',jsonb_build_object(
    'contact_name',left(btrim(p->>'contact_name'),120),'contact_phone',public.normalize_phone(p->>'contact_phone'),
    'new_family_name',left(btrim(coalesce(p->>'new_family_name','')),120),'head_index',nullif(p->>'head_index','')::int,'members',v_members)) returning id into v_id;
  return v_id;
end $$;

-- source: migration/20261118_40_member_portal.sql
create or replace function public.member_my_requests()
returns jsonb language sql stable security definer set search_path = public as $$
 select jsonb_build_object(
   'links',coalesce((select jsonb_agg(jsonb_build_object('id',id,'type',request_type,'status',status,'created_at',created_at,'review_note',review_note) order by created_at desc) from public.family_link_requests where requested_by=auth.uid()),'[]'::jsonb),
   'changes',coalesce((select jsonb_agg(jsonb_build_object('id',id,'type',request_type,'status',status,'created_at',created_at,'review_note',review_note) order by created_at desc) from public.family_change_requests where requested_by=auth.uid()),'[]'::jsonb)
 ) where auth.uid() is not null
$$;

-- source: migration/20261118_40_member_portal.sql
create or replace function public.member_request_change(p_type text, p_data jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_person public.parishioners; v_family public.families; v_id uuid;
begin
  if auth.uid() is null or p_type not in ('correct_family','add_member','move_family') then raise exception 'Ombi si sahihi' using errcode='42501'; end if;
  if not exists(select 1 from public.profiles where id=auth.uid() and status='active') then raise exception 'Akaunti haijawezeshwa'; end if;
  select * into v_person from public.parishioners where profile_id=auth.uid() and membership_status='active';
  select * into v_family from public.families where id=v_person.family_id and status='active';
  if v_family.id is null then raise exception 'Akaunti yako haina familia iliyothibitishwa'; end if;
  if p_type in ('add_member','move_family') and not exists(select 1 from public.family_access_grants where family_id=v_family.id and parishioner_id=v_person.id and status='active') then
    raise exception 'Mwakilishi wa familia pekee anaweza kutuma ombi hili';
  end if;
  if jsonb_typeof(p_data)<>'object' or length(p_data::text)>5000 then raise exception 'Taarifa za ombi si sahihi'; end if;
  if p_type='correct_family' and (p_data - array['family_name','phone','address','member_name','member_phone','gender','birth_year']) <> '{}'::jsonb then raise exception 'Sehemu za kusahihisha hazitambuliki'; end if;
  if p_type='add_member' and (p_data - array['full_name','phone','gender','birth_year','relationship']) <> '{}'::jsonb then raise exception 'Taarifa za mwanafamilia hazitambuliki'; end if;
  if p_type='move_family' and (p_data - array['target_jumuiya_id']) <> '{}'::jsonb then raise exception 'Jumuiya ya kuhamia haijatambulika'; end if;
  if p_type='correct_family' and ((p_data ? 'phone' and public.normalize_phone(p_data->>'phone') is null)
      or (p_data ? 'member_phone' and public.normalize_phone(p_data->>'member_phone') is null)) then
    raise exception 'Namba ya simu si sahihi';
  end if;
  if p_type='add_member' and (length(btrim(coalesce(p_data->>'full_name','')))<3
      or public.normalize_phone(p_data->>'phone') is null
      or (nullif(p_data->>'gender','') is not null and p_data->>'gender' not in ('male','female'))
      or (nullif(p_data->>'birth_year','') is not null and (p_data->>'birth_year')::int not between 1900 and extract(year from current_date)::int)
      or upper(coalesce(p_data->>'relationship','MWINGINE')) not in ('BABA','MAMA','MTOTO','MJUKUU','BIBI','BABU','KAKA','DADA','MJOMBA','SHANGAZI','MWINGINE')) then
    raise exception 'Taarifa za mwanafamilia si sahihi';
  end if;
  if p_type='move_family' and not exists(select 1 from public.org_units where id=(p_data->>'target_jumuiya_id')::uuid
      and parish_id=v_person.parish_id and unit_type='jumuiya' and is_active and id<>v_family.jumuiya_id) then
    raise exception 'Chagua jumuiya nyingine iliyo hai ndani ya Parokia';
  end if;
  insert into public.family_change_requests(parish_id,family_id,jumuiya_id,requested_by,request_type,requested_data)
  values(v_person.parish_id,v_family.id,v_family.jumuiya_id,auth.uid(),p_type,p_data) returning id into v_id;
  return v_id;
end $$;

-- source: migration/20261118_40_member_portal.sql
create or replace function public.parish_family_requests()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_parish uuid := public.default_parish_id();
begin
  if not public.has_perm_anywhere('registry.write') then raise exception 'Huna ruhusa ya kuona maombi haya' using errcode='42501'; end if;
  return jsonb_build_object(
    'links',coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'type',r.request_type,'status',r.status,'created_at',r.created_at,'member',p.full_name,'family',f.family_name,'jumuiya',j.name,'requester',pr.full_name) order by r.created_at) from public.family_link_requests r join public.parishioners p on p.id=r.parishioner_id join public.families f on f.id=r.family_id join public.org_units j on j.id=f.jumuiya_id join public.profiles pr on pr.id=r.requested_by where r.parish_id=v_parish and r.status='pending' and public.has_perm('registry.write',f.jumuiya_id)),'[]'::jsonb),
    'changes',coalesce((select jsonb_agg(jsonb_build_object('id',r.id,'type',r.request_type,'status',r.status,'created_at',r.created_at,'data',r.requested_data,'family',f.family_name,'jumuiya',j.name,'target_jumuiya',(select t.name from public.org_units t where t.id=nullif(r.requested_data->>'target_jumuiya_id','')::uuid),'requester',pr.full_name) order by r.created_at) from public.family_change_requests r left join public.families f on f.id=r.family_id join public.org_units j on j.id=r.jumuiya_id left join public.profiles pr on pr.id=r.requested_by where r.parish_id=v_parish and r.status='pending' and public.has_perm('registry.write',r.jumuiya_id)),'[]'::jsonb)
  );
end $$;

-- source: migration/20261118_40_member_portal.sql
create or replace function public.decide_family_link(p_request uuid,p_approve boolean,p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare r public.family_link_requests; p public.parishioners;
begin
  select * into r from public.family_link_requests where id=p_request and status='pending' for update;
  if r.id is null then raise exception 'Ombi halipo au limeshashughulikiwa'; end if;
  if not public.has_perm('registry.write',(select jumuiya_id from public.families where id=r.family_id)) then raise exception 'Huna ruhusa ya kuamua ombi hili' using errcode='42501'; end if;
  if p_approve and r.request_type='claim' then
    select * into p from public.parishioners where id=r.parishioner_id and profile_id is null and membership_status='active' for update;
    if p.id is null or exists(select 1 from public.parishioners where profile_id=r.requested_by) then raise exception 'Rekodi haiwezi kuunganishwa tena'; end if;
    perform set_config('minga.approved_link','on',true);
    update public.parishioners set profile_id=r.requested_by where id=p.id;
  elsif p_approve and r.request_type='representative' then
    if not exists(select 1 from public.parishioners where id=r.parishioner_id and family_id=r.family_id and membership_status='active') then raise exception 'Muumini si wa familia hii'; end if;
    insert into public.family_access_grants(parish_id,family_id,parishioner_id,status,approved_by,approved_at)
    values(r.parish_id,r.family_id,r.parishioner_id,'active',auth.uid(),now()) on conflict do nothing;
  end if;
  update public.family_link_requests set status=case when p_approve then 'approved' else 'rejected' end,reviewed_by=auth.uid(),reviewed_at=now(),review_note=nullif(btrim(p_note),'') where id=r.id;
end $$;

-- source: migration/20261118_40_member_portal.sql
create or replace function public.decide_family_change(p_request uuid,p_approve boolean,p_note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.family_change_requests; v_family uuid; v_item jsonb; v_index int:=0; v_head uuid; v_person uuid; v_existing public.parishioners; v_jum public.org_units;
begin
  select * into r from public.family_change_requests where id=p_request and status='pending' for update;
  if r.id is null then raise exception 'Ombi halipo au limeshashughulikiwa'; end if;
  if not public.has_perm('registry.write',r.jumuiya_id) then raise exception 'Huna ruhusa ya kuamua ombi hili' using errcode='42501'; end if;
  if p_approve and r.request_type='public_registration' then
    select * into v_jum from public.org_units where id=r.jumuiya_id and is_active and unit_type='jumuiya';
    if v_jum.id is null then raise exception 'Jumuiya haipo tena'; end if;
    v_family:=r.family_id;
    if v_family is null then
      if exists(select 1 from public.families where jumuiya_id=r.jumuiya_id and status='active' and lower(btrim(family_name))=lower(btrim(r.requested_data->>'new_family_name'))) then raise exception 'Jina la familia lipo tayari'; end if;
      insert into public.families(parish_id,family_name,jumuiya_id,phone) values(r.parish_id,btrim(r.requested_data->>'new_family_name'),r.jumuiya_id,public.normalize_phone(r.requested_data#>>'{members,0,phone}')) returning id into v_family;
    end if;
    for v_item in select value from jsonb_array_elements(r.requested_data->'members') loop
      select * into v_existing from public.parishioners where parish_id=r.parish_id and public.normalize_phone(phone)=public.normalize_phone(v_item->>'phone') limit 1;
      if v_existing.id is not null then
        if v_existing.family_id is distinct from v_family or lower(btrim(v_existing.full_name))<>lower(btrim(v_item->>'full_name')) then
          raise exception 'Simu ya % tayari imeunganishwa na rekodi nyingine. Hakiki ombi kabla ya kuendelea.',v_item->>'full_name';
        end if;
        v_person:=v_existing.id;
      else
        insert into public.parishioners(parish_id,full_name,gender,birth_year,phone,family_id,relationship,jumuiya_id,membership_status,registered_on)
        values(r.parish_id,left(btrim(v_item->>'full_name'),120),nullif(v_item->>'gender',''),nullif(v_item->>'birth_year','')::int,public.normalize_phone(v_item->>'phone'),v_family,upper(btrim(v_item->>'relationship')),r.jumuiya_id,'active',current_date) returning id into v_person;
      end if;
      if v_index=nullif(r.requested_data->>'head_index','')::int then v_head:=v_person; end if;
      v_index:=v_index+1;
    end loop;
    if v_head is not null then update public.families set head_parishioner_id=v_head where id=v_family; end if;
  elsif p_approve and r.request_type='add_member' then
    v_item:=r.requested_data;
    if length(btrim(coalesce(v_item->>'full_name','')))<3 or public.normalize_phone(v_item->>'phone') is null then raise exception 'Jina na simu ya mwanafamilia vinahitajika'; end if;
    if exists(select 1 from public.parishioners where parish_id=r.parish_id and public.normalize_phone(phone)=public.normalize_phone(v_item->>'phone')) then raise exception 'Simu hii ipo tayari kwenye rejista'; end if;
    insert into public.parishioners(parish_id,full_name,gender,birth_year,phone,family_id,relationship,jumuiya_id,membership_status,registered_on)
    values(r.parish_id,left(btrim(v_item->>'full_name'),120),nullif(v_item->>'gender',''),nullif(v_item->>'birth_year','')::int,public.normalize_phone(v_item->>'phone'),r.family_id,upper(btrim(coalesce(v_item->>'relationship','MWINGINE'))),r.jumuiya_id,'active',current_date);
  elsif p_approve and r.request_type='correct_family' then
    v_item:=r.requested_data;
    if v_item ?| array['family_name','phone','address'] then
      update public.families set family_name=coalesce(nullif(btrim(v_item->>'family_name'),''),family_name),
        phone=case when v_item ? 'phone' then public.normalize_phone(v_item->>'phone') else phone end,
        address=case when v_item ? 'address' then nullif(btrim(v_item->>'address'),'') else address end where id=r.family_id;
    end if;
    if v_item ?| array['member_name','member_phone','gender','birth_year'] then
      update public.parishioners set full_name=coalesce(nullif(btrim(v_item->>'member_name'),''),full_name),
        phone=case when v_item ? 'member_phone' then public.normalize_phone(v_item->>'member_phone') else phone end,
        gender=case when v_item ? 'gender' then nullif(v_item->>'gender','') else gender end,
        birth_year=case when v_item ? 'birth_year' then nullif(v_item->>'birth_year','')::int else birth_year end
      where profile_id=r.requested_by and family_id=r.family_id;
    end if;
  elsif p_approve and r.request_type='move_family' then
    v_item:=r.requested_data;
    if not public.has_perm('registry.write',(v_item->>'target_jumuiya_id')::uuid) then raise exception 'Huna ruhusa ya jumuiya inayopokea familia' using errcode='42501'; end if;
    perform public.move_family(r.family_id,(v_item->>'target_jumuiya_id')::uuid,false,'Ombi la mwakilishi wa familia #'||r.id::text);
  end if;
  update public.family_change_requests set status=case when p_approve then 'approved' else 'rejected' end,reviewed_by=auth.uid(),reviewed_at=now(),review_note=nullif(btrim(p_note),'') where id=r.id;
  return jsonb_build_object('family_id',v_family);
end $$;

-- source: migration/20261118_41_leader_scope_and_roster_security.sql
-- Keep leader logins and parish leadership entries tied to the right unit,
-- and limit the leadership directory to the viewer's authorized scope.

create or replace function public.check_user_role_scope()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_scoped boolean;
  v_unit_type text;
  v_unit_parish uuid;
begin
  select scoped into v_scoped from public.parish_roles where code = new.role_code;
  if v_scoped and new.org_unit_id is null then
    raise exception 'Nafasi % inahitaji kuchagua kigango au jumuiya', new.role_code using errcode = 'P0001';
  end if;
  if not v_scoped and new.org_unit_id is not null then
    raise exception 'Nafasi % ni ya Parokia nzima; usichague eneo', new.role_code using errcode = 'P0001';
  end if;

  if v_scoped then
    select unit_type, parish_id into v_unit_type, v_unit_parish
      from public.org_units where id = new.org_unit_id and is_active;
    if not found then
      raise exception 'Eneo la nafasi hii halipo au halitumiki tena' using errcode = 'P0001';
    end if;
    if v_unit_parish is distinct from new.parish_id then
      raise exception 'Eneo la kiongozi lazima liwe ndani ya Parokia ya nafasi yake' using errcode = 'P0001';
    end if;
    if new.role_code = 'kigango_leader' and v_unit_type <> 'kigango' then
      raise exception 'Kiongozi wa Kigango lazima apewe Kigango, si Jumuiya' using errcode = 'P0001';
    end if;
    if new.role_code = 'jumuiya_leader' and v_unit_type <> 'jumuiya' then
      raise exception 'Kiongozi wa Jumuiya lazima apewe Jumuiya, si Kigango' using errcode = 'P0001';
    end if;
  end if;

  if new.role_code = 'parish_admin' and auth.uid() is not null and not public.is_platform_admin()
     and not exists (select 1 from public.parish_user_roles where user_id = auth.uid() and role_code = 'parish_admin') then
    raise exception 'Ni Msimamizi pekee anayeweza kutoa nafasi hii' using errcode = '42501';
  end if;
  new.granted_by := auth.uid();
  return new;
end $$;

-- source: migration/20261118_41_leader_scope_and_roster_security.sql
create or replace function public.check_leadership_assignment_scope()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_level text;
  v_position_active boolean;
  v_unit_type text;
  v_unit_active boolean;
  v_unit_parish uuid;
  v_person_parish uuid;
begin
  select lp.level, lp.is_active, ou.unit_type, ou.is_active, ou.parish_id
    into v_level, v_position_active, v_unit_type, v_unit_active, v_unit_parish
    from public.leadership_positions lp
    cross join public.org_units ou
   where lp.id = new.position_id and ou.id = new.org_unit_id;
  if not found then
    raise exception 'Cheo au eneo la uongozi halipo' using errcode = 'P0001';
  end if;
  if new.status = 'active' and (not v_position_active or not v_unit_active) then
    raise exception 'Cheo au eneo hili halitumiki tena kwa uongozi mpya' using errcode = 'P0001';
  end if;
  if v_level <> v_unit_type then
    raise exception 'Ngazi ya cheo (%) lazima ilingane na ngazi ya eneo (%)', v_level, v_unit_type using errcode = 'P0001';
  end if;
  if new.parishioner_id is not null then
    select parish_id into v_person_parish from public.parishioners where id = new.parishioner_id;
    if not found or v_person_parish is distinct from v_unit_parish then
      raise exception 'Kiongozi aliyechaguliwa lazima awe muumini wa Parokia hii' using errcode = 'P0001';
    end if;
  end if;
  return new;
end $$;

-- source: migration/20261118_41_leader_scope_and_roster_security.sql
drop trigger if exists leadership_assignments_scope_check on public.leadership_assignments;

-- source: migration/20261118_41_leader_scope_and_roster_security.sql
create trigger leadership_assignments_scope_check
before insert or update of position_id, org_unit_id, parishioner_id
on public.leadership_assignments
for each row execute function public.check_leadership_assignment_scope();

-- source: migration/20261119_42_zaka_receipt_sms_copy.sql
-- Personalize the optional receipt SMS sent after recording a Zaka payment.
-- Other contribution receipts keep the same data, with a clearer greeting.

create or replace function public.receipt_sms_claim(p_receipt_id uuid, p_phone text, p_request_key uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r public.receipts;
  t public.finance_transactions;
  c public.contribution_categories;
  v_phone text;
  v_body text;
  v_month text;
  v_job public.receipt_sms_log;
  v_inserted int;
begin
  if p_request_key is null then raise exception 'Namba ya ombi inahitajika' using errcode = 'P0001'; end if;
  select * into r from public.receipts where id = p_receipt_id;
  if r.id is null then raise exception 'Risiti haipatikani' using errcode = 'P0001'; end if;
  select * into t from public.finance_transactions where id = r.transaction_id for share;
  if t.id is null or t.status <> 'posted' or t.sign <> 1 or t.reversed_by_id is not null or r.status <> 'valid' then
    raise exception 'Risiti hii imebatilishwa au muamala si halali' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.record', coalesce(t.org_unit_id, t.jumuiya_id, t.kigango_id)) then
    raise exception 'Huna ruhusa ya kutuma risiti kwa SMS' using errcode = '42501';
  end if;
  v_phone := coalesce(public.normalize_phone(nullif(btrim(p_phone), '')), (
    select coalesce(public.normalize_phone(p.phone), public.normalize_phone(f.phone), public.normalize_phone(h.phone))
      from public.finance_transactions x
      left join public.parishioners p on p.id = x.parishioner_id
      left join public.families f on f.id = x.family_id
      left join public.parishioners h on h.id = f.head_parishioner_id
     where x.id = t.id
  ));
  if v_phone is null then raise exception 'Namba sahihi ya simu inahitajika kwa SMS' using errcode = 'P0001'; end if;
  select * into c from public.contribution_categories where id = t.category_id;

  if c.kind = 'zaka' then
    v_month := case extract(month from t.period_month)::int
      when 1 then 'Januari' when 2 then 'Februari' when 3 then 'Machi'
      when 4 then 'Aprili' when 5 then 'Mei' when 6 then 'Juni'
      when 7 then 'Julai' when 8 then 'Agosti' when 9 then 'Septemba'
      when 10 then 'Oktoba' when 11 then 'Novemba' when 12 then 'Desemba'
      else null end;
    v_body := 'Ndugu ' || coalesce(nullif(btrim(r.payer_name), ''), 'Muumini')
      || ', tumepokea malipo yako ya Zaka'
      || case when v_month is not null then ' ya ' || v_month || ' ' || to_char(t.period_month, 'YYYY') else '' end
      || ', kiasi cha TZS ' || to_char(r.amount, 'FM999G999G999G990')
      || '. Risiti Na. ' || r.receipt_no || ', tarehe ' || to_char(t.txn_date, 'DD/MM/YYYY')
      || '. Mungu akubariki.';
  else
    v_body := 'Ndugu ' || coalesce(nullif(btrim(r.payer_name), ''), 'Muumini')
      || ', tumepokea mchango wako wa ' || coalesce(c.name_sw, 'mchango')
      || ', kiasi cha TZS ' || to_char(r.amount, 'FM999G999G999G990')
      || '. Risiti Na. ' || r.receipt_no || ', tarehe ' || to_char(t.txn_date, 'DD/MM/YYYY')
      || '. Asante. Mungu akubariki.';
  end if;
  if length(v_body) > 918 then v_body := left(v_body, 915) || '...'; end if;

  insert into public.receipt_sms_log (request_key, receipt_id, transaction_id, parish_id, org_unit_id, phone, body, sent_by)
  values (p_request_key, r.id, t.id, r.parish_id, coalesce(t.org_unit_id, t.jumuiya_id, t.kigango_id), v_phone, v_body, auth.uid())
  on conflict (request_key) do nothing;
  get diagnostics v_inserted = row_count;
  select * into v_job from public.receipt_sms_log where request_key = p_request_key for update;
  if v_job.receipt_id <> r.id or v_job.phone <> v_phone then raise exception 'Namba ya ombi imetumika kwa taarifa tofauti' using errcode = 'P0001'; end if;
  if v_job.status = 'sent' then raise exception 'Risiti hii imeshatumwa kwa SMS kwa ombi hili' using errcode = 'P0001'; end if;
  if v_inserted = 0 and v_job.status = 'sending' and v_job.created_at >= now() - interval '15 minutes' then
    raise exception 'SMS hii tayari inatumwa — subiri kabla ya kujaribu tena' using errcode = 'P0001';
  end if;
  if v_inserted = 0 and v_job.status in ('sending','failed') then
    update public.receipt_sms_log set status = 'sending', created_at = now() where id = v_job.id;
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), 'receipt_sms_claim', 'receipts', r.id::text, v_phone);
  return jsonb_build_object('id', v_job.id, 'body', v_job.body, 'phones', jsonb_build_array(v_job.phone));
end $$;

-- source: migration/20261119_43_sms_templates_personalization.sql
-- Editable SMS templates with recipient-specific values and a live sample preview.
alter table public.sms_recipients
  add column if not exists personalized_body text;

-- source: migration/20261119_43_sms_templates_personalization.sql
create or replace function public.sms_template_data(p_person uuid, p_year int, p_month int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p public.parishioners;
  f public.families;
  v_unit uuid;
  v_jumuiya text;
  v_kigango text;
  v_total numeric := 0;
  v_paid_months int := 0;
  v_month_name text;
  v_months jsonb;
begin
  select * into p from public.parishioners where id = p_person;
  if p.id is null then return '{}'::jsonb; end if;
  select * into f from public.families where id = p.family_id;
  v_unit := coalesce(p.jumuiya_id, f.jumuiya_id);
  select name into v_jumuiya from public.org_units where id = public.org_ancestor_of_type(v_unit, 'jumuiya');
  select name into v_kigango from public.org_units where id = public.org_ancestor_of_type(v_unit, 'kigango');

  select coalesce(sum(t.net_amount), 0), count(distinct date_trunc('month', coalesce(t.period_month, t.txn_date)))::int
    into v_total, v_paid_months
    from public.finance_transactions t
    join public.contribution_categories c on c.id = t.category_id and c.kind = 'zaka'
   where t.status = 'posted' and t.sign = 1 and t.reversed_by_id is null
     and (t.parishioner_id = p.id or (t.parishioner_id is null and p.family_id is not null and t.family_id = p.family_id))
     and extract(year from coalesce(t.period_month, t.txn_date)) = coalesce(p_year, extract(year from current_date)::int)
     and (p_month is null or extract(month from coalesce(t.period_month, t.txn_date)) = p_month);

  select coalesce(jsonb_object_agg('zaka_' || m.token, to_char(coalesce(x.amount, 0), 'FM999G999G999G990')), '{}'::jsonb)
    into v_months
    from (values (1,'jan'),(2,'feb'),(3,'mar'),(4,'apr'),(5,'mei'),(6,'jun'),
                 (7,'jul'),(8,'ago'),(9,'sep'),(10,'okt'),(11,'nov'),(12,'des')) as m(n, token)
    left join lateral (
      select sum(t.net_amount) as amount
        from public.finance_transactions t
        join public.contribution_categories c on c.id = t.category_id and c.kind = 'zaka'
       where t.status = 'posted' and t.sign = 1 and t.reversed_by_id is null
         and (t.parishioner_id = p.id or (t.parishioner_id is null and p.family_id is not null and t.family_id = p.family_id))
         and extract(year from coalesce(t.period_month, t.txn_date)) = coalesce(p_year, extract(year from current_date)::int)
         and extract(month from coalesce(t.period_month, t.txn_date)) = m.n
    ) x on true;

  v_month_name := case coalesce(p_month, 0)
    when 1 then 'Januari' when 2 then 'Februari' when 3 then 'Machi' when 4 then 'Aprili'
    when 5 then 'Mei' when 6 then 'Juni' when 7 then 'Julai' when 8 then 'Agosti'
    when 9 then 'Septemba' when 10 then 'Oktoba' when 11 then 'Novemba' when 12 then 'Desemba'
    else 'Mwaka mzima' end;
  return jsonb_build_object(
    'jina', p.full_name,
    'familia', coalesce(f.family_name, '—'),
    'jumuiya', coalesce(v_jumuiya, '—'),
    'kigango', coalesce(v_kigango, '—'),
    'tarehe', to_char(current_date, 'DD/MM/YYYY'),
    'mwezi', v_month_name,
    'mwaka', coalesce(p_year, extract(year from current_date)::int)::text,
    'kiasi', to_char(v_total, 'FM999G999G999G990'),
    'miezi_iliyolipwa', coalesce(v_paid_months, 0)::text
  ) || v_months;
end $$;

-- source: migration/20261119_43_sms_templates_personalization.sql
create or replace function public.sms_render_template(p_body text, p_data jsonb)
returns text language plpgsql immutable set search_path = public as $$
declare
  v_body text := coalesce(p_body, '');
  x record;
begin
  for x in select key, value from jsonb_each_text(coalesce(p_data, '{}'::jsonb)) loop
    v_body := replace(v_body, '@' || x.key, x.value);
  end loop;
  return v_body;
end $$;

-- source: migration/20261119_43_sms_templates_personalization.sql
create or replace function public.sms_preview(p jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_units uuid[];
  v_year int := coalesce(nullif(p->>'zaka_year', '')::int, extract(year from current_date)::int);
  v_month int := nullif(p->>'zaka_month', '')::int;
  v_audience text := coalesce(p->>'audience', 'all');
  v_sample jsonb;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  select coalesce(array_agg(x::uuid), '{}') into v_units from jsonb_array_elements_text(coalesce(p->'unit_ids', '[]'::jsonb)) x;
  select jsonb_build_object(
           'name', a.full_name,
           'body', public.sms_render_template(coalesce(p->>'body', ''), public.sms_template_data(a.parishioner_id, v_year, v_month))
         ) into v_sample
    from public.sms_audience(v_audience, v_units, coalesce((p->>'zaka_only')::boolean, false), v_year, v_month) a
   order by a.full_name nulls last limit 1;
  return jsonb_build_object(
    'recipients', (select count(*) from public.sms_audience(v_audience, v_units, coalesce((p->>'zaka_only')::boolean, false), v_year, v_month)),
    'without_phone', (select count(*) from public.parishioners where membership_status = 'active' and public.normalize_phone(phone) is null),
    'sample', v_sample,
    'sample_length', coalesce(length(v_sample->>'body'), 0)
  );
end $$;

-- source: migration/20261119_43_sms_templates_personalization.sql
-- Store the rendered text with the frozen recipient list so every person gets
-- their own values and retries reproduce the exact same message.
create or replace function public.sms_create(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_units uuid[];
  v_year int := coalesce(nullif(p->>'zaka_year', '')::int, extract(year from current_date)::int);
  v_month int := nullif(p->>'zaka_month', '')::int;
  v_body text := btrim(coalesce(p->>'body', ''));
  v_invalid text;
  v_id uuid;
  n int;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  if v_body = '' then raise exception 'Andika ujumbe' using errcode = 'P0001'; end if;
  if length(v_body) > 918 then raise exception 'Ujumbe usizidi herufi 918' using errcode = 'P0001'; end if;
  select coalesce(array_agg(x::uuid), '{}') into v_units from jsonb_array_elements_text(coalesce(p->'unit_ids', '[]'::jsonb)) x;
  if p->>'audience' = 'units' and cardinality(v_units) = 0 then raise exception 'Chagua kigango au jumuiya' using errcode = 'P0001'; end if;
  select string_agg(distinct m[1], ', ') into v_invalid
    from regexp_matches(v_body, '@([a-z][a-z0-9_]*)', 'g') m
   where m[1] <> all(array['jina','familia','jumuiya','kigango','tarehe','mwezi','mwaka','kiasi','miezi_iliyolipwa',
                            'zaka_jan','zaka_feb','zaka_mar','zaka_apr','zaka_mei','zaka_jun','zaka_jul','zaka_ago',
                            'zaka_sep','zaka_okt','zaka_nov','zaka_des']);
  if v_invalid is not null then raise exception 'Alama za ujumbe hazitambuliki: @%' , v_invalid using errcode = 'P0001'; end if;
  if p->>'audience' in ('zaka_paid', 'zaka_unpaid') then
    v_year := coalesce(v_year, extract(year from current_date)::int);
  end if;
  insert into public.sms_messages (parish_id, body, audience, unit_ids, zaka_only, zaka_year, zaka_month, created_by)
  values (public.default_parish_id(), v_body, p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false),
          v_year, v_month, auth.uid())
  returning id into v_id;
  insert into public.sms_recipients (message_id, phone, parishioner_id, full_name, personalized_body)
  select v_id, a.phone, a.parishioner_id, a.full_name,
         public.sms_render_template(v_body, public.sms_template_data(a.parishioner_id, v_year, v_month))
    from public.sms_audience(p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false), v_year, v_month) a;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'Hakuna muumini mwenye namba ya simu kwenye kundi ulilochagua' using errcode = 'P0001'; end if;
  if exists (select 1 from public.sms_recipients where message_id = v_id and length(personalized_body) > 918) then
    raise exception 'Ujumbe uliokamilika kwa baadhi ya wapokeaji umezidi herufi 918. Fupisha template.' using errcode = 'P0001';
  end if;
  update public.sms_messages set recipients = n where id = v_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, note) values (auth.uid(), 'sms_create', 'sms_messages', v_id::text, n || ' namba');
  return jsonb_build_object('id', v_id, 'recipients', n);
end $$;

-- source: migration/20261119_43_sms_templates_personalization.sql
create or replace function public.sms_claim(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  m public.sms_messages;
  v_groups jsonb;
  v_phones jsonb;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  select * into m from public.sms_messages where id = p_id for update;
  if m.id is null then raise exception 'Ujumbe haupo' using errcode = 'P0001'; end if;
  if m.status = 'sent' then raise exception 'Ujumbe huu umeshatumwa' using errcode = 'P0001'; end if;
  if m.status = 'sending' and m.claimed_at > now() - interval '15 minutes' then
    raise exception 'Ujumbe huu unatumwa sasa hivi — subiri' using errcode = 'P0001';
  end if;
  update public.sms_messages set status = 'sending', claimed_at = now() where id = m.id;
  select coalesce(jsonb_agg(jsonb_build_object('body', g.body, 'phones', g.phones) order by g.body), '[]'::jsonb)
    into v_groups
    from (
      select coalesce(r.personalized_body, m.body) as body, jsonb_agg(r.phone order by r.phone) as phones
        from public.sms_recipients r where r.message_id = m.id
       group by coalesce(r.personalized_body, m.body)
    ) g;
  select coalesce(jsonb_agg(r.phone order by r.phone), '[]'::jsonb) into v_phones
    from public.sms_recipients r where r.message_id = m.id;
  return jsonb_build_object('id', m.id, 'body', m.body, 'phones', v_phones, 'messages', v_groups);
end $$;

-- source: migration/20261119_44_sms_zaka_month_roster.sql
-- Restore the month-aware recipient query on projects where the older 3-arg
-- function is still installed, and scope paid/unpaid lists to a selected unit.
create or replace function public.zaka_paid_in(p_person uuid, p_family uuid, p_year int, p_month int default null)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(sum(t.net_amount), 0) > 0
    from public.finance_transactions t
    join public.contribution_categories c on c.id = t.category_id and c.kind = 'zaka'
   where t.status = 'posted'
     and (t.parishioner_id = p_person or (t.parishioner_id is null and p_family is not null and t.family_id = p_family))
     and extract(year from coalesce(t.period_month, t.txn_date)) = p_year
     and (p_month is null or extract(month from coalesce(t.period_month, t.txn_date)) = p_month)
$$;

-- source: migration/20261119_44_sms_zaka_month_roster.sql
create or replace function public.sms_audience(
  p_audience text,
  p_units uuid[],
  p_zaka_only boolean,
  p_year int default null,
  p_month int default null
)
returns table (phone text, parishioner_id uuid, full_name text)
language sql stable security definer set search_path = public as $$
  select distinct on (public.normalize_phone(p.phone))
         public.normalize_phone(p.phone), p.id, p.full_name
    from public.parishioners p
    left join public.families f on f.id = p.family_id
   where p.parish_id = public.default_parish_id()
     and p.membership_status = 'active'
     and public.normalize_phone(p.phone) is not null
     and (p_audience <> 'zaka_payers' or p.is_zaka_payer)
     and (p_audience not in ('zaka_paid','zaka_unpaid') or p.is_zaka_payer)
     and (not coalesce(p_zaka_only, false) or p.is_zaka_payer)
     and (p_audience <> 'zaka_paid'
          or public.zaka_paid_in(p.id, p.family_id, coalesce(p_year, extract(year from current_date)::int), p_month))
     and (p_audience <> 'zaka_unpaid'
          or not public.zaka_paid_in(p.id, p.family_id, coalesce(p_year, extract(year from current_date)::int), p_month))
     and (p_audience <> 'leaders' or exists (
       select 1 from public.leadership_assignments la
        where la.parishioner_id = p.id and la.status = 'active'))
     and (coalesce(cardinality(p_units), 0) = 0 or exists (
       select 1 from unnest(p_units) u where public.org_is_within(coalesce(p.jumuiya_id, f.jumuiya_id), u)))
   order by public.normalize_phone(p.phone), p.is_zaka_payer desc, p.created_at
$$;

-- source: migration/20261119_44_sms_zaka_month_roster.sql
create or replace function public.sms_zaka_roster(p_year int, p_month int)
returns table (unit_id uuid, parent_id uuid, unit_type text, unit_name text,
               paid_count bigint, unpaid_count bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.has_perm('comms.send') then
    raise exception 'Huna ruhusa ya kuona wapokeaji wa SMS' using errcode = '42501';
  end if;
  if p_year not between 2000 and 2100 or p_month not between 1 and 12 then
    raise exception 'Chagua mwaka na mwezi sahihi' using errcode = '22023';
  end if;
  return query
  select u.id, u.parent_id, u.unit_type, u.name,
         (select count(*) from public.sms_audience('zaka_paid', array[u.id], false, p_year, p_month)),
         (select count(*) from public.sms_audience('zaka_unpaid', array[u.id], false, p_year, p_month))
    from public.org_units u
   where u.parish_id = public.default_parish_id()
     and u.is_active and u.unit_type in ('kigango','jumuiya')
   order by case u.unit_type when 'kigango' then 0 else 1 end, u.ordinal nulls last, u.name;
end $$;

-- source: migration/20261119_45_sms_zaka_roster_performance.sql
-- Aggregate monthly Zaka once, then split the roster by Kigango/Jumuiya.
create or replace function public.sms_zaka_roster(p_year int, p_month int)
returns table (unit_id uuid, parent_id uuid, unit_type text, unit_name text,
               paid_count bigint, unpaid_count bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.has_perm('comms.send') then
    raise exception 'Huna ruhusa ya kuona wapokeaji wa SMS' using errcode = '42501';
  end if;
  if p_year not between 2000 and 2100 or p_month not between 1 and 12 then
    raise exception 'Chagua mwaka na mwezi sahihi' using errcode = '22023';
  end if;
  return query
  with units as (
    select u.id, u.parent_id, u.unit_type, u.name, u.ordinal
      from public.org_units u
     where u.parish_id = public.default_parish_id() and u.is_active
       and u.unit_type in ('kigango','jumuiya')
  ), payers as (
    select p.id, p.family_id, public.normalize_phone(p.phone) as phone,
           coalesce(p.jumuiya_id, f.jumuiya_id) as jumuiya_id,
           public.org_ancestor_of_type(coalesce(p.jumuiya_id, f.jumuiya_id), 'kigango') as kigango_id
      from public.parishioners p
      left join public.families f on f.id = p.family_id
     where p.parish_id = public.default_parish_id()
       and p.membership_status = 'active' and p.is_zaka_payer
       and public.normalize_phone(p.phone) is not null
  ), payments as (
    select x.person_id, sum(x.amount) as amount
      from (
        select p.id as person_id, t.net_amount as amount
          from payers p
          join public.finance_transactions t on t.parishioner_id = p.id
          join public.contribution_categories c on c.id = t.category_id and c.kind = 'zaka'
         where t.status = 'posted'
           and extract(year from coalesce(t.period_month, t.txn_date)) = p_year
           and extract(month from coalesce(t.period_month, t.txn_date)) = p_month
        union all
        select p.id, t.net_amount
          from payers p
          join public.finance_transactions t on t.family_id = p.family_id and t.parishioner_id is null
          join public.contribution_categories c on c.id = t.category_id and c.kind = 'zaka'
         where p.family_id is not null and t.status = 'posted'
           and extract(year from coalesce(t.period_month, t.txn_date)) = p_year
           and extract(month from coalesce(t.period_month, t.txn_date)) = p_month
      ) x
     group by x.person_id
  ), classified as (
    select p.phone, p.jumuiya_id, p.kigango_id, coalesce(pay.amount, 0) > 0 as paid
      from payers p left join payments pay on pay.person_id = p.id
  ), recipients as (
    select u.id as unit_id, c.phone, bool_or(c.paid) as paid
      from units u
      join classified c on (u.unit_type = 'jumuiya' and c.jumuiya_id = u.id)
                      or (u.unit_type = 'kigango' and c.kigango_id = u.id)
     group by u.id, c.phone
  )
  select u.id, u.parent_id, u.unit_type, u.name,
         count(r.phone) filter (where r.paid),
         count(r.phone) filter (where not r.paid)
    from units u left join recipients r on r.unit_id = u.id
   group by u.id, u.parent_id, u.unit_type, u.name, u.ordinal
   order by case u.unit_type when 'kigango' then 0 else 1 end, u.ordinal nulls last, u.name;
end $$;

-- source: migration/20261119_46_sms_zaka_recipients.sql
-- Return only names for the selected Zaka group; caller must have comms.send.
create or replace function public.sms_zaka_recipients(
  p_year int, p_month int, p_unit uuid, p_audience text
)
returns table (full_name text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.has_perm('comms.send') then
    raise exception 'Huna ruhusa ya kuona orodha ya wapokeaji' using errcode = '42501';
  end if;
  if p_audience not in ('zaka_paid','zaka_unpaid') or p_year not between 2000 and 2100
     or p_month not between 1 and 12 or p_unit is null then
    raise exception 'Vigezo vya orodha ya Zaka si sahihi' using errcode = '22023';
  end if;
  return query
    select a.full_name
      from public.sms_audience(p_audience, array[p_unit], false, p_year, p_month) a
     order by a.full_name;
end $$;

-- source: migration/20261120_47_payment_submissions.sql
-- Minga Parish — member and scoped leader payment submissions.
-- Submissions remain outside the posted ledger totals until a separate approver
-- verifies the attached proof and approves the request.

alter table public.approval_requests drop constraint if exists approval_requests_request_type_check;

-- source: migration/20261120_47_payment_submissions.sql
alter table public.approval_requests add constraint approval_requests_request_type_check
  check (request_type in ('expense','payment_submission','reversal','adjustment','period_unlock','legacy_review'));

-- source: migration/20261120_47_payment_submissions.sql
-- Leaders may submit proof-backed payments within their assigned community.
-- Ordinary members are authorized by their active, linked parishioner profile
-- and the RPC below limits them to themselves (or their approved family).
insert into public.role_permissions(role_code, permission) values
  ('jumuiya_leader','finance.submit_payment'),
  ('kigango_leader','finance.submit_payment')
on conflict do nothing;

-- source: migration/20261120_47_payment_submissions.sql
create or replace function public.submit_payment_for_review(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := nullif(p->>'idempotency_key','')::uuid;
  v_parish uuid := public.default_parish_id();
  v_amount numeric(14,2) := round(nullif(p->>'amount','')::numeric, 2);
  v_date date := coalesce(nullif(p->>'txn_date','')::date, current_date);
  v_person uuid := nullif(p->>'parishioner_id','')::uuid;
  v_family uuid := nullif(p->>'family_id','')::uuid;
  v_unit uuid := nullif(p->>'org_unit_id','')::uuid;
  v_my_person uuid := public.my_parishioner_id();
  v_scope uuid;
  v_is_leader boolean := false;
  v_cat public.contribution_categories;
  v_campaign public.campaigns;
  v_pledge public.pledges;
  v_attr record;
  v_txn public.finance_transactions;
  v_dup public.finance_transactions;
  v_req uuid;
  v_fy uuid;
  v_period date;
  v_method text := coalesce(nullif(p->>'payment_method',''), 'cash');
  v_payer text;
begin
  if auth.uid() is null or not exists (
    select 1 from public.profiles where id=auth.uid() and coalesce(status,'active')='active'
  ) then raise exception 'Ingia kwenye akaunti hai kwanza' using errcode='42501'; end if;
  if v_key is null then raise exception 'Namba ya ombi inahitajika' using errcode='P0001'; end if;
  select * into v_txn from public.finance_transactions where idempotency_key=v_key;
  if v_txn.id is not null then
    if v_txn.recorded_by is distinct from auth.uid() then raise exception 'Namba hii ya ombi imetumika tayari' using errcode='42501'; end if;
    return jsonb_build_object('status',case v_txn.status when 'pending' then 'pending_review' when 'posted' then 'approved' else 'rejected' end,
      'transaction_id',v_txn.id,'txn_no',v_txn.txn_no);
  end if;
  if v_amount is null or v_amount <= 0 or v_amount > 1000000000 then
    raise exception 'Kiasi cha malipo si sahihi' using errcode='P0001';
  end if;
  if v_method not in ('cash','cheque','bank_transfer','mobile_money','other') then
    raise exception 'Njia ya malipo si sahihi' using errcode='P0001';
  end if;
  if v_method in ('cheque','bank_transfer','mobile_money') and coalesce(btrim(p->>'reference_no'),'')='' then
    raise exception 'Namba ya kumbukumbu inahitajika kwa malipo haya' using errcode='P0001';
  end if;
  if num_nonnulls(v_person,v_family,v_unit) <> 1 then
    raise exception 'Chagua mlipaji mmoja kutoka kwenye rejista' using errcode='P0001';
  end if;

  select * into v_cat from public.contribution_categories
   where id=nullif(p->>'category_id','')::uuid and parish_id=v_parish and is_active;
  if v_cat.id is null or v_cat.kind='expense' then
    raise exception 'Chagua aina halali ya mchango' using errcode='P0001';
  end if;
  if nullif(p->>'campaign_id','') is not null then
    select * into v_campaign from public.campaigns
     where id=(p->>'campaign_id')::uuid and parish_id=v_parish;
    if v_campaign.id is null or v_campaign.category_id<>v_cat.id or v_campaign.status='closed' then
      raise exception 'Kampeni haipo, imefungwa au haiendani na mchango' using errcode='P0001';
    end if;
  end if;
  if v_cat.uses_period_month then
    v_period := date_trunc('month', coalesce(nullif(p->>'period_month','')::date, v_date))::date;
  end if;
  v_fy := public.assert_period_open(v_parish, v_date);
  select * into v_attr from public.resolve_attribution(v_person,v_family,v_unit);
  v_scope := coalesce(v_attr.jumuiya_id,v_attr.kigango_id,v_unit);

  select exists(
    select 1 from public.parish_user_roles ur
    join public.parish_roles pr on pr.code=ur.role_code
    where ur.user_id=auth.uid() and ur.role_code in ('jumuiya_leader','kigango_leader')
      and ur.org_unit_id is not null and public.has_perm('finance.submit_payment',v_scope)
  ) into v_is_leader;

  if v_is_leader then
    if v_scope is null or not public.has_perm('finance.submit_payment',v_scope) then
      raise exception 'Malipo haya yako nje ya eneo lako la uongozi' using errcode='42501';
    end if;
  else
    if v_my_person is null or v_person is distinct from v_my_person
       and not (v_family is not null and v_family=public.my_family_id()
         and exists(select 1 from public.family_access_grants g where g.parishioner_id=v_my_person
           and g.family_id=v_family and g.status='active')) then
      raise exception 'Unaweza kuwasilisha malipo yako au ya familia uliyoidhinishwa kuiwakilisha tu' using errcode='42501';
    end if;
    if v_unit is not null then raise exception 'Muumini binafsi hawezi kuwasilisha malipo ya kitengo' using errcode='42501'; end if;
  end if;

  if v_campaign.id is not null then
    select * into v_pledge from public.pledges
     where campaign_id=v_campaign.id and status='active'
       and ((v_person is not null and parishioner_id=v_person)
         or (v_family is not null and family_id=v_family)
         or (v_person is null and v_family is null and org_unit_id=v_unit))
     order by (parishioner_id is not null) desc,(family_id is not null) desc limit 1;
  end if;
  v_payer := coalesce(
    (select full_name from public.parishioners where id=v_person),
    (select family_name from public.families where id=v_family),
    (select name from public.org_units where id=v_unit)
  );
  if v_payer is null then raise exception 'Mlipaji hayupo kwenye rejista' using errcode='P0001'; end if;

  if not coalesce((p->>'confirm_duplicate')::boolean,false) then
    select * into v_dup from public.finance_transactions t
     where t.parish_id=v_parish and t.kind='income' and t.sign=1 and t.status<>'rejected'
       and t.category_id=v_cat.id and t.amount=v_amount and t.txn_date=v_date
       and t.parishioner_id is not distinct from v_person
       and t.family_id is not distinct from v_attr.family_id
       and t.org_unit_id is not distinct from coalesce(v_unit,v_attr.org_unit_id)
       and t.period_month is not distinct from v_period
       and lower(coalesce(t.payer_name,''))=lower(v_payer)
     limit 1;
    if v_dup.id is not null then
      return jsonb_build_object('status','possible_duplicate','existing_transaction_id',v_dup.id,
        'existing_txn_no',v_dup.txn_no,'message','Malipo kama haya yanaonekana tayari. Hakiki kama hili ni malipo mapya.');
    end if;
  end if;

  insert into public.finance_transactions (
    parish_id,idempotency_key,kind,amount,status,txn_date,financial_year_id,period_month,
    category_id,campaign_id,pledge_id,fund_id,money_account_id,parishioner_id,family_id,
    org_unit_id,jumuiya_id,kigango_id,payer_name,payment_method,reference_no,description,recorded_by
  ) values (
    v_parish,v_key,'income',v_amount,'pending',v_date,v_fy,v_period,
    v_cat.id,v_campaign.id,v_pledge.id,v_cat.fund_id,
    public.money_account_for(v_parish,v_method,null),v_person,v_attr.family_id,
    coalesce(v_unit,v_attr.org_unit_id),v_attr.jumuiya_id,v_attr.kigango_id,v_payer,v_method,
    nullif(btrim(p->>'reference_no'),''),nullif(btrim(p->>'description'),''),auth.uid()
  ) returning * into v_txn;
  if v_pledge.id is not null then
    insert into public.payment_allocations(transaction_id,pledge_id,amount)
    values(v_txn.id,v_pledge.id,v_amount);
  end if;
  insert into public.approval_requests(parish_id,request_type,transaction_id,requested_by)
  values(v_parish,'payment_submission',v_txn.id,auth.uid()) returning id into v_req;
  insert into public.audit_log(actor_id,action,table_name,row_id,new_data)
  values(auth.uid(),'submit_payment_for_review','finance_transactions',v_txn.id::text,to_jsonb(v_txn));
  return jsonb_build_object('status','pending_review','transaction_id',v_txn.id,'txn_no',v_txn.txn_no,'approval_id',v_req);
end $$;

-- source: migration/20261120_47_payment_submissions.sql
-- Attachments on pending submissions can be added by their submitter; ordinary
-- staff retain the existing scoped finance.record attachment permission.
create or replace function public.add_payment_attachment(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_path text := btrim(coalesce(p->>'storage_path',''));
  v_mime text := lower(coalesce(p->>'mime_type',''));
  v_size bigint := nullif(p->>'size_bytes','')::bigint;
  v_id uuid; t public.finance_transactions; n int := 0;
begin
  if v_path='' or v_path like '%..%' then raise exception 'Faili halijulikani' using errcode='P0001'; end if;
  if v_mime<>'application/pdf' and v_mime not like 'image/%' then raise exception 'Weka picha au PDF tu' using errcode='P0001'; end if;
  if v_size is null or v_size<=0 or v_size>10*1024*1024 then raise exception 'Faili si sahihi au ni kubwa mno (mwisho MB 10)' using errcode='P0001'; end if;
  if jsonb_typeof(p->'transaction_ids')<>'array' or jsonb_array_length(p->'transaction_ids')=0 then
    raise exception 'Chagua muamala' using errcode='P0001';
  end if;
  for v_id in select distinct x::uuid from jsonb_array_elements_text(p->'transaction_ids') x loop
    select * into t from public.finance_transactions where id=v_id for share;
    if t.id is null then raise exception 'Muamala haupo' using errcode='P0001'; end if;
    if not public.has_perm('finance.record',coalesce(t.org_unit_id,t.jumuiya_id))
       and not (t.status='pending' and t.recorded_by=auth.uid() and exists(
         select 1 from public.approval_requests ar where ar.transaction_id=t.id
           and ar.request_type='payment_submission' and ar.status='pending')) then
      raise exception 'Huna ruhusa ya kuambatisha uthibitisho' using errcode='42501';
    end if;
    insert into public.transaction_attachments(transaction_id,storage_path,file_name,mime_type,size_bytes)
    values(t.id,v_path,left(coalesce(nullif(btrim(p->>'file_name'),''),'uthibitisho'),200),v_mime,v_size);
    n:=n+1;
  end loop;
  insert into public.audit_log(actor_id,action,table_name,row_id,new_data)
  values(auth.uid(),'add_payment_attachment','transaction_attachments',v_path,p);
  return jsonb_build_object('status','saved','count',n);
end $$;

-- source: migration/20261120_47_payment_submissions.sql
-- A submission cannot be approved without proof. Issue the official receipt
-- only at approval time, after the transaction has become posted.
create or replace function public.decide_approval(p_request uuid,p_approve boolean,p_note text default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare a public.approval_requests; t public.finance_transactions; f public.funds; v_avail numeric; v_receipt public.receipts;
begin
  select * into a from public.approval_requests where id=p_request for update;
  if a.id is null or a.status<>'pending' then raise exception 'Ombi halipo au limeshaamuliwa' using errcode='P0001'; end if;
  if not public.has_perm('finance.approve',null) then raise exception 'Huna ruhusa ya kuidhinisha' using errcode='42501'; end if;
  if a.requested_by=auth.uid() then raise exception 'Huwezi kuidhinisha ombi lako mwenyewe' using errcode='42501'; end if;
  select * into t from public.finance_transactions where id=a.transaction_id for update;
  if a.request_type='payment_submission' then
    if t.kind<>'income' or t.status<>'pending' then raise exception 'Malipo hayapo kwenye foleni ya idhini' using errcode='P0001'; end if;
    if p_approve and not exists(select 1 from public.transaction_attachments where transaction_id=t.id) then
      raise exception 'Malipo hayawezi kuidhinishwa bila risiti ya uthibitisho' using errcode='P0001';
    end if;
    if not p_approve and coalesce(length(btrim(p_note)),0)<3 then
      raise exception 'Andika sababu ya kukataa malipo' using errcode='P0001';
    end if;
  end if;
  if p_approve then
    perform public.assert_period_open(t.parish_id,t.txn_date);
    select * into f from public.funds where id=t.fund_id;
    if t.kind='expense' and f.is_restricted then
      select coalesce(sum(net_amount) filter(where kind='income'),0)-coalesce(sum(net_amount) filter(where kind='expense'),0)
       into v_avail from public.finance_transactions where fund_id=f.id and status='posted';
      if t.amount>v_avail then raise exception 'Mfuko maalumu % hauna fedha za kutosha (salio % < %)',f.name,v_avail,t.amount using errcode='P0001'; end if;
    end if;
    update public.finance_transactions set status='posted',approved_by=auth.uid(),posted_at=now() where id=t.id;
    perform public.write_journal(t.id);
    if a.request_type='payment_submission' then v_receipt:=public.issue_receipt(t.id,null); end if;
  else
    update public.finance_transactions set status='rejected',approved_by=auth.uid() where id=t.id;
  end if;
  update public.approval_requests set status=case when p_approve then 'approved' else 'rejected' end,
    decided_by=auth.uid(),decided_at=now(),decision_note=nullif(btrim(p_note),'') where id=a.id;
  insert into public.audit_log(actor_id,action,table_name,row_id,note)
  values(auth.uid(),case when p_approve then 'approve' else 'reject' end,'approval_requests',a.id::text,p_note);
  return jsonb_build_object('status',case when p_approve then 'approved' else 'rejected' end,
    'transaction_id',t.id,'receipt_id',v_receipt.id,'receipt_no',v_receipt.receipt_no);
end $$;

-- source: migration/20261120_48_leadership_roster.sql
-- Standard five leadership offices for each parish, kigango and jumuiya.
-- This directory of elected offices remains separate from system permissions.

insert into public.leadership_positions(code,title_sw,title_en,level,sort_order,is_active) values
  ('MWENYEKITI_PAROKIA','Mwenyekiti wa Parokia','Parish Chair','parish',70,true),
  ('MWENYEKITI_MSAIDIZI_PAROKIA','Mwenyekiti Msaidizi wa Parokia','Parish Vice Chair','parish',71,true),
  ('KATIBU_PAROKIA','Katibu wa Parokia','Parish Secretary','parish',72,true),
  ('KATIBU_MSAIDIZI_PAROKIA','Katibu Msaidizi wa Parokia','Assistant Parish Secretary','parish',73,true),
  ('MWASIBU_PAROKIA','Mwasibu wa Parokia','Parish Accountant','parish',74,true),
  ('MWENYEKITI_KIGANGO','Mwenyekiti wa Kigango','Kigango Chair','kigango',170,true),
  ('MWENYEKITI_MSAIDIZI_KIGANGO','Mwenyekiti Msaidizi wa Kigango','Kigango Vice Chair','kigango',171,true),
  ('KATIBU_KIGANGO','Katibu wa Kigango','Kigango Secretary','kigango',172,true),
  ('KATIBU_MSAIDIZI_KIGANGO','Katibu Msaidizi wa Kigango','Assistant Kigango Secretary','kigango',173,true),
  ('MWASIBU_KIGANGO','Mwasibu wa Kigango','Kigango Accountant','kigango',174,true),
  ('MWENYEKITI_JUMUIYA','Mwenyekiti wa Jumuiya','Jumuiya Chair','jumuiya',270,true),
  ('MWENYEKITI_MSAIDIZI_JUMUIYA','Mwenyekiti Msaidizi wa Jumuiya','Jumuiya Vice Chair','jumuiya',271,true),
  ('KATIBU_JUMUIYA','Katibu wa Jumuiya','Jumuiya Secretary','jumuiya',272,true),
  ('KATIBU_MSAIDIZI_JUMUIYA','Katibu Msaidizi wa Jumuiya','Assistant Jumuiya Secretary','jumuiya',273,true),
  ('MWASIBU_JUMUIYA','Mwasibu wa Jumuiya','Jumuiya Accountant','jumuiya',274,true)
on conflict(code) do update set title_sw=excluded.title_sw,title_en=excluded.title_en,
  level=excluded.level,sort_order=excluded.sort_order,is_active=true;

-- source: migration/20261120_48_leadership_roster.sql
-- Keep only the five offices requested at each level. Remove old office
-- definitions and their old assignments so they do not appear as alternatives.
delete from public.leadership_assignments la
using public.leadership_positions lp
where la.position_id=lp.id and lp.code not in (
  'MWENYEKITI_PAROKIA','MWENYEKITI_MSAIDIZI_PAROKIA','KATIBU_PAROKIA','KATIBU_MSAIDIZI_PAROKIA','MWASIBU_PAROKIA',
  'MWENYEKITI_KIGANGO','MWENYEKITI_MSAIDIZI_KIGANGO','KATIBU_KIGANGO','KATIBU_MSAIDIZI_KIGANGO','MWASIBU_KIGANGO',
  'MWENYEKITI_JUMUIYA','MWENYEKITI_MSAIDIZI_JUMUIYA','KATIBU_JUMUIYA','KATIBU_MSAIDIZI_JUMUIYA','MWASIBU_JUMUIYA'
);

-- source: migration/20261120_48_leadership_roster.sql
delete from public.leadership_positions where code not in (
  'MWENYEKITI_PAROKIA','MWENYEKITI_MSAIDIZI_PAROKIA','KATIBU_PAROKIA','KATIBU_MSAIDIZI_PAROKIA','MWASIBU_PAROKIA',
  'MWENYEKITI_KIGANGO','MWENYEKITI_MSAIDIZI_KIGANGO','KATIBU_KIGANGO','KATIBU_MSAIDIZI_KIGANGO','MWASIBU_KIGANGO',
  'MWENYEKITI_JUMUIYA','MWENYEKITI_MSAIDIZI_JUMUIYA','KATIBU_JUMUIYA','KATIBU_MSAIDIZI_JUMUIYA','MWASIBU_JUMUIYA'
);

-- source: migration/20261120_48_leadership_roster.sql
create or replace function public.save_unit_leadership(p_unit uuid,p_assignments jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  u public.org_units;
  v_codes text[];
  v_required uuid[];
  v_seen uuid[] := '{}'::uuid[];
  v_seen_positions uuid[] := '{}'::uuid[];
  a jsonb;
  v_position uuid;
  v_person uuid;
  v_code text;
  v_name text;
  v_phone text;
  v_jum uuid;
  v_saved int := 0;
begin
  if auth.uid() is null or not exists(select 1 from public.profiles where id=auth.uid() and coalesce(status,'active')='active') then
    raise exception 'Ingia kwenye akaunti hai kwanza' using errcode='42501';
  end if;
  if not public.has_perm('registry.write',p_unit) then raise exception 'Huna ruhusa ya kusimamia viongozi wa eneo hili' using errcode='42501'; end if;
  select * into u from public.org_units where id=p_unit and is_active and unit_type in ('parish','kigango','jumuiya');
  if u.id is null then raise exception 'Chagua Parokia, Kigango au Jumuiya hai' using errcode='P0001'; end if;
  v_codes:=case u.unit_type
    when 'parish' then array['MWENYEKITI_PAROKIA','MWENYEKITI_MSAIDIZI_PAROKIA','KATIBU_PAROKIA','KATIBU_MSAIDIZI_PAROKIA','MWASIBU_PAROKIA']
    when 'kigango' then array['MWENYEKITI_KIGANGO','MWENYEKITI_MSAIDIZI_KIGANGO','KATIBU_KIGANGO','KATIBU_MSAIDIZI_KIGANGO','MWASIBU_KIGANGO']
    else array['MWENYEKITI_JUMUIYA','MWENYEKITI_MSAIDIZI_JUMUIYA','KATIBU_JUMUIYA','KATIBU_MSAIDIZI_JUMUIYA','MWASIBU_JUMUIYA'] end;
  if jsonb_typeof(p_assignments)<>'array' or jsonb_array_length(p_assignments)<>5 then
    raise exception 'Weka viongozi wote watano wa ngazi hii' using errcode='P0001';
  end if;
  select array_agg(id) into v_required from public.leadership_positions where code=any(v_codes) and is_active;
  if cardinality(v_required)<>5 then raise exception 'Nafasi za uongozi hazijakamilika kwenye mfumo' using errcode='P0001'; end if;

  for a in select value from jsonb_array_elements(p_assignments) loop
    v_position:=nullif(a->>'position_id','')::uuid;
    v_person:=nullif(a->>'parishioner_id','')::uuid;
    select code into v_code from public.leadership_positions where id=v_position and is_active and id=any(v_required);
    if v_code is null then raise exception 'Nafasi haipo au haiendani na ngazi hii' using errcode='P0001'; end if;
    if v_position=any(v_seen_positions) then raise exception 'Nafasi imerudiwa' using errcode='P0001'; end if;
    v_seen_positions:=array_append(v_seen_positions,v_position);
    if v_person is null or v_person=any(v_seen) then raise exception 'Chagua waumini watano tofauti' using errcode='P0001'; end if;
    v_seen:=array_append(v_seen,v_person);
    select full_name,phone,coalesce(jumuiya_id,(select jumuiya_id from public.families where id=parishioners.family_id))
      into v_name,v_phone,v_jum from public.parishioners where id=v_person and parish_id=u.parish_id and membership_status='active';
    if v_name is null then raise exception 'Muumini hayupo, si hai au anatoka Parokia nyingine' using errcode='P0001'; end if;
    if u.unit_type='jumuiya' and v_jum is distinct from u.id then raise exception 'Muumini lazima awe wa Jumuiya iliyochaguliwa' using errcode='P0001'; end if;
    if u.unit_type='kigango' and not exists(select 1 from public.org_units j where j.id=v_jum and j.parent_id=u.id and j.unit_type='jumuiya' and j.is_active) then
      raise exception 'Muumini lazima awe wa Kigango kilichochaguliwa' using errcode='P0001';
    end if;
  end loop;
  if cardinality(v_seen)<>5 or cardinality(v_seen_positions)<>5
     or not (v_seen_positions @> v_required and v_seen_positions <@ v_required) then
    raise exception 'Jaza nafasi tano zote bila kurudia cheo' using errcode='P0001';
  end if;

  update public.leadership_assignments set status='ended',ends_on=current_date
   where org_unit_id=p_unit and position_id=any(v_required) and status='active';
  for a in select value from jsonb_array_elements(p_assignments) loop
    v_position:=(a->>'position_id')::uuid; v_person:=(a->>'parishioner_id')::uuid;
    select full_name,phone into v_name,v_phone from public.parishioners where id=v_person;
    insert into public.leadership_assignments(position_id,org_unit_id,parishioner_id,holder_name,phone,starts_on,status)
    values(v_position,p_unit,v_person,v_name,v_phone,current_date,'active');
    v_saved:=v_saved+1;
  end loop;
  insert into public.audit_log(actor_id,action,table_name,row_id,new_data)
    values(auth.uid(),'save_unit_leadership','leadership_assignments',p_unit::text,jsonb_build_object('unit_id',p_unit,'assignments',p_assignments));
  return jsonb_build_object('status','saved','count',v_saved);
end $$;

-- source: migration/20261120_49_financial_period_reports.sql
-- Periodic income and expense statements with approved budgets and reasons.
create table if not exists public.financial_period_budgets (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null references public.parishes(id),
  org_unit_id uuid references public.org_units(id),
  period_start date not null,
  period_end date not null,
  category_id uuid not null references public.contribution_categories(id),
  budget_amount numeric(14,2) not null default 0 check (budget_amount >= 0),
  variance_reason text,
  updated_by uuid,
  updated_at timestamptz not null default now(),
  check (period_end >= period_start),
  unique (parish_id,org_unit_id,period_start,period_end,category_id)
);

-- source: migration/20261120_49_financial_period_reports.sql (PostgreSQL 13-compatible nullable-scope uniqueness)
create unique index if not exists financial_period_budgets_scope_unit_unique
  on public.financial_period_budgets(parish_id,org_unit_id,period_start,period_end,category_id)
  where org_unit_id is not null;
create unique index if not exists financial_period_budgets_scope_parish_unique
  on public.financial_period_budgets(parish_id,period_start,period_end,category_id)
  where org_unit_id is null;

-- source: migration/20261120_49_financial_period_reports.sql
create or replace function public.save_financial_period_budget(p jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  v_parish uuid := public.default_parish_id();
  v_unit uuid := nullif(p->>'org_unit_id','')::uuid;
  v_start date := (p->>'period_start')::date;
  v_end date := (p->>'period_end')::date;
  v_category uuid := (p->>'category_id')::uuid;
  v_amount numeric(14,2) := round((p->>'budget_amount')::numeric,2);
  v_reason text := nullif(btrim(p->>'variance_reason'),'');
begin
  if auth.uid() is null or not public.has_perm('finance.configure',v_unit) then
    raise exception 'Huna ruhusa ya kuweka bajeti ya kipindi hiki' using errcode='42501';
  end if;
  if v_start is null or v_end is null or v_end<v_start or v_amount is null or v_amount<0 then
    raise exception 'Tarehe au kiasi cha bajeti si sahihi' using errcode='P0001';
  end if;
  if v_unit is not null and not exists(select 1 from public.org_units where id=v_unit and parish_id=v_parish and is_active and unit_type in ('parish','kigango','jumuiya')) then
    raise exception 'Eneo la ripoti si sahihi' using errcode='P0001';
  end if;
  if not exists(select 1 from public.contribution_categories where id=v_category and parish_id=v_parish and is_active and kind in ('expense','zaka','mavuno','ujenzi','sadaka','special','shukrani','income_other')) then
    raise exception 'Aina ya mapato au matumizi si sahihi' using errcode='P0001';
  end if;
  insert into public.financial_period_budgets(parish_id,org_unit_id,period_start,period_end,category_id,budget_amount,variance_reason,updated_by,updated_at)
  values(v_parish,v_unit,v_start,v_end,v_category,v_amount,v_reason,auth.uid(),now())
  on conflict (parish_id,org_unit_id,period_start,period_end,category_id) do update set
    budget_amount=excluded.budget_amount,variance_reason=excluded.variance_reason,updated_by=excluded.updated_by,updated_at=now();
  insert into public.audit_log(actor_id,action,table_name,row_id,new_data)
  values(auth.uid(),'save_financial_period_budget','financial_period_budgets',v_category::text,
    jsonb_build_object('org_unit_id',v_unit,'period_start',v_start,'period_end',v_end,'category_id',v_category,'budget_amount',v_amount,'variance_reason',v_reason));
  return jsonb_build_object('status','saved');
end $$;

-- source: migration/20261120_49_financial_period_reports.sql
create or replace function public.financial_period_report(p_from date,p_to date,p_scope uuid default null)
returns jsonb language plpgsql stable security definer set search_path=public as $$
declare
  v_parish uuid := public.default_parish_id();
  v_opening numeric(14,2);
  v_income numeric(14,2);
  v_expense numeric(14,2);
  v_adjustment numeric(14,2);
  v_lines jsonb;
begin
  if auth.uid() is null or not public.has_perm('finance.read',p_scope) then
    raise exception 'Huna ruhusa ya kusoma ripoti hii' using errcode='42501';
  end if;
  if p_from is null or p_to is null or p_to<p_from then raise exception 'Kipindi cha ripoti si sahihi' using errcode='P0001'; end if;
  if p_scope is not null and not exists(select 1 from public.org_units where id=p_scope and parish_id=v_parish and is_active) then
    raise exception 'Eneo la ripoti si sahihi' using errcode='P0001';
  end if;
  select coalesce(sum(case when ft.kind='income' then ft.net_amount when ft.kind='expense' then -ft.net_amount
                           when ft.kind in ('opening_balance','adjustment') then ft.net_amount else 0 end),0)
    into v_opening from public.finance_transactions ft where ft.parish_id=v_parish and ft.status='posted' and ft.txn_date<p_from
      and (p_scope is null or coalesce(ft.org_unit_id,ft.jumuiya_id,ft.kigango_id)=any(public.units_within(p_scope)));
  select coalesce(sum(ft.net_amount) filter(where ft.kind='income'),0),coalesce(sum(ft.net_amount) filter(where ft.kind='expense'),0),
    coalesce(sum(ft.net_amount) filter(where ft.kind='adjustment'),0)
    into v_income,v_expense,v_adjustment from public.finance_transactions ft where ft.parish_id=v_parish and ft.status='posted'
      and ft.txn_date between p_from and p_to
      and (p_scope is null or coalesce(ft.org_unit_id,ft.jumuiya_id,ft.kigango_id)=any(public.units_within(p_scope)));
  with actuals as (
    select t.category_id,sum(t.net_amount) as actual_amount from public.finance_transactions t
    where t.parish_id=v_parish and t.status='posted' and t.txn_date between p_from and p_to
      and t.kind in ('income','expense')
      and (p_scope is null or coalesce(t.org_unit_id,t.jumuiya_id,t.kigango_id)=any(public.units_within(p_scope)))
    group by t.category_id
  ), budgets as (
    select b.category_id,sum(b.budget_amount) as budget_amount,string_agg(nullif(b.variance_reason,''),'; ' order by b.updated_at desc) as variance_reason
    from public.financial_period_budgets b where b.parish_id=v_parish and b.period_start=p_from and b.period_end=p_to
      and (b.org_unit_id is not distinct from p_scope or (p_scope is not null and b.org_unit_id is null and not exists(
        select 1 from public.financial_period_budgets exact_scope where exact_scope.parish_id=v_parish and exact_scope.org_unit_id=p_scope
          and exact_scope.period_start=p_from and exact_scope.period_end=p_to and exact_scope.category_id=b.category_id)))
    group by b.category_id
  ), ids as (
    select id as category_id from public.contribution_categories where parish_id=v_parish and is_active and code<>'TRANSFER'
    union select category_id from actuals
    union select category_id from budgets
  )
  select coalesce(jsonb_agg(jsonb_build_object('category_id',i.category_id,'code',c.code,'name',c.name_sw,'kind',c.kind,
      'budget_amount',coalesce(b.budget_amount,0),'actual_amount',coalesce(a.actual_amount,0),
      'variance_amount',coalesce(a.actual_amount,0)-coalesce(b.budget_amount,0),'variance_reason',b.variance_reason)
      order by c.kind,c.sort_order,c.name_sw),'[]'::jsonb)
    into v_lines from ids i join public.contribution_categories c on c.id=i.category_id
    left join actuals a on a.category_id=i.category_id left join budgets b on b.category_id=i.category_id;
  return jsonb_build_object('period_start',p_from,'period_end',p_to,'opening_balance',v_opening,
    'income_total',v_income,'expense_total',v_expense,'adjustment_total',v_adjustment,
    'closing_balance',v_opening+v_income-v_expense+v_adjustment,'lines',v_lines);
end $$;

-- source: migration/20261120_50_partial_leadership_assignments.sql
-- Allow one to five leadership roles and let the same parishioner hold more
-- than one role when the parish chooses. Unselected roles remain unchanged.
create or replace function public.save_unit_leadership(p_unit uuid,p_assignments jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  u public.org_units;
  v_codes text[];
  v_required uuid[];
  v_seen_positions uuid[] := '{}'::uuid[];
  a jsonb;
  v_position uuid;
  v_person uuid;
  v_code text;
  v_name text;
  v_phone text;
  v_jum uuid;
  v_saved int := 0;
begin
  if auth.uid() is null or not exists(select 1 from public.profiles where id=auth.uid() and coalesce(status,'active')='active') then
    raise exception 'Ingia kwenye akaunti hai kwanza' using errcode='42501';
  end if;
  if not public.has_perm('registry.write',p_unit) then raise exception 'Huna ruhusa ya kusimamia viongozi wa eneo hili' using errcode='42501'; end if;
  select * into u from public.org_units where id=p_unit and is_active and unit_type in ('parish','kigango','jumuiya');
  if u.id is null then raise exception 'Chagua Parokia, Kigango au Jumuiya hai' using errcode='P0001'; end if;
  v_codes:=case u.unit_type
    when 'parish' then array['MWENYEKITI_PAROKIA','MWENYEKITI_MSAIDIZI_PAROKIA','KATIBU_PAROKIA','KATIBU_MSAIDIZI_PAROKIA','MWASIBU_PAROKIA']
    when 'kigango' then array['MWENYEKITI_KIGANGO','MWENYEKITI_MSAIDIZI_KIGANGO','KATIBU_KIGANGO','KATIBU_MSAIDIZI_KIGANGO','MWASIBU_KIGANGO']
    else array['MWENYEKITI_JUMUIYA','MWENYEKITI_MSAIDIZI_JUMUIYA','KATIBU_JUMUIYA','KATIBU_MSAIDIZI_JUMUIYA','MWASIBU_JUMUIYA'] end;
  if coalesce(jsonb_typeof(p_assignments),'null')<>'array' or coalesce(jsonb_array_length(p_assignments),0) not between 1 and 5 then
    raise exception 'Chagua angalau nafasi moja na zisizidi nafasi tano' using errcode='P0001';
  end if;
  select array_agg(id) into v_required from public.leadership_positions where code=any(v_codes) and is_active;
  if cardinality(v_required)<>5 then raise exception 'Nafasi za uongozi hazijakamilika kwenye mfumo' using errcode='P0001'; end if;

  for a in select value from jsonb_array_elements(p_assignments) loop
    v_position:=nullif(a->>'position_id','')::uuid;
    v_person:=nullif(a->>'parishioner_id','')::uuid;
    select code into v_code from public.leadership_positions where id=v_position and is_active and id=any(v_required);
    if v_code is null then raise exception 'Nafasi haipo au haiendani na ngazi hii' using errcode='P0001'; end if;
    if v_position=any(v_seen_positions) then raise exception 'Nafasi imerudiwa' using errcode='P0001'; end if;
    v_seen_positions:=array_append(v_seen_positions,v_position);
    if v_person is null then raise exception 'Chagua muumini kwa nafasi uliyojaza' using errcode='P0001'; end if;
    select full_name,phone,coalesce(jumuiya_id,(select jumuiya_id from public.families where id=parishioners.family_id))
      into v_name,v_phone,v_jum from public.parishioners where id=v_person and parish_id=u.parish_id and membership_status='active';
    if v_name is null then raise exception 'Muumini hayupo, si hai au anatoka Parokia nyingine' using errcode='P0001'; end if;
    if u.unit_type='jumuiya' and v_jum is distinct from u.id then raise exception 'Muumini lazima awe wa Jumuiya iliyochaguliwa' using errcode='P0001'; end if;
    if u.unit_type='kigango' and not exists(select 1 from public.org_units j where j.id=v_jum and j.parent_id=u.id and j.unit_type='jumuiya' and j.is_active) then
      raise exception 'Muumini lazima awe wa Kigango kilichochaguliwa' using errcode='P0001';
    end if;
  end loop;
  if cardinality(v_seen_positions)<1 or cardinality(v_seen_positions)>5 then
    raise exception 'Chagua nafasi moja hadi tano' using errcode='P0001';
  end if;

  update public.leadership_assignments set status='ended',ends_on=current_date
   where org_unit_id=p_unit and position_id=any(v_seen_positions) and status='active';
  for a in select value from jsonb_array_elements(p_assignments) loop
    v_position:=(a->>'position_id')::uuid; v_person:=(a->>'parishioner_id')::uuid;
    select full_name,phone into v_name,v_phone from public.parishioners where id=v_person;
    insert into public.leadership_assignments(position_id,org_unit_id,parishioner_id,holder_name,phone,starts_on,status)
    values(v_position,p_unit,v_person,v_name,v_phone,current_date,'active');
    v_saved:=v_saved+1;
  end loop;
  insert into public.audit_log(actor_id,action,table_name,row_id,new_data)
    values(auth.uid(),'save_unit_leadership','leadership_assignments',p_unit::text,jsonb_build_object('unit_id',p_unit,'assignments',p_assignments));
  return jsonb_build_object('status','saved','count',v_saved);
end $$;

-- source: migration/20261120_51_sms_zaka_recipient_tree.sql
-- Return a selected Zaka audience grouped by family for the SMS drill-down.
-- Phone numbers are deliberately omitted; this RPC is for viewing recipient names.
create or replace function public.sms_zaka_recipient_tree(
  p_year int, p_month int, p_unit uuid, p_audience text
)
returns table (family_id uuid, family_name text, family_code text, parishioner_id uuid, full_name text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.has_perm('comms.send') then
    raise exception 'Huna ruhusa ya kuona wapokeaji wa SMS' using errcode = '42501';
  end if;
  if p_audience not in ('zaka_paid','zaka_unpaid') or p_year not between 2000 and 2100
     or p_month not between 1 and 12 or p_unit is null then
    raise exception 'Vigezo vya orodha ya Zaka si sahihi' using errcode = '22023';
  end if;
  return query
    select f.id, f.family_name, f.family_code, a.parishioner_id, a.full_name
      from public.sms_audience(p_audience, array[p_unit], false, p_year, p_month) a
      join public.parishioners p on p.id = a.parishioner_id
      left join public.families f on f.id = p.family_id
     order by f.family_name nulls last, f.family_code nulls last, a.full_name;
end $$;

-- source: migration/20261120_52_auto_link_accounts_by_phone.sql
-- Link parishioner accounts by a verified unique phone match instead of a
-- separate manual-link form. Ambiguous and inactive records are never linked.
do $$
begin
  perform set_config('minga.approved_link', 'on', true);
  with unique_people as (
    select public.normalize_phone(p.phone) as phone, min(p.id::text)::uuid as parishioner_id
      from public.parishioners p
     where p.parish_id = public.default_parish_id()
       and public.normalize_phone(p.phone) is not null
     group by public.normalize_phone(p.phone)
    having count(*) = 1 and bool_and(p.membership_status = 'active') and bool_and(p.profile_id is null)
  ), unique_profiles as (
    select public.normalize_phone(pr.phone) as phone, min(pr.id::text)::uuid as profile_id
      from public.profiles pr
     where public.normalize_phone(pr.phone) is not null
     group by public.normalize_phone(pr.phone)
    having count(*) = 1 and bool_and(pr.status = 'active')
  )
  update public.parishioners p
     set profile_id = pr.profile_id
    from unique_people up
    join unique_profiles pr using (phone)
   where p.id = up.parishioner_id
     and p.profile_id is null;
end $$;

-- source: migration/20261120_52_auto_link_accounts_by_phone.sql
create or replace function public.admin_create_user(p jsonb)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  v_name text := nullif(btrim(p->>'full_name'), '');
  v_phone text := public.normalize_phone(p->>'phone');
  v_email text := lower(nullif(btrim(p->>'email'), ''));
  v_login text;
  v_uid uuid := gen_random_uuid();
  v_person uuid := nullif(p->>'parishioner_id', '')::uuid;
  v_match_count int := 0;
  v_candidate_status text;
  v_candidate_profile uuid;
begin
  perform public.assert_can_manage_user(null);
  if v_name is null then raise exception 'Andika jina la mtumiaji' using errcode = 'P0001'; end if;
  if nullif(btrim(p->>'phone'), '') is not null and v_phone is null then
    raise exception 'Namba ya simu si sahihi (mf. 0712345678)' using errcode = 'P0001';
  end if;
  if v_phone is null and v_email is null then
    raise exception 'Andika namba ya simu ya mtumiaji' using errcode = 'P0001';
  end if;
  perform public.check_new_password(p->>'password');

  if v_person is null and v_phone is not null then
    select count(*)::int into v_match_count
      from public.parishioners p
     where p.parish_id = public.default_parish_id()
       and public.normalize_phone(p.phone) = v_phone;
    if v_match_count > 1 then
      raise exception 'Namba hii ipo kwenye rekodi zaidi ya moja ya waumini. Rekebisha namba zinazojirudia kabla ya kutengeneza akaunti.' using errcode = 'P0001';
    elsif v_match_count = 1 then
      select p.id, p.membership_status, p.profile_id
        into v_person, v_candidate_status, v_candidate_profile
        from public.parishioners p
       where p.parish_id = public.default_parish_id()
         and public.normalize_phone(p.phone) = v_phone;
      if v_candidate_status <> 'active' then
        raise exception 'Rekodi ya muumini yenye namba hii haitumiki. Rekebisha rejista kwanza.' using errcode = 'P0001';
      end if;
      if v_candidate_profile is not null then
        raise exception 'Rekodi ya muumini yenye namba hii tayari imeunganishwa na akaunti.' using errcode = 'P0001';
      end if;
    end if;
  elsif v_person is not null then
    if not exists (select 1 from public.parishioners p where p.id = v_person
        and p.parish_id = public.default_parish_id() and p.membership_status = 'active'
        and p.profile_id is null and public.normalize_phone(p.phone) = v_phone) then
      raise exception 'Rekodi ya muumini haipo, haipo hai, tayari imeunganishwa au namba hazilingani.' using errcode = 'P0001';
    end if;
  end if;

  v_login := coalesce(public.phone_login_email(v_phone), v_email);
  if exists (select 1 from auth.users where lower(email) = v_login) then
    raise exception 'Akaunti ya % ipo tayari', coalesce(v_phone, v_email) using errcode = 'P0001';
  end if;
  if v_phone is not null and exists (select 1 from public.profiles where public.normalize_phone(phone) = v_phone) then
    raise exception 'Namba % tayari inatumiwa na akaunti nyingine', v_phone using errcode = 'P0001';
  end if;

  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                          confirmation_token, email_change, email_change_token_new, recovery_token)
  values ('00000000-0000-0000-0000-000000000000', v_uid, 'authenticated', 'authenticated', v_login,
          extensions.crypt(p->>'password', extensions.gen_salt('bf')), now(),
          '{"provider":"email","providers":["email"]}'::jsonb,
          jsonb_build_object('full_name', v_name, 'phone', v_phone), now(), now(), '', '', '', '');
  insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (v_uid::text, v_uid, jsonb_build_object('sub', v_uid::text, 'email', v_login, 'email_verified', true),
          'email', now(), now(), now());
  update public.profiles set full_name = v_name, phone = v_phone, email = coalesce(v_email, v_login) where id = v_uid;

  if nullif(p->>'role_code', '') is not null then
    insert into public.parish_user_roles (user_id, parish_id, role_code, org_unit_id)
    values (v_uid, public.default_parish_id(), p->>'role_code', nullif(p->>'org_unit_id', '')::uuid);
  end if;
  if v_person is not null then
    perform set_config('minga.approved_link', 'on', true);
    update public.parishioners set profile_id = v_uid where id = v_person and profile_id is null;
    if not found then raise exception 'Rekodi ya muumini tayari imeunganishwa na akaunti nyingine.' using errcode = 'P0001'; end if;
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'create_user', 'profiles', v_uid::text,
          jsonb_build_object('full_name', v_name, 'phone', v_phone, 'email', v_email, 'role', p->>'role_code', 'parishioner_id', v_person));
  return jsonb_build_object('id', v_uid, 'login', coalesce(v_phone, v_email), 'linked', v_person is not null, 'parishioner_id', v_person);
end $$;

-- source: migration/20261120_52_auto_link_accounts_by_phone.sql
-- Changing an existing login to a phone also performs the same safe match.
create or replace function public.admin_set_login_phone(p_user uuid, p_phone text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_phone text := public.normalize_phone(p_phone);
  v_login text := public.phone_login_email(p_phone);
  v_count int := 0;
  v_person uuid;
  v_status text;
  v_linked_profile uuid;
begin
  perform public.assert_can_manage_user(p_user);
  if v_phone is null then raise exception 'Namba ya simu si sahihi (mf. 0712345678)' using errcode = 'P0001'; end if;
  if exists (select 1 from auth.users where lower(email) = v_login and id <> p_user)
     or exists (select 1 from public.profiles where public.normalize_phone(phone) = v_phone and id <> p_user) then
    raise exception 'Namba % tayari inatumiwa na akaunti nyingine', v_phone using errcode = 'P0001';
  end if;

  if not exists (select 1 from public.parishioners where profile_id = p_user) then
    select count(*)::int into v_count from public.parishioners p
     where p.parish_id = public.default_parish_id() and public.normalize_phone(p.phone) = v_phone;
    if v_count > 1 then
      raise exception 'Namba hii ipo kwenye rekodi zaidi ya moja ya waumini. Rekebisha namba zinazojirudia kwanza.' using errcode = 'P0001';
    elsif v_count = 1 then
      select p.id, p.membership_status, p.profile_id into v_person, v_status, v_linked_profile
        from public.parishioners p where p.parish_id = public.default_parish_id() and public.normalize_phone(p.phone) = v_phone;
      if v_status <> 'active' then raise exception 'Rekodi ya muumini yenye namba hii haitumiki.' using errcode = 'P0001'; end if;
      if v_linked_profile is not null and v_linked_profile <> p_user then
        raise exception 'Rekodi ya muumini yenye namba hii tayari imeunganishwa na akaunti nyingine.' using errcode = 'P0001';
      end if;
    end if;
  end if;

  update auth.users set email = v_login, updated_at = now() where id = p_user;
  if not found then raise exception 'Akaunti haipo' using errcode = 'P0001'; end if;
  update auth.identities set identity_data = coalesce(identity_data, '{}'::jsonb) || jsonb_build_object('email', v_login)
   where user_id = p_user and provider = 'email';
  update public.profiles set phone = v_phone where id = p_user;
  if v_person is not null and v_linked_profile is null then
    perform set_config('minga.approved_link', 'on', true);
    update public.parishioners set profile_id = p_user where id = v_person and profile_id is null;
    if not found then raise exception 'Rekodi ya muumini tayari imeunganishwa na akaunti nyingine.' using errcode = 'P0001'; end if;
  end if;
  insert into public.audit_log (actor_id, action, table_name, row_id, new_data)
  values (auth.uid(), 'set_login_phone', 'profiles', p_user::text,
          jsonb_build_object('phone', v_phone, 'parishioner_id', v_person));
  return jsonb_build_object('status', 'ok', 'phone', v_phone, 'linked', v_person is not null);
end $$;

-- source: migration/20261121055103_sms_single_recipient_test.sql
-- Add a tightly scoped one-recipient SMS path for verifying the configured
-- provider. The regular group composer must never interpret audience='test'
-- as the parish-wide audience.
alter table public.sms_messages drop constraint if exists sms_messages_audience_check;

-- source: migration/20261121055103_sms_single_recipient_test.sql
alter table public.sms_messages add constraint sms_messages_audience_check
  check (audience in ('all', 'zaka_payers', 'zaka_paid', 'zaka_unpaid', 'leaders', 'units', 'test'));

-- source: migration/20261121055103_sms_single_recipient_test.sql
create or replace function public.sms_create(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_units uuid[];
  v_year int := coalesce(nullif(p->>'zaka_year', '')::int, extract(year from current_date)::int);
  v_month int := nullif(p->>'zaka_month', '')::int;
  v_body text := btrim(coalesce(p->>'body', ''));
  v_invalid text;
  v_id uuid;
  n int;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  if coalesce(p->>'audience', '') not in ('all', 'zaka_payers', 'zaka_paid', 'zaka_unpaid', 'leaders', 'units') then
    raise exception 'Chagua kundi halali la SMS' using errcode = 'P0001';
  end if;
  if v_body = '' then raise exception 'Andika ujumbe' using errcode = 'P0001'; end if;
  if length(v_body) > 918 then raise exception 'Ujumbe usizidi herufi 918' using errcode = 'P0001'; end if;
  select coalesce(array_agg(x::uuid), '{}') into v_units from jsonb_array_elements_text(coalesce(p->'unit_ids', '[]'::jsonb)) x;
  if p->>'audience' = 'units' and cardinality(v_units) = 0 then raise exception 'Chagua kigango au jumuiya' using errcode = 'P0001'; end if;
  select string_agg(distinct m[1], ', ') into v_invalid
    from regexp_matches(v_body, '@([a-z][a-z0-9_]*)', 'g') m
   where m[1] <> all(array['jina','familia','jumuiya','kigango','tarehe','mwezi','mwaka','kiasi','miezi_iliyolipwa',
                            'zaka_jan','zaka_feb','zaka_mar','zaka_apr','zaka_mei','zaka_jun','zaka_jul','zaka_ago',
                            'zaka_sep','zaka_okt','zaka_nov','zaka_des']);
  if v_invalid is not null then raise exception 'Alama za ujumbe hazitambuliki: @%' , v_invalid using errcode = 'P0001'; end if;
  if p->>'audience' in ('zaka_paid', 'zaka_unpaid') then
    v_year := coalesce(v_year, extract(year from current_date)::int);
  end if;
  insert into public.sms_messages (parish_id, body, audience, unit_ids, zaka_only, zaka_year, zaka_month, created_by)
  values (public.default_parish_id(), v_body, p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false),
          v_year, v_month, auth.uid())
  returning id into v_id;
  insert into public.sms_recipients (message_id, phone, parishioner_id, full_name, personalized_body)
  select v_id, a.phone, a.parishioner_id, a.full_name,
         public.sms_render_template(v_body, public.sms_template_data(a.parishioner_id, v_year, v_month))
    from public.sms_audience(p->>'audience', v_units, coalesce((p->>'zaka_only')::boolean, false), v_year, v_month) a;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'Hakuna muumini mwenye namba ya simu kwenye kundi ulilochagua' using errcode = 'P0001'; end if;
  if exists (select 1 from public.sms_recipients where message_id = v_id and length(personalized_body) > 918) then
    raise exception 'Ujumbe uliokamilika kwa baadhi ya wapokeaji umezidi herufi 918. Fupisha template.' using errcode = 'P0001';
  end if;
  update public.sms_messages set recipients = n where id = v_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, note) values (auth.uid(), 'sms_create', 'sms_messages', v_id::text, n || ' namba');
  return jsonb_build_object('id', v_id, 'recipients', n);
end $$;

-- source: migration/20261121055103_sms_single_recipient_test.sql
create or replace function public.sms_create_test(p_phone text, p_body text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_phone text := public.normalize_phone(p_phone);
  v_body text := btrim(coalesce(p_body, ''));
  v_id uuid;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  if v_phone is null or v_phone !~ '^255[67][0-9]{8}$' then raise exception 'Weka namba halali ya simu ya Tanzania' using errcode = 'P0001'; end if;
  if v_body = '' then raise exception 'Andika ujumbe wa jaribio' using errcode = 'P0001'; end if;
  if length(v_body) > 918 then raise exception 'Ujumbe usizidi herufi 918' using errcode = 'P0001'; end if;

  insert into public.sms_messages (parish_id, body, audience, unit_ids, created_by)
  values (public.default_parish_id(), v_body, 'test', '{}', auth.uid())
  returning id into v_id;
  insert into public.sms_recipients (message_id, phone, parishioner_id, full_name, personalized_body)
  values (v_id, v_phone, null, 'Namba ya majaribio', v_body);
  update public.sms_messages set recipients = 1 where id = v_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, note)
  values (auth.uid(), 'sms_test_create', 'sms_messages', v_id::text, 'SMS ya majaribio · mpokeaji 1');
  return jsonb_build_object('id', v_id, 'recipients', 1, 'phone', v_phone);
end $$;

-- source: migration/20261121055103_sms_single_recipient_test.sql
create or replace function public.sms_claim(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  m public.sms_messages;
  v_groups jsonb;
  v_phones jsonb;
  v_count int;
begin
  if not public.has_perm('comms.send') then raise exception 'Huna ruhusa ya kutuma SMS (permission denied)' using errcode = '42501'; end if;
  select * into m from public.sms_messages where id = p_id for update;
  if m.id is null then raise exception 'Ujumbe haupo' using errcode = 'P0001'; end if;
  if m.status = 'sent' then raise exception 'Ujumbe huu umeshatumwa' using errcode = 'P0001'; end if;
  if m.status = 'sending' and m.claimed_at > now() - interval '15 minutes' then
    raise exception 'Ujumbe huu unatumwa sasa hivi — subiri' using errcode = 'P0001';
  end if;
  select count(*) into v_count from public.sms_recipients where message_id = m.id;
  if m.audience = 'test' and v_count <> 1 then raise exception 'SMS ya majaribio lazima iwe na mpokeaji mmoja tu' using errcode = 'P0001'; end if;
  update public.sms_messages set status = 'sending', claimed_at = now() where id = m.id;
  select coalesce(jsonb_agg(jsonb_build_object('body', g.body, 'phones', g.phones) order by g.body), '[]'::jsonb)
    into v_groups
    from (
      select coalesce(r.personalized_body, m.body) as body, jsonb_agg(r.phone order by r.phone) as phones
        from public.sms_recipients r where r.message_id = m.id
       group by coalesce(r.personalized_body, m.body)
    ) g;
  select coalesce(jsonb_agg(r.phone order by r.phone), '[]'::jsonb) into v_phones
    from public.sms_recipients r where r.message_id = m.id;
  return jsonb_build_object('id', m.id, 'body', m.body, 'phones', v_phones, 'messages', v_groups, 'audience', m.audience);
end $$;

-- source: migration/20261123_53_family_payment_batches.sql
create or replace function public.submit_payment_for_review(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key uuid := nullif(p->>'idempotency_key','')::uuid;
  v_parish uuid := public.default_parish_id();
  v_amount numeric(14,2) := round(nullif(p->>'amount','')::numeric, 2);
  v_date date := coalesce(nullif(p->>'txn_date','')::date, current_date);
  v_person uuid := nullif(p->>'parishioner_id','')::uuid;
  v_family uuid := nullif(p->>'family_id','')::uuid;
  v_unit uuid := nullif(p->>'org_unit_id','')::uuid;
  v_my_person uuid := public.my_parishioner_id();
  v_scope uuid;
  v_is_leader boolean := false;
  v_cat public.contribution_categories;
  v_campaign public.campaigns;
  v_pledge public.pledges;
  v_attr record;
  v_txn public.finance_transactions;
  v_dup public.finance_transactions;
  v_req uuid;
  v_fy uuid;
  v_period date;
  v_method text := coalesce(nullif(p->>'payment_method',''), 'cash');
  v_payer text;
begin
  if auth.uid() is null or not exists (
    select 1 from public.profiles where id=auth.uid() and coalesce(status,'active')='active'
  ) then raise exception 'Ingia kwenye akaunti hai kwanza' using errcode='42501'; end if;
  if v_key is null then raise exception 'Namba ya ombi inahitajika' using errcode='P0001'; end if;
  select * into v_txn from public.finance_transactions where idempotency_key=v_key;
  if v_txn.id is not null then
    if v_txn.recorded_by is distinct from auth.uid() then raise exception 'Namba hii ya ombi imetumika tayari' using errcode='42501'; end if;
    return jsonb_build_object('status',case v_txn.status when 'pending' then 'pending_review' when 'posted' then 'approved' else 'rejected' end,
      'transaction_id',v_txn.id,'txn_no',v_txn.txn_no);
  end if;
  if v_amount is null or v_amount <= 0 or v_amount > 1000000000 then
    raise exception 'Kiasi cha malipo si sahihi' using errcode='P0001';
  end if;
  if v_method not in ('cash','cheque','bank_transfer','mobile_money','other') then
    raise exception 'Njia ya malipo si sahihi' using errcode='P0001';
  end if;
  if v_method in ('cheque','bank_transfer','mobile_money') and coalesce(btrim(p->>'reference_no'),'')='' then
    raise exception 'Namba ya kumbukumbu inahitajika kwa malipo haya' using errcode='P0001';
  end if;
  if num_nonnulls(v_person,v_family,v_unit) <> 1 then
    raise exception 'Chagua mlipaji mmoja kutoka kwenye rejista' using errcode='P0001';
  end if;

  select * into v_cat from public.contribution_categories
   where id=nullif(p->>'category_id','')::uuid and parish_id=v_parish and is_active;
  if v_cat.id is null or v_cat.kind='expense' then
    raise exception 'Chagua aina halali ya mchango' using errcode='P0001';
  end if;
  if nullif(p->>'campaign_id','') is not null then
    select * into v_campaign from public.campaigns
     where id=(p->>'campaign_id')::uuid and parish_id=v_parish;
    if v_campaign.id is null or v_campaign.category_id<>v_cat.id or v_campaign.status='closed' then
      raise exception 'Kampeni haipo, imefungwa au haiendani na mchango' using errcode='P0001';
    end if;
  end if;
  if v_cat.uses_period_month then
    v_period := date_trunc('month', coalesce(nullif(p->>'period_month','')::date, v_date))::date;
  end if;
  v_fy := public.assert_period_open(v_parish, v_date);
  select * into v_attr from public.resolve_attribution(v_person,v_family,v_unit);
  v_scope := coalesce(v_attr.jumuiya_id,v_attr.kigango_id,v_unit);

  select exists(
    select 1 from public.parish_user_roles ur
    join public.parish_roles pr on pr.code=ur.role_code
    where ur.user_id=auth.uid() and ur.role_code in ('jumuiya_leader','kigango_leader')
      and ur.org_unit_id is not null and public.has_perm('finance.submit_payment',v_scope)
  ) into v_is_leader;

  if v_is_leader then
    if v_scope is null or not public.has_perm('finance.submit_payment',v_scope) then
      raise exception 'Malipo haya yako nje ya eneo lako la uongozi' using errcode='42501';
    end if;
  else
    if v_my_person is null or v_person is distinct from v_my_person
       and not (v_family is not null and v_family=public.my_family_id()
         and exists(select 1 from public.family_access_grants g where g.parishioner_id=v_my_person
           and g.family_id=v_family and g.status='active'))
       and not (v_person is not null and v_family is null
         and exists(select 1 from public.parishioners member
           join public.family_access_grants g on g.family_id=member.family_id and g.parishioner_id=v_my_person and g.status='active'
          where member.id=v_person and member.family_id=public.my_family_id() and member.membership_status='active')) then
      raise exception 'Unaweza kuwasilisha malipo yako au ya familia uliyoidhinishwa kuiwakilisha tu' using errcode='42501';
    end if;
    if v_unit is not null then raise exception 'Muumini binafsi hawezi kuwasilisha malipo ya kitengo' using errcode='42501'; end if;
  end if;

  if v_campaign.id is not null then
    select * into v_pledge from public.pledges
     where campaign_id=v_campaign.id and status='active'
       and ((v_person is not null and parishioner_id=v_person)
         or (v_family is not null and family_id=v_family)
         or (v_person is null and v_family is null and org_unit_id=v_unit))
     order by (parishioner_id is not null) desc,(family_id is not null) desc limit 1;
  end if;
  v_payer := coalesce(
    (select full_name from public.parishioners where id=v_person),
    (select family_name from public.families where id=v_family),
    (select name from public.org_units where id=v_unit)
  );
  if v_payer is null then raise exception 'Mlipaji hayupo kwenye rejista' using errcode='P0001'; end if;

  if not coalesce((p->>'confirm_duplicate')::boolean,false) then
    select * into v_dup from public.finance_transactions t
     where t.parish_id=v_parish and t.kind='income' and t.sign=1 and t.status<>'rejected'
       and t.category_id=v_cat.id and t.amount=v_amount and t.txn_date=v_date
       and t.parishioner_id is not distinct from v_person
       and t.family_id is not distinct from v_attr.family_id
       and t.org_unit_id is not distinct from coalesce(v_unit,v_attr.org_unit_id)
       and t.period_month is not distinct from v_period
       and lower(coalesce(t.payer_name,''))=lower(v_payer)
     limit 1;
    if v_dup.id is not null then
      return jsonb_build_object('status','possible_duplicate','existing_transaction_id',v_dup.id,
        'existing_txn_no',v_dup.txn_no,'message','Malipo kama haya yanaonekana tayari. Hakiki kama hili ni malipo mapya.');
    end if;
  end if;

  insert into public.finance_transactions (
    parish_id,idempotency_key,kind,amount,status,txn_date,financial_year_id,period_month,
    category_id,campaign_id,pledge_id,fund_id,money_account_id,parishioner_id,family_id,
    org_unit_id,jumuiya_id,kigango_id,payer_name,payment_method,reference_no,description,recorded_by
  ) values (
    v_parish,v_key,'income',v_amount,'pending',v_date,v_fy,v_period,
    v_cat.id,v_campaign.id,v_pledge.id,v_cat.fund_id,
    public.money_account_for(v_parish,v_method,null),v_person,v_attr.family_id,
    coalesce(v_unit,v_attr.org_unit_id),v_attr.jumuiya_id,v_attr.kigango_id,v_payer,v_method,
    nullif(btrim(p->>'reference_no'),''),nullif(btrim(p->>'description'),''),auth.uid()
  ) returning * into v_txn;
  if v_pledge.id is not null then
    insert into public.payment_allocations(transaction_id,pledge_id,amount)
    values(v_txn.id,v_pledge.id,v_amount);
  end if;
  insert into public.approval_requests(parish_id,request_type,transaction_id,requested_by)
  values(v_parish,'payment_submission',v_txn.id,auth.uid()) returning id into v_req;
  insert into public.audit_log(actor_id,action,table_name,row_id,new_data)
  values(auth.uid(),'submit_payment_for_review','finance_transactions',v_txn.id::text,to_jsonb(v_txn));
  return jsonb_build_object('status','pending_review','transaction_id',v_txn.id,'txn_no',v_txn.txn_no,'approval_id',v_req);
end $$;

-- source: migration/20261123_53_family_payment_batches.sql
-- A single external receipt can contain several contribution categories and recipients.
-- Each line remains a normal pending ledger transaction, but shares one batch id.
create index if not exists finance_transactions_batch_id_idx
  on public.finance_transactions(batch_id) where batch_id is not null;

-- source: migration/20261123_53_family_payment_batches.sql
create or replace function public.submit_payment_batch_for_review(p jsonb)
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  v_batch uuid := nullif(p->>'idempotency_key','')::uuid;
  v_lines jsonb := p->'lines'; v_line jsonb; v_result jsonb;
  v_ids uuid[] := '{}'; v_requests uuid[] := '{}'; v_id uuid;
  v_idx bigint; v_total numeric(14,2):=0; v_sum numeric(14,2):=0;
  v_existing int; v_status text;
begin
  if auth.uid() is null or v_batch is null then raise exception 'Ingia na anza ombi jipya' using errcode='42501'; end if;
  if jsonb_typeof(v_lines)<>'array' or jsonb_array_length(v_lines)<1 or jsonb_array_length(v_lines)>20 then
    raise exception 'Weka angalau mstari mmoja (isiyozidi 20)' using errcode='P0001';
  end if;
  if coalesce(p->>'payment_method','cash') not in ('cash','cheque','bank_transfer','mobile_money','other') then
    raise exception 'Njia ya malipo si sahihi' using errcode='P0001';
  end if;
  for v_line,v_idx in select value,ordinality from jsonb_array_elements(v_lines) with ordinality loop
    if coalesce(nullif(v_line->>'amount','')::numeric,0)<=0 then raise exception 'Kila mstari uwe na kiasi zaidi ya sifuri' using errcode='P0001'; end if;
    v_sum:=v_sum+round((v_line->>'amount')::numeric,2);
  end loop;
  v_total:=round(coalesce(nullif(p->>'amount','')::numeric,v_sum),2);
  if v_total<=0 or v_total>1000000000 then raise exception 'Jumla ya risiti si sahihi' using errcode='P0001'; end if;
  if v_sum<>v_total then raise exception 'Jumla ya mistari (%) lazima ilingane na risiti (%)',v_sum,v_total using errcode='P0001'; end if;
  if exists(select 1 from public.finance_transactions where batch_id=v_batch) then
    if exists(select 1 from public.finance_transactions where batch_id=v_batch and (recorded_by<>auth.uid() or status<>'pending')) then
      raise exception 'Ombi hili la malipo limeshashughulikiwa' using errcode='P0001';
    end if;
    select array_agg(id order by txn_no) into v_ids from public.finance_transactions where batch_id=v_batch;
    select array_agg(ar.id order by t.txn_no) into v_requests from public.finance_transactions t join public.approval_requests ar on ar.transaction_id=t.id and ar.status='pending'
      where t.batch_id=v_batch and ar.request_type='payment_submission';
    return jsonb_build_object('status','pending_review','batch_id',v_batch,'transaction_ids',to_jsonb(v_ids),'approval_ids',to_jsonb(v_requests),'count',cardinality(v_ids));
  end if;
  -- Let the existing external-reference guard recognise all lines as one bank/mobile payment.
  perform set_config('minga.batch_id',v_batch::text,true);
  for v_line,v_idx in select value,ordinality from jsonb_array_elements(v_lines) with ordinality loop
    v_result:=public.submit_payment_for_review(
      (p - 'lines' - 'amount' - 'idempotency_key' - 'confirm_duplicate') || v_line ||
      jsonb_build_object('idempotency_key',md5(v_batch::text||':'||v_idx)::uuid,
        'confirm_duplicate',coalesce((p->>'confirm_duplicate')::boolean,false)));
    if v_result->>'status'='possible_duplicate' then
      raise exception 'Huenda kuna mstari unaorudiwa. Hakiki rekodi iliyopo kisha tuma tena ukithibitisha kuwa malipo ni mapya.' using errcode='P0001';
    end if;
    if v_result->>'status'<>'pending_review' then raise exception 'Mstari haujawekwa kwenye foleni ya uhakiki' using errcode='P0001'; end if;
    v_id:=(v_result->>'transaction_id')::uuid;
    v_ids:=array_append(v_ids,v_id);
    v_requests:=array_append(v_requests,(v_result->>'approval_id')::uuid);
  end loop;
  update public.finance_transactions set batch_id=v_batch where id=any(v_ids) and recorded_by=auth.uid() and status='pending';
  perform set_config('minga.batch_id','',true);
  return jsonb_build_object('status','pending_review','batch_id',v_batch,'transaction_ids',to_jsonb(v_ids),'approval_ids',to_jsonb(v_requests),'count',cardinality(v_ids),'total',v_total);
end $$;

-- source: migration/20261123_53_family_payment_batches.sql
-- One review decision applies to every category/recipient line in the receipt batch.
create or replace function public.decide_payment_submission_batch(p_batch uuid,p_approve boolean,p_note text default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare r record; v_results jsonb:='[]'::jsonb; v_one jsonb; v_count int:=0;
begin
  if not public.has_perm('finance.approve',null) then raise exception 'Huna ruhusa ya kuidhinisha' using errcode='42501'; end if;
  if p_batch is null then raise exception 'Kundi la malipo halipo' using errcode='P0001'; end if;
  if not p_approve and coalesce(length(btrim(p_note)),0)<3 then raise exception 'Andika sababu ya kukataa kundi hili la malipo' using errcode='P0001'; end if;
  if not exists(select 1 from public.finance_transactions where batch_id=p_batch and status='pending') then
    raise exception 'Hakuna malipo yanayosubiri katika kundi hili' using errcode='P0001';
  end if;
  perform set_config('minga.approving_batch',p_batch::text,true);
  for r in select ar.id from public.finance_transactions t join public.approval_requests ar on ar.transaction_id=t.id
    where t.batch_id=p_batch and t.status='pending' and ar.request_type='payment_submission' and ar.status='pending' order by t.txn_no for update of ar loop
    v_one:=public.decide_approval(r.id,p_approve,p_note);
    v_results:=v_results||jsonb_build_array(v_one); v_count:=v_count+1;
  end loop;
  if v_count=0 then raise exception 'Maombi yote ya kundi hili yamekwishaamuliwa' using errcode='P0001'; end if;
  perform set_config('minga.approving_batch','',true);
  return jsonb_build_object('status',case when p_approve then 'approved' else 'rejected' end,'batch_id',p_batch,'count',v_count,'results',v_results);
end $$;

-- source: migration/20261123_53_family_payment_batches.sql
-- Members with an approved family representative grant can see family members' posted gifts.
create or replace function public.my_family_is_representative()
returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from public.parishioners self join public.family_access_grants g
    on g.parishioner_id=self.id and g.family_id=self.family_id and g.status='active'
    where self.profile_id=auth.uid() and self.membership_status='active')
$$;

-- source: migration/20261123_53_family_payment_batches.sql
create or replace function public.member_jumuiya_contributions(p_year int default extract(year from current_date)::int)
returns jsonb language plpgsql stable security definer set search_path=public as $$
declare v_person public.parishioners; v_jum uuid; v_rows jsonb;
begin
  select * into v_person from public.parishioners where profile_id=auth.uid() and membership_status='active';
  if v_person.id is null or not exists(select 1 from public.profiles where id=auth.uid() and status='active') then
    raise exception 'Akaunti ya muumini haijaunganishwa' using errcode='42501';
  end if;
  select coalesce(v_person.jumuiya_id,f.jumuiya_id) into v_jum from public.families f where f.id=v_person.family_id;
  if v_jum is null then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(jsonb_build_object('campaign_id',x.campaign_id,'campaign_name',x.campaign_name,'category_name',x.category_name,
    'target',x.target,'pledged',x.pledged,'paid',x.paid,'collected',x.collected,'balance',x.balance,'pct',x.pct) order by x.campaign_name),'[]'::jsonb)
    into v_rows from public.unit_contributions(p_year,v_jum) x;
  v_rows:=v_rows||jsonb_build_array(jsonb_build_object('campaign_name','Zaka','category_name','Zaka','target',0,'pledged',0,
    'paid',(select coalesce(sum(t.net_amount),0) from public.finance_transactions t join public.contribution_categories c on c.id=t.category_id
      where t.status='posted' and t.kind='income' and c.kind='zaka' and t.txn_date>=make_date(p_year,1,1)
        and t.txn_date<make_date(p_year+1,1,1) and coalesce(t.org_unit_id,t.jumuiya_id)=v_jum),
    'collected',(select coalesce(sum(t.net_amount),0) from public.finance_transactions t join public.contribution_categories c on c.id=t.category_id
      where t.status='posted' and t.kind='income' and c.kind='zaka' and t.txn_date>=make_date(p_year,1,1)
        and t.txn_date<make_date(p_year+1,1,1) and coalesce(t.org_unit_id,t.jumuiya_id)=v_jum),'balance',0,'pct',null));
  return v_rows;
end $$;

-- source: migration/20261123_53_family_payment_batches.sql
-- Prevent a client from approving only one line of a multi-line receipt.
create or replace function public.decide_approval(p_request uuid,p_approve boolean,p_note text default null)
returns jsonb language plpgsql security definer set search_path=public as $$
declare a public.approval_requests; t public.finance_transactions; f public.funds; v_avail numeric; v_receipt public.receipts;
begin
  select * into a from public.approval_requests where id=p_request for update;
  if a.id is null or a.status<>'pending' then raise exception 'Ombi halipo au limeshaamuliwa' using errcode='P0001'; end if;
  if not public.has_perm('finance.approve',null) then raise exception 'Huna ruhusa ya kuidhinisha' using errcode='42501'; end if;
  if a.requested_by=auth.uid() then raise exception 'Huwezi kuidhinisha ombi lako mwenyewe' using errcode='42501'; end if;
  select * into t from public.finance_transactions where id=a.transaction_id for update;
  if a.request_type='payment_submission' then
    if t.kind<>'income' or t.status<>'pending' then raise exception 'Malipo hayapo kwenye foleni ya idhini' using errcode='P0001'; end if;
    if t.batch_id is not null and current_setting('minga.approving_batch',true) is distinct from t.batch_id::text then
      raise exception 'Risiti hii imegawanywa; idhinisha au kataa kundi zima' using errcode='P0001';
    end if;
    if p_approve and not exists(select 1 from public.transaction_attachments where transaction_id=t.id) then
      raise exception 'Malipo hayawezi kuidhinishwa bila risiti ya uthibitisho' using errcode='P0001';
    end if;
    if not p_approve and coalesce(length(btrim(p_note)),0)<3 then
      raise exception 'Andika sababu ya kukataa malipo' using errcode='P0001';
    end if;
  end if;
  if p_approve then
    perform public.assert_period_open(t.parish_id,t.txn_date);
    select * into f from public.funds where id=t.fund_id;
    if t.kind='expense' and f.is_restricted then
      select coalesce(sum(net_amount) filter(where kind='income'),0)-coalesce(sum(net_amount) filter(where kind='expense'),0)
       into v_avail from public.finance_transactions where fund_id=f.id and status='posted';
      if t.amount>v_avail then raise exception 'Mfuko maalumu % hauna fedha za kutosha (salio % < %)',f.name,v_avail,t.amount using errcode='P0001'; end if;
    end if;
    update public.finance_transactions set status='posted',approved_by=auth.uid(),posted_at=now() where id=t.id;
    perform public.write_journal(t.id);
    if a.request_type='payment_submission' then v_receipt:=public.issue_receipt(t.id,null); end if;
  else
    update public.finance_transactions set status='rejected',approved_by=auth.uid() where id=t.id;
  end if;
  update public.approval_requests set status=case when p_approve then 'approved' else 'rejected' end,
    decided_by=auth.uid(),decided_at=now(),decision_note=nullif(btrim(p_note),'') where id=a.id;
  insert into public.audit_log(actor_id,action,table_name,row_id,note)
  values(auth.uid(),case when p_approve then 'approve' else 'reject' end,'approval_requests',a.id::text,p_note);
  return jsonb_build_object('status',case when p_approve then 'approved' else 'rejected' end,
    'transaction_id',t.id,'receipt_id',v_receipt.id,'receipt_no',v_receipt.receipt_no);
end $$;

-- source: migration/20261123_54_dynamic_contribution_targets.sql
-- Let community totals come from the amount manually entered or from lower-level pledges.
alter table public.campaign_targets add column if not exists target_source text not null default 'manual';

-- source: migration/20261123_54_dynamic_contribution_targets.sql
alter table public.campaign_targets drop constraint if exists campaign_targets_target_source_check;

-- source: migration/20261123_54_dynamic_contribution_targets.sql
alter table public.campaign_targets add constraint campaign_targets_target_source_check check(target_source in ('manual','families','parishioners'));

-- source: migration/20261123_54_dynamic_contribution_targets.sql
create or replace function public.campaign_target_source_sum(p_campaign uuid,p_unit uuid,p_source text)
returns numeric language sql stable security definer set search_path=public as $$
  select coalesce(sum(pl.amount),0)::numeric(14,2)
    from public.pledges pl
    left join public.families f on f.id=pl.family_id
    left join public.parishioners m on m.id=pl.parishioner_id
   where pl.campaign_id=p_campaign and pl.status='active'
     and ((p_source='families' and pl.family_id is not null and coalesce(pl.jumuiya_id,f.jumuiya_id)=p_unit)
       or (p_source='parishioners' and pl.parishioner_id is not null and coalesce(pl.jumuiya_id,m.jumuiya_id)=p_unit))
$$;

-- source: migration/20261123_54_dynamic_contribution_targets.sql
create or replace function public.refresh_campaign_target_source(p_campaign uuid,p_unit uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
  update public.campaign_targets ct set fixed_amount=public.campaign_target_source_sum(ct.campaign_id,ct.org_unit_id,ct.target_source)
   where ct.campaign_id=p_campaign and ct.org_unit_id=p_unit and ct.target_source in ('families','parishioners');
end $$;

-- source: migration/20261123_54_dynamic_contribution_targets.sql
create or replace function public.campaign_target_source_rules()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.target_source in ('families','parishioners') then
    new.basis:='fixed';
    new.fixed_amount:=public.campaign_target_source_sum(new.campaign_id,new.org_unit_id,new.target_source);
    new.unit_count:=null; new.unit_rate:=null;
  end if;
  return new;
end $$;

-- source: migration/20261123_54_dynamic_contribution_targets.sql
drop trigger if exists campaign_target_source_rules on public.campaign_targets;

-- source: migration/20261123_54_dynamic_contribution_targets.sql
create trigger campaign_target_source_rules before insert or update of campaign_id,org_unit_id,target_source,fixed_amount,basis on public.campaign_targets
for each row execute function public.campaign_target_source_rules();

-- source: migration/20261123_54_dynamic_contribution_targets.sql
create or replace function public.pledges_refresh_campaign_target_source()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if tg_op in ('UPDATE','DELETE') then perform public.refresh_campaign_target_source(old.campaign_id,coalesce(old.jumuiya_id,old.org_unit_id)); end if;
  if tg_op in ('INSERT','UPDATE') then perform public.refresh_campaign_target_source(new.campaign_id,coalesce(new.jumuiya_id,new.org_unit_id)); end if;
  return null;
end $$;

-- source: migration/20261123_54_dynamic_contribution_targets.sql
drop trigger if exists pledges_refresh_campaign_target_source on public.pledges;

-- source: migration/20261123_54_dynamic_contribution_targets.sql
create trigger pledges_refresh_campaign_target_source after insert or update or delete on public.pledges
for each row execute function public.pledges_refresh_campaign_target_source();

-- source: migration/20261123_54_dynamic_contribution_targets.sql
create or replace function public.set_unit_target(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_unit public.org_units; v_cat public.contribution_categories; v_camp public.campaigns;
  v_year int; v_name text; v_amount numeric; v_id uuid; v_old public.campaign_targets;
  v_target_source text := coalesce(nullif(p->>'target_source',''),'manual');
  v_self_assessed boolean := coalesce((p->>'self_assessed')::boolean, false);
begin
  select * into v_unit from public.org_units where id = (p->>'org_unit_id')::uuid;
  if v_unit.id is null or v_unit.unit_type not in ('jumuiya', 'kigango', 'group') then
    raise exception 'Chagua jumuiya au kigango' using errcode = 'P0001';
  end if;
  if not public.has_perm('finance.pledge', v_unit.id) then
    raise exception 'Huna ruhusa ya kupangia michango kwa %', v_unit.name using errcode = '42501';
  end if;
  if p->>'campaign_id' is not null then
    select * into v_camp from public.campaigns where id = (p->>'campaign_id')::uuid and parish_id = v_unit.parish_id;
    if v_camp.id is null then raise exception 'Mchango haupo' using errcode = 'P0001'; end if;
  else
    select * into v_cat from public.contribution_categories where id = (p->>'category_id')::uuid and parish_id = v_unit.parish_id;
    if v_cat.id is null or v_cat.kind in ('zaka', 'expense') then raise exception 'Chagua aina ya mchango' using errcode = 'P0001'; end if;
    v_year := coalesce((p->>'year')::int, extract(year from current_date)::int);
    v_name := coalesce(nullif(trim(p->>'name'), ''), v_cat.name_sw || ' ' || v_year);
    select * into v_camp from public.campaigns
     where parish_id = v_unit.parish_id and category_id = v_cat.id and campaign_year = v_year and lower(name) = lower(v_name);
    if v_camp.id is null then
      insert into public.campaigns (parish_id, category_id, financial_year_id, campaign_year, name, starts_on, ends_on,
                                    giver_level, amount_mode, frequency)
      values (v_unit.parish_id, v_cat.id,
              (select id from public.financial_years where parish_id = v_unit.parish_id and label = v_year::text),
              v_year, v_name, make_date(v_year, 1, 1), make_date(v_year, 12, 31), 'jumuiya',
              case when v_self_assessed then 'free' else 'assigned' end, 'yearly')
      returning * into v_camp;
    end if;
  end if;
  v_target_source := coalesce(nullif(p->>'target_source',''),'manual');
  if v_target_source not in ('manual','families','parishioners') then raise exception 'Chagua chanzo cha jumla ya mgao' using errcode='P0001'; end if;
  if v_self_assessed and v_target_source<>'manual' then raise exception 'Mgao wa hiari hauchanganywi na chanzo cha jumla' using errcode='P0001'; end if;
  v_amount := coalesce(nullif(p->>'amount', '')::numeric, 0);
  if v_self_assessed then v_amount := 0; end if;
  select * into v_old from public.campaign_targets where campaign_id = v_camp.id and org_unit_id = v_unit.id;
  if v_amount = 0 and not v_self_assessed and v_target_source='manual' then
    if v_old.id is not null then
      delete from public.campaign_targets where id = v_old.id;
      insert into public.audit_log (actor_id, action, table_name, row_id, old_data)
      values (auth.uid(), 'remove_unit_target', 'campaign_targets', v_old.id::text, to_jsonb(v_old));
    end if;
    return jsonb_build_object('status', 'removed', 'campaign_id', v_camp.id);
  end if;
  if v_amount < 0 then raise exception 'Kiasi si sahihi' using errcode = 'P0001'; end if;
  insert into public.campaign_targets (campaign_id, org_unit_id, basis, fixed_amount, starts_on, due_on, notes, created_by, self_assessed, target_source)
  values (v_camp.id, v_unit.id, 'fixed', v_amount, (p->>'starts_on')::date, (p->>'due_on')::date, nullif(p->>'notes', ''), auth.uid(), v_self_assessed, v_target_source)
  on conflict (campaign_id, org_unit_id) do update
     set basis = 'fixed', fixed_amount = excluded.fixed_amount, unit_count = null, unit_rate = null,
         starts_on = excluded.starts_on, due_on = excluded.due_on, notes = excluded.notes,
         self_assessed = excluded.self_assessed, target_source = excluded.target_source
  returning id into v_id;
  insert into public.audit_log (actor_id, action, table_name, row_id, old_data, new_data)
  values (auth.uid(), 'set_unit_target', 'campaign_targets', v_id::text, to_jsonb(v_old), p);
  return jsonb_build_object('status', 'saved', 'campaign_id', v_camp.id, 'target_id', v_id, 'self_assessed', v_self_assessed);
end $$;

-- source: migration/20261129_53_family_sacraments_attendance.sql
-- Family numbering, explicit membership states, attendance groups and sacraments.
-- Family identifiers and financial history remain attached to stable family IDs.

-- Distinguish a person who left the Catholic church from other inactive states.
alter table public.parishioners drop constraint if exists parishioners_membership_status_check;

-- source: migration/20261129_53_family_sacraments_attendance.sql
alter table public.parishioners add constraint parishioners_membership_status_check
  check (membership_status in ('active','inactive','moved','deceased','removed','left_church'));

-- source: migration/20261129_53_family_sacraments_attendance.sql
-- Families keep stable codes; new codes are sequential within each jumuiya.
-- Backfill only blank codes, starting after the highest existing numeric code.
with existing as (
  select parish_id,jumuiya_id,coalesce(max(family_code::numeric) filter(where family_code ~ '^[0-9]+$'),0) as max_code
  from public.families group by parish_id,jumuiya_id
), missing as (
  select f.id,e.max_code + row_number() over(partition by f.parish_id,f.jumuiya_id order by f.created_at,f.id) as next_code
  from public.families f join existing e on e.parish_id=f.parish_id and e.jumuiya_id is not distinct from f.jumuiya_id
  where nullif(btrim(f.family_code),'') is null
)
update public.families f set family_code=case when length(m.next_code::text)<2 then lpad(m.next_code::text,2,'0') else m.next_code::text end
from missing m where m.id=f.id;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create or replace function public.assign_family_code()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_next bigint;
begin
  if nullif(btrim(new.family_code),'') is not null then
    new.family_code:=btrim(new.family_code);
    return new;
  end if;
  perform pg_advisory_xact_lock(hashtextextended(new.parish_id::text||':'||coalesce(new.jumuiya_id::text,'parish'),0));
  select coalesce(max(family_code::numeric),0)+1 into v_next
  from public.families
  where parish_id=new.parish_id and jumuiya_id is not distinct from new.jumuiya_id
    and family_code ~ '^[0-9]+$';
  new.family_code:=case when length(v_next::text)<2 then lpad(v_next::text,2,'0') else v_next::text end;
  return new;
end $$;

-- source: migration/20261129_53_family_sacraments_attendance.sql
drop trigger if exists families_assign_code on public.families;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create trigger families_assign_code before insert on public.families
  for each row execute function public.assign_family_code();

-- source: migration/20261129_53_family_sacraments_attendance.sql
-- Keep visible numeric family numbers compact after a family is removed.
-- Reordering codes does not change family IDs or their linked financial history.
create or replace function public.resequence_family_codes_after_delete()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_family record; v_next bigint:=0;
begin
  perform pg_advisory_xact_lock(hashtextextended(old.parish_id::text||':'||coalesce(old.jumuiya_id::text,'parish'),0));
  update public.families f set family_code='__reseq__'||f.id::text
  where f.parish_id=old.parish_id and f.jumuiya_id is not distinct from old.jumuiya_id
    and f.family_code ~ '^[0-9]+$';
  for v_family in
    select f.id from public.families f
    where f.parish_id=old.parish_id and f.jumuiya_id is not distinct from old.jumuiya_id
      and left(f.family_code,9)='__reseq__'
    order by f.created_at,f.id
  loop
    v_next:=v_next+1;
    update public.families set family_code=case when length(v_next::text)<2 then lpad(v_next::text,2,'0') else v_next::text end where id=v_family.id;
  end loop;
  return old;
end $$;

-- source: migration/20261129_53_family_sacraments_attendance.sql
drop trigger if exists families_resequence_after_delete on public.families;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create trigger families_resequence_after_delete after delete on public.families
  for each row execute function public.resequence_family_codes_after_delete();

-- source: migration/20261129_53_family_sacraments_attendance.sql
-- Parish-level record of a family church marriage.
alter table public.families add column if not exists catholic_marriage_status text not null default 'unknown'
  check (catholic_marriage_status in ('unknown','yes','no'));

-- source: migration/20261129_53_family_sacraments_attendance.sql
alter table public.families add column if not exists catholic_marriage_on date;

-- source: migration/20261129_53_family_sacraments_attendance.sql
alter table public.families add column if not exists catholic_marriage_parish text;

-- source: migration/20261129_53_family_sacraments_attendance.sql
-- One current record per person and sacrament; absent rows mean not yet recorded.
create table if not exists public.parishioner_sacraments (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null references public.parishes(id) on delete cascade,
  jumuiya_id uuid references public.org_units(id) on delete set null,
  parishioner_id uuid not null references public.parishioners(id) on delete cascade,
  sacrament_code text not null check (sacrament_code in ('baptism','first_communion','confirmation')),
  received_on date,
  celebration_parish text,
  certificate_no text,
  notes text,
  recorded_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(parishioner_id,sacrament_code)
);

-- source: migration/20261129_53_family_sacraments_attendance.sql
create index if not exists parishioner_sacraments_scope_idx
  on public.parishioner_sacraments(parish_id,jumuiya_id,sacrament_code);

-- source: migration/20261129_53_family_sacraments_attendance.sql
create index if not exists parishioner_sacraments_person_idx
  on public.parishioner_sacraments(parishioner_id);

-- source: migration/20261129_53_family_sacraments_attendance.sql
create or replace function public.guard_parishioner_sacrament()
returns trigger language plpgsql security definer set search_path=public,auth as $$
declare v_person public.parishioners;
begin
  if auth.uid() is null then raise exception 'Ingia kwenye mfumo kwanza' using errcode='42501'; end if;
  select * into v_person from public.parishioners where id=new.parishioner_id and membership_status='active';
  if v_person.id is null then raise exception 'Chagua muumini hai kwenye rejista' using errcode='22023'; end if;
  if not public.has_perm('registry.write',coalesce(v_person.jumuiya_id,(select f.jumuiya_id from public.families f where f.id=v_person.family_id))) then
    raise exception 'Huna ruhusa ya kurekodi sakramenti katika eneo hili' using errcode='42501';
  end if;
  new.parish_id:=v_person.parish_id;
  new.jumuiya_id:=coalesce(v_person.jumuiya_id,(select f.jumuiya_id from public.families f where f.id=v_person.family_id));
  new.recorded_by:=auth.uid();
  new.updated_at:=now();
  return new;
end $$;

-- source: migration/20261129_53_family_sacraments_attendance.sql
drop trigger if exists parishioner_sacraments_guard on public.parishioner_sacraments;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create trigger parishioner_sacraments_guard before insert or update on public.parishioner_sacraments
  for each row execute function public.guard_parishioner_sacrament();

-- source: migration/20261129_53_family_sacraments_attendance.sql
drop trigger if exists parishioner_sacraments_touch on public.parishioner_sacraments;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create trigger parishioner_sacraments_touch before update on public.parishioner_sacraments
  for each row execute function public.touch_updated_at();

-- source: migration/20261129_53_family_sacraments_attendance.sql
-- Extend the existing attendance summary with fields used to group the roster.
drop function if exists public.attendance_summary(uuid,int);

-- source: migration/20261129_53_family_sacraments_attendance.sql
create function public.attendance_summary(p_unit uuid,p_year int)
returns table (parishioner_id uuid,full_name text,family_id uuid,gender text,birth_year int,relationship text,
  sessions int,present int,excused int,absent int,rate numeric)
language sql stable security invoker set search_path=public as $$
  with s as (
    select id from public.attendance_sessions
    where org_unit_id=p_unit and extract(year from held_on)=p_year
  )
  select p.id,p.full_name,p.family_id,p.gender,p.birth_year,p.relationship,
    (select count(*) from s)::int,
    count(*) filter(where m.status='present')::int,
    count(*) filter(where m.status='excused')::int,
    ((select count(*) from s)-count(*) filter(where m.status in ('present','excused')))::int,
    case when (select count(*) from s)=0 then null
      else round(100.0*count(*) filter(where m.status='present')/(select count(*) from s),0) end
  from public.parishioners p
  left join public.attendance_marks m on m.parishioner_id=p.id and m.session_id in(select id from s)
  where p.jumuiya_id=p_unit and p.membership_status='active'
  group by p.id order by p.full_name
$$;

-- source: migration/20261130_55_sacrament_sequence.sql
-- Require the agreed sacrament sequence and connect family marriage status to
-- the current family head's completed sacrament record.

create or replace function public.guard_parishioner_sacrament()
returns trigger language plpgsql security definer set search_path=public,auth as $$
declare v_person public.parishioners; v_jumuiya uuid;
begin
  if auth.uid() is null then raise exception 'Ingia kwenye mfumo kwanza' using errcode='42501'; end if;
  select * into v_person from public.parishioners where id=new.parishioner_id and membership_status='active';
  if v_person.id is null then raise exception 'Chagua muumini hai kwenye rejista' using errcode='22023'; end if;
  select coalesce(v_person.jumuiya_id,f.jumuiya_id) into v_jumuiya
    from public.families f where f.id=v_person.family_id;
  v_jumuiya:=coalesce(v_jumuiya,v_person.jumuiya_id);
  if not public.has_perm('registry.write',v_jumuiya) then
    raise exception 'Huna ruhusa ya kurekodi sakramenti katika eneo hili' using errcode='42501';
  end if;
  if new.sacrament_code='first_communion' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='baptism'
  ) then raise exception 'Rekodi kwanza Ubatizo kabla ya Komunio ya Kwanza' using errcode='23514'; end if;
  if new.sacrament_code='confirmation' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='first_communion'
  ) then raise exception 'Rekodi kwanza Komunio ya Kwanza kabla ya Kipaimara' using errcode='23514'; end if;
  if new.sacrament_code='confirmation' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='baptism'
  ) then raise exception 'Rekodi kwanza Ubatizo kabla ya Kipaimara' using errcode='23514'; end if;
  new.parish_id:=v_person.parish_id;
  new.jumuiya_id:=v_jumuiya;
  new.recorded_by:=auth.uid();
  new.updated_at:=now();
  return new;
end $$;

-- source: migration/20261130_55_sacrament_sequence.sql
create or replace function public.guard_sacrament_delete_sequence()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if old.sacrament_code='baptism' and exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=old.parishioner_id and s.sacrament_code in ('first_communion','confirmation')
  ) then raise exception 'Ondoa kwanza Komunio ya Kwanza na Kipaimara kabla ya Ubatizo' using errcode='23514'; end if;
  if old.sacrament_code='first_communion' and exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=old.parishioner_id and s.sacrament_code='confirmation'
  ) then raise exception 'Ondoa kwanza Kipaimara kabla ya Komunio ya Kwanza' using errcode='23514'; end if;
  if old.sacrament_code='baptism' and exists(
    select 1 from public.families f where f.head_parishioner_id=old.parishioner_id and f.catholic_marriage_status='yes'
  ) then raise exception 'Badili kwanza hali ya ndoa ya familia kabla ya kuondoa Ubatizo wa mkuu wa familia' using errcode='23514'; end if;
  return old;
end $$;

-- source: migration/20261130_55_sacrament_sequence.sql
drop trigger if exists parishioner_sacrament_delete_sequence on public.parishioner_sacraments;

-- source: migration/20261130_55_sacrament_sequence.sql
create trigger parishioner_sacrament_delete_sequence before delete on public.parishioner_sacraments
  for each row execute function public.guard_sacrament_delete_sequence();

-- source: migration/20261130_55_sacrament_sequence.sql
create or replace function public.guard_family_marriage_sequence()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.catholic_marriage_status='yes' then
    if new.head_parishioner_id is null then
      raise exception 'Chagua mkuu wa familia kabla ya kurekodi ndoa ya Kanisa' using errcode='23514';
    end if;
    if not exists(select 1 from public.parishioners p where p.id=new.head_parishioner_id and p.family_id=new.id and p.membership_status='active') then
      raise exception 'Mkuu wa familia aliyechaguliwa hayupo kwenye familia hii' using errcode='23514';
    end if;
    if not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='baptism')
      or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='first_communion')
      or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='confirmation') then
      raise exception 'Rekodi kwanza Ubatizo, Komunio ya Kwanza na Kipaimara vya mkuu wa familia kabla ya ndoa ya Kanisa' using errcode='23514';
    end if;
  end if;
  return new;
end $$;

-- source: migration/20261130_55_sacrament_sequence.sql
drop trigger if exists families_marriage_sequence_guard on public.families;

-- source: migration/20261130_55_sacrament_sequence.sql
create trigger families_marriage_sequence_guard before insert or update of catholic_marriage_status,head_parishioner_id on public.families
  for each row execute function public.guard_family_marriage_sequence();

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
-- Ensure family church-marriage details and sacrament records are available.
-- Recording a church marriage requires the selected family head to have
-- Baptism, First Communion, and Confirmation recorded first.

alter table public.families add column if not exists catholic_marriage_status text not null default 'unknown';

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
alter table public.families add column if not exists catholic_marriage_on date;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
alter table public.families add column if not exists catholic_marriage_parish text;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
do $$ begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.families'::regclass and conname='families_catholic_marriage_status_check'
  ) then
    alter table public.families add constraint families_catholic_marriage_status_check
      check (catholic_marriage_status in ('unknown','yes','no'));
  end if;
end $$;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create table if not exists public.parishioner_sacraments (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null references public.parishes(id) on delete cascade,
  jumuiya_id uuid references public.org_units(id) on delete set null,
  parishioner_id uuid not null references public.parishioners(id) on delete cascade,
  sacrament_code text not null check (sacrament_code in ('baptism','first_communion','confirmation')),
  received_on date,
  celebration_parish text,
  certificate_no text,
  notes text,
  recorded_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(parishioner_id,sacrament_code)
);

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create index if not exists parishioner_sacraments_scope_idx
  on public.parishioner_sacraments(parish_id,jumuiya_id,sacrament_code);

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create index if not exists parishioner_sacraments_person_idx
  on public.parishioner_sacraments(parishioner_id);

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create or replace function public.guard_parishioner_sacrament()
returns trigger language plpgsql security definer set search_path=public,auth as $$
declare v_person public.parishioners; v_jumuiya uuid;
begin
  if auth.uid() is null then raise exception 'Ingia kwenye mfumo kwanza' using errcode='42501'; end if;
  select * into v_person from public.parishioners where id=new.parishioner_id and membership_status='active';
  if v_person.id is null then raise exception 'Chagua muumini hai kwenye rejista' using errcode='22023'; end if;
  select coalesce(v_person.jumuiya_id,f.jumuiya_id) into v_jumuiya
    from public.families f where f.id=v_person.family_id;
  v_jumuiya:=coalesce(v_jumuiya,v_person.jumuiya_id);
  if not public.has_perm('registry.write',v_jumuiya) then
    raise exception 'Huna ruhusa ya kurekodi sakramenti katika eneo hili' using errcode='42501';
  end if;
  if new.sacrament_code='first_communion' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='baptism'
  ) then raise exception 'Rekodi kwanza Ubatizo kabla ya Komunio ya Kwanza' using errcode='23514'; end if;
  if new.sacrament_code='confirmation' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='first_communion'
  ) then raise exception 'Rekodi kwanza Komunio ya Kwanza kabla ya Kipaimara' using errcode='23514'; end if;
  if new.sacrament_code='confirmation' and not exists(
    select 1 from public.parishioner_sacraments s where s.parishioner_id=new.parishioner_id and s.sacrament_code='baptism'
  ) then raise exception 'Rekodi kwanza Ubatizo kabla ya Kipaimara' using errcode='23514'; end if;
  new.parish_id:=v_person.parish_id;
  new.jumuiya_id:=v_jumuiya;
  new.recorded_by:=auth.uid();
  new.updated_at:=now();
  return new;
end $$;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
drop trigger if exists parishioner_sacraments_guard on public.parishioner_sacraments;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create trigger parishioner_sacraments_guard before insert or update on public.parishioner_sacraments
  for each row execute function public.guard_parishioner_sacrament();

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
drop trigger if exists parishioner_sacraments_touch on public.parishioner_sacraments;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create trigger parishioner_sacraments_touch before update on public.parishioner_sacraments
  for each row execute function public.touch_updated_at();

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create or replace function public.guard_family_marriage_sequence()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.catholic_marriage_status='yes' then
    if new.head_parishioner_id is null then
      raise exception 'Chagua mkuu wa familia kabla ya kurekodi ndoa ya Kanisa' using errcode='23514';
    end if;
    if not exists(select 1 from public.parishioners p where p.id=new.head_parishioner_id and p.family_id=new.id and p.membership_status='active') then
      raise exception 'Mkuu wa familia aliyechaguliwa hayupo kwenye familia hii' using errcode='23514';
    end if;
    if not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='baptism')
      or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='first_communion')
      or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=new.head_parishioner_id and s.sacrament_code='confirmation') then
      raise exception 'Rekodi kwanza Ubatizo, Komunio ya Kwanza na Kipaimara vya mkuu wa familia kabla ya ndoa ya Kanisa' using errcode='23514';
    end if;
  end if;
  return new;
end $$;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
drop trigger if exists families_marriage_sequence_guard on public.families;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create trigger families_marriage_sequence_guard before insert or update of catholic_marriage_status,head_parishioner_id on public.families
  for each row execute function public.guard_family_marriage_sequence();

-- source: migration/20261130_57_family_allocations_and_married_couple.sql
-- Explicit lower-level allocations for jumuiya contributions and couple-aware
-- church marriage records.

alter table public.families add column if not exists catholic_marriage_husband_id uuid;

-- source: migration/20261130_57_family_allocations_and_married_couple.sql
alter table public.families add column if not exists catholic_marriage_wife_id uuid;

-- source: migration/20261130_57_family_allocations_and_married_couple.sql
do $$ begin
  if not exists (select 1 from pg_constraint where conrelid='public.families'::regclass and conname='families_marriage_husband_fk') then
    alter table public.families add constraint families_marriage_husband_fk
      foreign key(catholic_marriage_husband_id) references public.parishioners(id);
  end if;
  if not exists (select 1 from pg_constraint where conrelid='public.families'::regclass and conname='families_marriage_wife_fk') then
    alter table public.families add constraint families_marriage_wife_fk
      foreign key(catholic_marriage_wife_id) references public.parishioners(id);
  end if;
end $$;

-- source: migration/20261130_57_family_allocations_and_married_couple.sql
create or replace function public.guard_family_marriage_sequence()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_husband public.parishioners; v_wife public.parishioners;
begin
  if new.catholic_marriage_status='yes' then
    if new.catholic_marriage_husband_id is null or new.catholic_marriage_wife_id is null
       or new.catholic_marriage_husband_id=new.catholic_marriage_wife_id then
      raise exception 'Chagua mume na mke kutoka kwenye familia hii' using errcode='23514';
    end if;
    select * into v_husband from public.parishioners p
      where p.id=new.catholic_marriage_husband_id and p.family_id=new.id and p.membership_status='active' and p.gender='male';
    if v_husband.id is null then raise exception 'Mume lazima awe mwanaume hai wa familia hii' using errcode='23514'; end if;
    select * into v_wife from public.parishioners p
      where p.id=new.catholic_marriage_wife_id and p.family_id=new.id and p.membership_status='active' and p.gender='female';
    if v_wife.id is null then raise exception 'Mke lazima awe mwanamke hai wa familia hii' using errcode='23514'; end if;
    if exists (
      select person_id from (values (v_husband.id),(v_wife.id)) spouses(person_id)
      where not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=spouses.person_id and s.sacrament_code='baptism')
         or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=spouses.person_id and s.sacrament_code='first_communion')
         or not exists(select 1 from public.parishioner_sacraments s where s.parishioner_id=spouses.person_id and s.sacrament_code='confirmation')
    ) then
      raise exception 'Rekodi kwanza Ubatizo, Komunio ya Kwanza na Kipaimara vya mume na mke' using errcode='23514';
    end if;
  end if;
  return new;
end $$;

-- source: migration/20261130_57_family_allocations_and_married_couple.sql
drop trigger if exists families_marriage_sequence_guard on public.families;

-- source: migration/20261130_57_family_allocations_and_married_couple.sql
create trigger families_marriage_sequence_guard before insert or update of catholic_marriage_status,catholic_marriage_husband_id,catholic_marriage_wife_id on public.families
  for each row execute function public.guard_family_marriage_sequence();

-- source: migration/20261130_57_family_allocations_and_married_couple.sql
create or replace function public.set_jumuiya_target_allocations(
  p_target jsonb,
  p_source text,
  p_allocations jsonb
)
returns jsonb language plpgsql security definer set search_path=public as $$
declare
  v_unit public.org_units; v_campaign public.campaigns; v_target public.campaign_targets;
  v_old_source text; v_result jsonb; v_item record; v_old public.pledges; v_received numeric;
  v_total numeric:=0; v_count integer:=0; v_id uuid; v_name text;
begin
  if auth.uid() is null then raise exception 'Ingia kwenye mfumo kwanza' using errcode='42501'; end if;
  if p_source is null or p_source not in ('manual','families','parishioners') then raise exception 'Chagua chanzo cha mgao' using errcode='22023'; end if;
  if p_allocations is null or jsonb_typeof(p_allocations) is distinct from 'array' then raise exception 'Orodha ya mgao si sahihi' using errcode='22023'; end if;
  select * into v_unit from public.org_units where id=(p_target->>'org_unit_id')::uuid and unit_type='jumuiya' and is_active for update;
  if v_unit.id is null then raise exception 'Chagua jumuiya hai' using errcode='22023'; end if;
  if not public.has_perm('finance.pledge',v_unit.id) then raise exception 'Huna ruhusa ya kupanga mchango kwenye jumuiya hii' using errcode='42501'; end if;
  if coalesce(p_target->>'target_source','manual')<>p_source then raise exception 'Chanzo cha jumla hakilingani na mgao' using errcode='22023'; end if;
  if p_source='manual' and jsonb_array_length(p_allocations)>0 then raise exception 'Mgao wa orodha hauhitajiki kwa kiasi cha jumla' using errcode='22023'; end if;
  if exists(select 1 from jsonb_array_elements(p_allocations) as items(item)
    where nullif(item->>'payer_id','') is null or coalesce(item->>'amount','') !~ '^[0-9]+([.][0-9]{1,2})?$') then
    raise exception 'Kagua majina na kiasi cha mgao' using errcode='22023';
  end if;
  if exists(select 1 from jsonb_array_elements(p_allocations) as items(item) group by item->>'payer_id' having count(*)>1) then
    raise exception 'Mlipaji amejirudia kwenye orodha ya mgao' using errcode='22023';
  end if;
  select target_source into v_old_source from public.campaign_targets
    where campaign_id=nullif(p_target->>'campaign_id','')::uuid and org_unit_id=v_unit.id for update;

  v_result:=public.set_unit_target(p_target);
  v_id:=nullif(v_result->>'campaign_id','')::uuid;
  if v_id is null then raise exception 'Mchango haukuhifadhiwa' using errcode='22023'; end if;
  select * into v_campaign from public.campaigns where id=v_id and parish_id=v_unit.parish_id and status<>'closed' for update;
  if v_campaign.id is null then raise exception 'Mchango haupo au umefungwa' using errcode='22023'; end if;
  select * into v_target from public.campaign_targets where campaign_id=v_id and org_unit_id=v_unit.id for update;
  if v_target.id is not null and v_target.target_source<>p_source then raise exception 'Chanzo cha jumla hakikuhifadhiwa' using errcode='22023'; end if;

  if v_old_source in ('families','parishioners') and v_old_source<>p_source then
    if exists(
      select 1 from public.pledges pl
      left join lateral (select coalesce(sum(a.amount*t.sign),0) received from public.payment_allocations a join public.finance_transactions t on t.id=a.transaction_id and t.status='posted' where a.pledge_id=pl.id) x on true
      where pl.campaign_id=v_id and pl.status='active' and coalesce(pl.jumuiya_id,pl.org_unit_id)=v_unit.id
        and x.received>0 and ((v_old_source='families' and pl.family_id is not null) or (v_old_source='parishioners' and pl.parishioner_id is not null))
    ) then raise exception 'Kuna mgao uliolipiwa; chanzo hakiwezi kubadilishwa mpaka mgao huo ushughulikiwe' using errcode='23514'; end if;
    update public.pledges pl set status='cancelled',status_reason='Chanzo cha mgao wa jumuiya kimebadilishwa'
      where pl.campaign_id=v_id and pl.status='active' and coalesce(pl.jumuiya_id,pl.org_unit_id)=v_unit.id
        and ((v_old_source='families' and pl.family_id is not null) or (v_old_source='parishioners' and pl.parishioner_id is not null));
  end if;

  if p_source in ('families','parishioners') then
    for v_item in select (item->>'payer_id')::uuid as payer_id,(item->>'amount')::numeric as amount
      from jsonb_array_elements(p_allocations) as items(item) loop
      if v_item.amount<0 then raise exception 'Kiasi cha mgao hakiwezi kuwa hasi' using errcode='22023'; end if;
      if p_source='families' then
        select family_name into v_name from public.families where id=v_item.payer_id and jumuiya_id=v_unit.id and status='active';
        if v_name is null then raise exception 'Familia si hai au haipo kwenye jumuiya hii' using errcode='22023'; end if;
        select * into v_old from public.pledges where campaign_id=v_id and family_id=v_item.payer_id and status='active' for update;
      else
        select p.full_name into v_name from public.parishioners p left join public.families f on f.id=p.family_id
          where p.id=v_item.payer_id and p.membership_status='active' and coalesce(f.jumuiya_id,p.jumuiya_id)=v_unit.id;
        if v_name is null then raise exception 'Muumini si hai au hayupo kwenye jumuiya hii' using errcode='22023'; end if;
        select * into v_old from public.pledges where campaign_id=v_id and parishioner_id=v_item.payer_id and status='active' for update;
      end if;
      if v_old.id is not null then
        select coalesce(sum(a.amount*t.sign),0) into v_received from public.payment_allocations a join public.finance_transactions t on t.id=a.transaction_id and t.status='posted' where a.pledge_id=v_old.id;
        if v_item.amount=0 then
          if v_received>0 then raise exception '% tayari ametoa TZS %. Weka mgao usiopungua kiasi kilicholipwa.',v_name,v_received using errcode='23514'; end if;
          update public.pledges set status='cancelled',status_reason='Mgao wa jumuiya umeondolewa' where id=v_old.id;
        else
          if v_item.amount<v_received then raise exception 'Mgao wa % hauwezi kuwa chini ya TZS % zilizolipwa.',v_name,v_received using errcode='23514'; end if;
          update public.pledges set amount=v_item.amount,pledged_on=coalesce(nullif(p_target->>'starts_on','')::date,current_date),due_on=nullif(p_target->>'due_on','')::date,source='assigned',status_reason='Mgao wa jumuiya umesasishwa' where id=v_old.id;
          v_total:=v_total+v_item.amount; v_count:=v_count+1;
        end if;
      elsif v_item.amount>0 then
        insert into public.pledges(parish_id,campaign_id,family_id,parishioner_id,amount,pledged_on,due_on,jumuiya_id,kigango_id,created_by,source)
        values(v_unit.parish_id,v_id,case when p_source='families' then v_item.payer_id end,case when p_source='parishioners' then v_item.payer_id end,
          v_item.amount,coalesce(nullif(p_target->>'starts_on','')::date,current_date),nullif(p_target->>'due_on','')::date,v_unit.id,v_unit.parent_id,auth.uid(),'assigned');
        v_total:=v_total+v_item.amount; v_count:=v_count+1;
      end if;
    end loop;
    if v_target.id is not null then perform public.refresh_campaign_target_source(v_id,v_unit.id); end if;
  end if;
  return jsonb_build_object('status','saved','campaign_id',v_id,'payer_count',v_count,'allocated_total',v_total,
    'target_total',case when p_source in ('families','parishioners') then public.campaign_target_source_sum(v_id,v_unit.id,p_source) else coalesce(v_target.fixed_amount,0) end);
end $$;

-- source: migration/20261201065845_expense_batch_entry.sql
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

-- source: patch/2026-11-27_parish_chat.sql
-- Chat ya parokia, vigango na jumuiya.
-- Run once in Supabase SQL Editor after reviewing. Existing parish records remain unchanged.

create table if not exists public.chat_rooms (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null references public.parishes(id) on delete cascade,
  org_unit_id uuid references public.org_units(id) on delete cascade,
  scope_type text not null check (scope_type in ('parish','kigango','jumuiya')),
  title text not null,
  created_at timestamptz not null default now(),
  constraint chat_room_scope_matches check (
    (scope_type = 'parish' and org_unit_id is null) or
    (scope_type in ('kigango','jumuiya') and org_unit_id is not null)
  )
);

-- source: patch/2026-11-27_parish_chat.sql
create unique index if not exists chat_rooms_parish_scope_uq on public.chat_rooms(parish_id) where org_unit_id is null;

-- source: patch/2026-11-27_parish_chat.sql
create unique index if not exists chat_rooms_unit_scope_uq on public.chat_rooms(parish_id,org_unit_id) where org_unit_id is not null;

-- source: patch/2026-11-27_parish_chat.sql
create index if not exists chat_rooms_parish_type_idx on public.chat_rooms(parish_id,scope_type,title);

-- source: patch/2026-11-27_parish_chat.sql
create table if not exists public.chat_messages (
  id uuid primary key default gen_random_uuid(),
  room_id uuid not null references public.chat_rooms(id) on delete cascade,
  parish_id uuid not null references public.parishes(id) on delete cascade,
  org_unit_id uuid references public.org_units(id) on delete cascade,
  sender_id uuid not null references auth.users(id) on delete cascade,
  sender_name text not null,
  body text not null check (length(btrim(body)) between 1 and 2000),
  created_at timestamptz not null default now()
);

-- source: patch/2026-11-27_parish_chat.sql
create index if not exists chat_messages_room_time_idx on public.chat_messages(room_id,created_at desc);

-- source: patch/2026-11-27_parish_chat.sql
create index if not exists chat_messages_parish_time_idx on public.chat_messages(parish_id,created_at desc);

-- source: patch/2026-11-27_parish_chat.sql
create or replace function public.chat_can_access(p_parish_id uuid,p_room_unit_id uuid)
returns boolean language sql stable security definer set search_path = public, auth as $$
  select auth.uid() is not null and exists (
    select 1 from public.profiles pr where pr.id=auth.uid() and coalesce(pr.status,'active')='active'
  ) and exists (select 1 from public.parishes p where p.id=p_parish_id)
    and (p_room_unit_id is null or exists (
      select 1 from public.org_units room_unit
      where room_unit.id=p_room_unit_id and room_unit.parish_id=p_parish_id
        and room_unit.is_active and room_unit.unit_type in ('kigango','jumuiya')
    )) and (
    public.is_platform_admin() or
    exists(select 1 from public.parish_user_roles ur
      where ur.user_id=auth.uid() and ur.parish_id=p_parish_id
        and (ur.org_unit_id is null or exists (
          select 1 from public.org_units role_unit where role_unit.id=ur.org_unit_id
            and role_unit.parish_id=p_parish_id and role_unit.is_active
        ))
        and (p_room_unit_id is null or ur.org_unit_id is null or public.org_is_within(p_room_unit_id,ur.org_unit_id)
          or public.org_is_within(ur.org_unit_id,p_room_unit_id))) or
    exists(select 1 from public.parishioners m
      where m.profile_id=auth.uid() and m.parish_id=p_parish_id and m.membership_status='active'
        and (p_room_unit_id is null or (coalesce(m.jumuiya_id,(select f.jumuiya_id from public.families f where f.id=m.family_id)) is not null
          and public.org_is_within(coalesce(m.jumuiya_id,(select f.jumuiya_id from public.families f where f.id=m.family_id)),p_room_unit_id))))
  )
$$;

-- source: patch/2026-11-27_parish_chat.sql
create or replace function public.chat_prepare_message()
returns trigger language plpgsql security definer set search_path = public, auth as $$
declare r public.chat_rooms; v_name text;
begin
  if auth.uid() is null then raise exception 'Ingia kwanza kutuma ujumbe' using errcode='42501'; end if;
  select * into r from public.chat_rooms where id=new.room_id;
  if r.id is null or not public.chat_can_access(r.parish_id,r.org_unit_id) then
    raise exception 'Huna ruhusa ya kutuma ujumbe katika eneo hili' using errcode='42501';
  end if;
  select nullif(btrim(full_name),'') into v_name from public.profiles where id=auth.uid();
  new.parish_id:=r.parish_id;
  new.org_unit_id:=r.org_unit_id;
  new.sender_id:=auth.uid();
  new.sender_name:=coalesce(v_name,'Muumini');
  new.body:=btrim(new.body);
  new.created_at:=now();
  return new;
end $$;

-- source: patch/2026-11-27_parish_chat.sql
drop trigger if exists chat_prepare_message on public.chat_messages;

-- source: patch/2026-11-27_parish_chat.sql
create trigger chat_prepare_message before insert on public.chat_messages
  for each row execute function public.chat_prepare_message();

-- source: patch/2026-11-27_parish_chat.sql
create or replace function public.chat_create_parish_room()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.chat_rooms(parish_id,org_unit_id,scope_type,title)
  values(new.id,null,'parish',coalesce(nullif(new.short_name,''),new.official_name,'Parokia'))
  on conflict (parish_id) where org_unit_id is null do update set title=excluded.title;
  return new;
end $$;

-- source: patch/2026-11-27_parish_chat.sql
drop trigger if exists chat_create_parish_room on public.parishes;

-- source: patch/2026-11-27_parish_chat.sql
create trigger chat_create_parish_room after insert or update of official_name,short_name on public.parishes
  for each row execute function public.chat_create_parish_room();

-- source: patch/2026-11-27_parish_chat.sql
create or replace function public.chat_create_unit_room()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_type in ('kigango','jumuiya') and new.is_active then
    insert into public.chat_rooms(parish_id,org_unit_id,scope_type,title)
    values(new.parish_id,new.id,new.unit_type,
      case new.unit_type when 'kigango' then 'Kigango cha '||new.name else 'Jumuiya ya '||new.name end)
    on conflict (parish_id,org_unit_id) where org_unit_id is not null do update set title=excluded.title;
  end if;
  return new;
end $$;

-- source: patch/2026-11-27_parish_chat.sql
drop trigger if exists chat_create_unit_room on public.org_units;

-- source: patch/2026-11-27_parish_chat.sql
create trigger chat_create_unit_room after insert or update of name,is_active,unit_type on public.org_units
  for each row execute function public.chat_create_unit_room();

-- source: patch/2026-11-27_parish_chat.sql
insert into public.chat_rooms(parish_id,org_unit_id,scope_type,title)
select p.id,null,'parish',coalesce(nullif(p.short_name,''),p.official_name,'Parokia') from public.parishes p
on conflict (parish_id) where org_unit_id is null do update set title=excluded.title;

-- source: patch/2026-11-27_parish_chat.sql
insert into public.chat_rooms(parish_id,org_unit_id,scope_type,title)
select u.parish_id,u.id,u.unit_type,
  case u.unit_type when 'kigango' then 'Kigango cha '||u.name else 'Jumuiya ya '||u.name end
from public.org_units u where u.is_active and u.unit_type in ('kigango','jumuiya')
on conflict (parish_id,org_unit_id) where org_unit_id is not null do update set title=excluded.title;

-- source: patch/2026-11-27_parish_chat.sql
do $$
begin
  if exists(select 1 from pg_publication where pubname='supabase_realtime') then
    if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='chat_messages') then
      alter publication supabase_realtime add table public.chat_messages;
    end if;
  end if;
end $$;

-- source: patch/2026-11-28_private_chat_scopes.sql
-- Private family and one-to-one chat rooms.
-- Run after 2026-11-27_parish_chat.sql in Supabase SQL Editor.
-- No existing parish/unit chat messages or rooms are deleted.

alter table public.chat_rooms add column if not exists family_id uuid references public.families(id) on delete cascade;

-- source: patch/2026-11-28_private_chat_scopes.sql
alter table public.chat_rooms add column if not exists person_key text;

-- source: patch/2026-11-28_private_chat_scopes.sql
alter table public.chat_messages add column if not exists family_id uuid references public.families(id) on delete cascade;

-- source: patch/2026-11-28_private_chat_scopes.sql
alter table public.chat_messages add column if not exists person_key text;

-- source: patch/2026-11-28_private_chat_scopes.sql
-- The original table also has a generated CHECK on scope_type; widen it for private scopes.
alter table public.chat_rooms drop constraint if exists chat_rooms_scope_type_check;

-- source: patch/2026-11-28_private_chat_scopes.sql
alter table public.chat_rooms add constraint chat_rooms_scope_type_check
  check (scope_type in ('parish','kigango','jumuiya','family','person'));

-- source: patch/2026-11-28_private_chat_scopes.sql
alter table public.chat_rooms drop constraint if exists chat_room_scope_matches;

-- source: patch/2026-11-28_private_chat_scopes.sql
alter table public.chat_rooms add constraint chat_room_scope_matches check (
  (scope_type = 'parish' and org_unit_id is null and family_id is null and person_key is null) or
  (scope_type in ('kigango','jumuiya') and org_unit_id is not null and family_id is null and person_key is null) or
  (scope_type = 'family' and org_unit_id is null and family_id is not null and person_key is null) or
  (scope_type = 'person' and org_unit_id is null and family_id is null and person_key is not null)
);

-- source: patch/2026-11-28_private_chat_scopes.sql
-- The original parish-only index matched every room with a NULL org_unit_id,
-- including family rooms. Narrow it to parish rooms so families can have many rooms.
drop index if exists public.chat_rooms_parish_scope_uq;

-- source: patch/2026-11-28_private_chat_scopes.sql
create unique index if not exists chat_rooms_parish_scope_uq on public.chat_rooms(parish_id) where scope_type='parish';

-- source: patch/2026-11-28_private_chat_scopes.sql
create unique index if not exists chat_rooms_family_uq on public.chat_rooms(parish_id,family_id) where scope_type='family';

-- source: patch/2026-11-28_private_chat_scopes.sql
create unique index if not exists chat_rooms_person_uq on public.chat_rooms(parish_id,person_key) where scope_type='person';

-- source: patch/2026-11-28_private_chat_scopes.sql
create index if not exists chat_rooms_family_idx on public.chat_rooms(parish_id,family_id) where family_id is not null;

-- source: patch/2026-11-28_private_chat_scopes.sql
create table if not exists public.chat_room_participants (
  room_id uuid not null references public.chat_rooms(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  parishioner_id uuid not null references public.parishioners(id) on delete cascade,
  added_at timestamptz not null default now(),
  primary key(room_id,user_id),
  unique(room_id,parishioner_id)
);

-- source: patch/2026-11-28_private_chat_scopes.sql
create or replace function public.chat_can_access_scope(
  p_parish_id uuid,p_org_unit_id uuid,p_family_id uuid,p_person_key text,p_room_id uuid default null
) returns boolean language sql stable security definer set search_path=public,auth as $$
  select auth.uid() is not null and exists (
    select 1 from public.profiles pr where pr.id=auth.uid() and coalesce(pr.status,'active')='active'
  ) and exists(select 1 from public.parishes p where p.id=p_parish_id) and (
    public.is_platform_admin() or
    exists(select 1 from public.parish_user_roles ur where ur.user_id=auth.uid() and ur.parish_id=p_parish_id
      and (ur.org_unit_id is null or exists(select 1 from public.org_units ou where ou.id=ur.org_unit_id and ou.is_active))
      and ((p_org_unit_id is null and p_family_id is null and p_person_key is null and ur.org_unit_id is null)
        or (p_org_unit_id is not null and (ur.org_unit_id is null or public.org_is_within(p_org_unit_id,ur.org_unit_id)
          or public.org_is_within(ur.org_unit_id,p_org_unit_id))))) or
    (p_org_unit_id is not null and exists(select 1 from public.parishioners m
      where m.profile_id=auth.uid() and m.parish_id=p_parish_id and m.membership_status='active'
        and public.org_is_within(coalesce(m.jumuiya_id,(select f.jumuiya_id from public.families f where f.id=m.family_id)),p_org_unit_id))) or
    (p_family_id is not null and exists(select 1 from public.parishioners m
      where m.profile_id=auth.uid() and m.parish_id=p_parish_id and m.family_id=p_family_id and m.membership_status='active')) or
    (p_person_key is not null and p_room_id is not null and exists(select 1 from public.chat_room_participants cp
      where cp.room_id=p_room_id and cp.user_id=auth.uid()))
  )
$$;

-- source: patch/2026-11-28_private_chat_scopes.sql
create or replace function public.chat_prepare_message()
returns trigger language plpgsql security definer set search_path=public,auth as $$
declare r public.chat_rooms; v_name text;
begin
  if auth.uid() is null then raise exception 'Ingia kwanza kutuma ujumbe' using errcode='42501'; end if;
  select * into r from public.chat_rooms where id=new.room_id;
  if r.id is null or not public.chat_can_access_scope(r.parish_id,r.org_unit_id,r.family_id,r.person_key,r.id) then
    raise exception 'Huna ruhusa ya kutuma ujumbe katika eneo hili' using errcode='42501';
  end if;
  select nullif(btrim(full_name),'') into v_name from public.profiles where id=auth.uid();
  new.parish_id:=r.parish_id; new.org_unit_id:=r.org_unit_id; new.family_id:=r.family_id; new.person_key:=r.person_key;
  new.sender_id:=auth.uid(); new.sender_name:=coalesce(v_name,'Muumini'); new.body:=btrim(new.body); new.created_at:=now();
  return new;
end $$;

-- source: patch/2026-11-28_private_chat_scopes.sql
create or replace function public.chat_create_private_room(p_parishioner_id uuid)
returns uuid language plpgsql security definer set search_path=public,auth as $$
declare v_me public.parishioners; v_other public.parishioners; v_room uuid; v_key text; v_title text;
begin
  select * into v_me from public.parishioners where profile_id=auth.uid() and membership_status='active';
  if v_me.id is null then raise exception 'Akaunti yako haijaunganishwa na muumini hai' using errcode='42501'; end if;
  select * into v_other from public.parishioners where id=p_parishioner_id and parish_id=v_me.parish_id and membership_status='active' and profile_id is not null;
  if v_other.id is null or v_other.id=v_me.id then raise exception 'Chagua muumini mwingine mwenye akaunti iliyounganishwa' using errcode='22023'; end if;
  v_key:=least(v_me.id::text,v_other.id::text)||':'||greatest(v_me.id::text,v_other.id::text);
  v_title:=v_me.full_name||' · '||v_other.full_name;
  insert into public.chat_rooms(parish_id,scope_type,title,person_key)
    values(v_me.parish_id,'person',v_title,v_key)
    on conflict (parish_id,person_key) where scope_type='person' do update set title=excluded.title returning id into v_room;
  insert into public.chat_room_participants(room_id,user_id,parishioner_id)
    values(v_room,v_me.profile_id,v_me.id),(v_room,v_other.profile_id,v_other.id)
    on conflict(room_id,user_id) do update set parishioner_id=excluded.parishioner_id;
  return v_room;
end $$;

-- source: patch/2026-11-28_private_chat_scopes.sql
create or replace function public.chat_create_family_rooms()
returns integer language plpgsql security definer set search_path=public as $$
declare f record; n integer:=0;
begin
  for f in select distinct fa.id,fa.parish_id,fa.family_name from public.families fa
    join public.parishioners p on p.family_id=fa.id and p.membership_status='active'
    where fa.status='active' and p.profile_id is not null
  loop
    insert into public.chat_rooms(parish_id,scope_type,title,family_id)
      values(f.parish_id,'family','Familia · '||f.family_name,f.id)
      on conflict (parish_id,family_id) where scope_type='family' do update set title=excluded.title;
    n:=n+1;
  end loop;
  return n;
end $$;

-- source: patch/2026-11-28_private_chat_scopes.sql
select public.chat_create_family_rooms();

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
-- SaaS packages and parish entitlements.
-- Run once in Supabase SQL Editor. Existing parishes without a subscription stay
-- on the core plan (legacy) until the system administrator assigns a plan.

create table if not exists public.subscription_plans (
  code text primary key check (code in ('demo','parish','ai')),
  name_sw text not null,
  monthly_tzs integer not null check (monthly_tzs >= 0),
  yearly_tzs integer not null check (yearly_tzs >= 0),
  features jsonb not null default '{}'::jsonb,
  is_active boolean not null default true,
  sort_order integer not null default 100
);

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
insert into public.subscription_plans(code,name_sw,monthly_tzs,yearly_tzs,features,sort_order) values
 ('demo','Demo ya Kuangalia',0,0,'{"core":false,"ai_quick_ask":false,"sample_data_only":true}',10),
 ('parish','Usimamizi wa Parokia',50000,480000,'{"core":true,"ai_quick_ask":false,"sms":true,"chat":true,"standard_reports":true}',20),
 ('ai','Ripoti na Majibu ya Haraka',70000,672000,'{"core":true,"ai_quick_ask":true,"sms":true,"chat":true,"standard_reports":true}',30)
on conflict(code) do update set name_sw=excluded.name_sw,monthly_tzs=excluded.monthly_tzs,
  yearly_tzs=excluded.yearly_tzs,features=excluded.features,is_active=true,sort_order=excluded.sort_order;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create table if not exists public.parish_subscriptions (
  id uuid primary key default gen_random_uuid(),
  parish_id uuid not null unique references public.parishes(id) on delete cascade,
  plan_code text not null references public.subscription_plans(code),
  status text not null check(status in ('active','trialing','past_due','suspended','cancelled')),
  billing_cycle text not null default 'monthly' check(billing_cycle in ('monthly','yearly','manual')),
  starts_at timestamptz not null default now(),
  ends_at timestamptz,
  notes text,
  assigned_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now(),
  check(ends_at is null or ends_at > starts_at)
);

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create index if not exists parish_subscriptions_plan_status_idx on public.parish_subscriptions(plan_code,status,ends_at);

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create table if not exists public.parish_subscription_events (
  id bigint generated always as identity primary key,
  parish_id uuid not null references public.parishes(id) on delete cascade,
  old_plan_code text,
  new_plan_code text not null,
  old_status text,
  new_status text not null,
  billing_cycle text not null,
  starts_at timestamptz not null,
  ends_at timestamptz,
  changed_by uuid references auth.users(id) on delete set null,
  changed_at timestamptz not null default now(),
  note text
);

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create index if not exists parish_subscription_events_parish_idx on public.parish_subscription_events(parish_id,changed_at desc);

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create or replace function public.subscription_core_enabled(p_parish_id uuid)
returns boolean language sql stable security definer set search_path=public as $$
  select case when s.parish_id is null then true
    else s.status in ('active','trialing')
      and (s.ends_at is null or s.ends_at > now())
      and s.plan_code in ('parish','ai')
  end
  from (select p_parish_id as parish_id) requested
  left join public.parish_subscriptions s on s.parish_id=requested.parish_id
$$;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
-- Apply the paid-core entitlement centrally to role permission checks. Parishes
-- without an assigned plan retain existing behavior; Free/expired/suspended
-- parishes cannot use live parish permissions. Platform system administrators
-- retain access to manage subscriptions.
create or replace function public.has_perm(p_perm text,p_org uuid default null)
returns boolean language sql stable security definer set search_path=public as $$
  select public.is_platform_admin() or exists(
    select 1 from public.parish_user_roles ur
    join public.role_permissions rp on rp.role_code=ur.role_code
    where ur.user_id=auth.uid() and rp.permission=p_perm
      and public.subscription_core_enabled(ur.parish_id)
      and (case when ur.org_unit_id is null then true
        when p_org is null then false
        else public.org_is_within(p_org,ur.org_unit_id) end)
  )
$$;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create or replace function public.has_perm_anywhere(p_perm text)
returns boolean language sql stable security definer set search_path=public as $$
  select public.is_platform_admin() or exists(
    select 1 from public.parish_user_roles ur
    join public.role_permissions rp on rp.role_code=ur.role_code
    where ur.user_id=auth.uid() and rp.permission=p_perm
      and public.subscription_core_enabled(ur.parish_id)
  )
$$;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create or replace function public.my_parish_subscription_access()
returns jsonb language plpgsql stable security definer set search_path=public,auth as $$
declare v_parish uuid; v_sub public.parish_subscriptions; v_plan public.subscription_plans;
  v_active boolean; v_features jsonb;
begin
  select ur.parish_id into v_parish from public.parish_user_roles ur where ur.user_id=auth.uid() order by ur.granted_at limit 1;
  if v_parish is null then
    select p.parish_id into v_parish from public.parishioners p where p.profile_id=auth.uid() limit 1;
  end if;
  if v_parish is null and public.is_platform_admin() then select id into v_parish from public.parishes order by code limit 1; end if;
  if v_parish is null then return jsonb_build_object('plan_code','none','status','unassigned','core_enabled',false,'features','{}'::jsonb); end if;
  select * into v_sub from public.parish_subscriptions where parish_id=v_parish;
  if v_sub.id is null then
    select * into v_plan from public.subscription_plans where code='parish';
    v_active:=true;
    return jsonb_build_object('parish_id',v_parish,'plan_code','parish','plan_name',v_plan.name_sw,
      'status','legacy','billing_cycle','manual','starts_at',null,'ends_at',null,'core_enabled',true,
      'features',v_plan.features,'legacy',true);
  end if;
  select * into v_plan from public.subscription_plans where code=v_sub.plan_code;
  v_active:=v_sub.status in ('active','trialing') and (v_sub.ends_at is null or v_sub.ends_at>now());
  v_features:=case when v_active then v_plan.features else jsonb_build_object('core',false,'ai_quick_ask',false) end;
  return jsonb_build_object('parish_id',v_parish,'plan_code',v_sub.plan_code,'plan_name',v_plan.name_sw,
    'status',case when v_sub.ends_at is not null and v_sub.ends_at<=now() then 'expired' else v_sub.status end,
    'billing_cycle',v_sub.billing_cycle,'starts_at',v_sub.starts_at,'ends_at',v_sub.ends_at,
    'core_enabled',coalesce((v_features->>'core')::boolean,false),'features',v_features,'legacy',false);
end $$;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create or replace function public.chat_create_private_room(p_parishioner_id uuid)
returns uuid language plpgsql security definer set search_path=public,auth as $$
declare v_me public.parishioners; v_other public.parishioners; v_room uuid; v_key text; v_title text;
begin
  select * into v_me from public.parishioners where profile_id=auth.uid() and membership_status='active';
  if v_me.id is null then raise exception 'Akaunti yako haijaunganishwa na muumini hai' using errcode='42501'; end if;
  if not public.subscription_core_enabled(v_me.parish_id) then raise exception 'Chat inahitaji kifurushi cha Usimamizi wa Parokia' using errcode='42501'; end if;
  select * into v_other from public.parishioners where id=p_parishioner_id and parish_id=v_me.parish_id and membership_status='active' and profile_id is not null;
  if v_other.id is null or v_other.id=v_me.id then raise exception 'Chagua muumini mwingine mwenye akaunti iliyounganishwa' using errcode='22023'; end if;
  v_key:=least(v_me.id::text,v_other.id::text)||':'||greatest(v_me.id::text,v_other.id::text);
  v_title:=v_me.full_name||' · '||v_other.full_name;
  insert into public.chat_rooms(parish_id,scope_type,title,person_key)
    values(v_me.parish_id,'person',v_title,v_key)
    on conflict (parish_id,person_key) where scope_type='person' do update set title=excluded.title returning id into v_room;
  insert into public.chat_room_participants(room_id,user_id,parishioner_id)
    values(v_room,v_me.profile_id,v_me.id),(v_room,v_other.profile_id,v_other.id)
    on conflict(room_id,user_id) do update set parishioner_id=excluded.parishioner_id;
  return v_room;
end $$;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create or replace function public.admin_list_parish_subscriptions()
returns table(parish_id uuid,parish_name text,plan_code text,plan_name text,status text,billing_cycle text,starts_at timestamptz,ends_at timestamptz,notes text,legacy boolean)
language plpgsql stable security definer set search_path=public as $$
begin
  if not public.is_platform_admin() then raise exception 'Msimamizi wa mfumo pekee' using errcode='42501'; end if;
  return query
  select p.id,p.official_name,coalesce(s.plan_code,'parish'),coalesce(sp.name_sw,'Usimamizi wa Parokia'),
    coalesce(s.status,'legacy'),coalesce(s.billing_cycle,'manual'),s.starts_at,s.ends_at,s.notes,(s.id is null)
  from public.parishes p left join public.parish_subscriptions s on s.parish_id=p.id
    left join public.subscription_plans sp on sp.code=coalesce(s.plan_code,'parish')
  order by p.official_name;
end $$;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create or replace function public.admin_set_parish_subscription(
  p_parish_id uuid,p_plan_code text,p_status text,p_billing_cycle text,p_starts_at timestamptz,p_ends_at timestamptz,p_notes text default null
) returns jsonb language plpgsql security definer set search_path=public as $$
declare previous public.parish_subscriptions; saved public.parish_subscriptions;
begin
  if not public.is_platform_admin() then raise exception 'Msimamizi wa mfumo pekee' using errcode='42501'; end if;
  if not exists(select 1 from public.parishes where id=p_parish_id) then raise exception 'Parokia haikupatikana'; end if;
  if not exists(select 1 from public.subscription_plans where code=p_plan_code and is_active) then raise exception 'Kifurushi hakipo'; end if;
  if p_status not in ('active','trialing','past_due','suspended','cancelled') then raise exception 'Hali ya subscription si sahihi'; end if;
  if p_billing_cycle not in ('monthly','yearly','manual') then raise exception 'Kipindi cha malipo si sahihi'; end if;
  select * into previous from public.parish_subscriptions where parish_id=p_parish_id;
  insert into public.parish_subscriptions(parish_id,plan_code,status,billing_cycle,starts_at,ends_at,notes,assigned_by,updated_at)
    values(p_parish_id,p_plan_code,p_status,p_billing_cycle,coalesce(p_starts_at,now()),p_ends_at,nullif(btrim(p_notes),''),auth.uid(),now())
  on conflict(parish_id) do update set plan_code=excluded.plan_code,status=excluded.status,billing_cycle=excluded.billing_cycle,
    starts_at=excluded.starts_at,ends_at=excluded.ends_at,notes=excluded.notes,assigned_by=excluded.assigned_by,updated_at=now()
  returning * into saved;
  insert into public.parish_subscription_events(parish_id,old_plan_code,new_plan_code,old_status,new_status,billing_cycle,starts_at,ends_at,changed_by,note)
    values(p_parish_id,previous.plan_code,saved.plan_code,previous.status,saved.status,saved.billing_cycle,saved.starts_at,saved.ends_at,auth.uid(),saved.notes);
  return jsonb_build_object('parish_id',saved.parish_id,'plan_code',saved.plan_code,'status',saved.status,'ends_at',saved.ends_at);
end $$;

-- Removed 467 Supabase-only role/RLS statements.
-- The backend must enforce parish roles and unit scopes before connecting to these tables.
select current_database() as database,
       count(*)::int as parish_tables
from information_schema.tables
where table_schema = 'public' and table_type = 'BASE TABLE';
