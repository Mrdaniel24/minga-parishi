-- PAROKIA_IFASTNET_AUTH_V1
-- Private account/session helpers for the same-origin Node API.
create table if not exists auth.web_sessions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  refresh_token_hash text not null unique,
  expires_at timestamptz not null,
  revoked_at timestamptz,
  created_at timestamptz not null default now()
);
grant usage on schema auth to dadcasco_parokia_web;
grant select,insert,update,delete on auth.users to dadcasco_parokia_web;
grant select,insert,update,delete on auth.identities to dadcasco_parokia_web;
grant select,insert,update,delete on auth.web_sessions to dadcasco_parokia_web;
create table if not exists auth.web_otp_challenges (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  phone text not null,
  purpose text not null,
  code_hash text not null,
  expires_at timestamptz not null,
  attempts integer not null default 0,
  used_at timestamptz,
  created_at timestamptz not null default now()
);
grant select,insert,update,delete on auth.web_otp_challenges to dadcasco_parokia_web;

-- SQL registration functions pass already-scrypt-hashed passwords from the
-- API. This guard prevents raw passwords from ever being stored via RPC.
create or replace function extensions.gen_salt(text) returns text
language sql immutable as $$ select 'node-scrypt-v1'::text $$;
create or replace function extensions.crypt(p_password text,p_salt text) returns text
language plpgsql immutable as $$
begin
  if p_salt <> 'node-scrypt-v1' or p_password !~ '^scrypt\$[0-9]+\$[0-9]+\$[0-9]+\$[A-Za-z0-9_-]+\$[A-Za-z0-9_-]+$' then
    raise exception 'Password hashing must be performed by the private Node API';
  end if;
  return p_password;
end $$;
