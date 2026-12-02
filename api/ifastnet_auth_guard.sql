-- PAROKIA_IFASTNET_AUTH_GUARD_V1
-- The compatibility API uses one restricted database login. Supabase's
-- authenticated-only RLS policies were mapped to PUBLIC on this host, so guard
-- them with the server-set request identity. Keep the two original anonymous
-- read policies for parish/unit names.
do $guard$
declare
  p record;
  using_expr text;
  check_expr text;
  statement text;
begin
  for p in
    select policyname, tablename, cmd, qual, with_check
      from pg_policies
     where schemaname = 'public'
       and 'public' = any(roles)
       and not ((tablename = 'parishes' and policyname = 'parishes_read')
             or (tablename = 'org_units' and policyname = 'org_units_read'))
  loop
    using_expr := null;
    check_expr := null;
    if p.cmd in ('SELECT', 'UPDATE', 'DELETE', 'ALL') then
      using_expr := 'auth.uid() is not null and (' || coalesce(p.qual, 'true') || ')';
    end if;
    if p.cmd in ('INSERT', 'UPDATE', 'ALL') then
      check_expr := 'auth.uid() is not null and (' || coalesce(p.with_check, 'true') || ')';
    end if;
    statement := format('alter policy %I on public.%I', p.policyname, p.tablename);
    if using_expr is not null then statement := statement || format(' using (%s)', using_expr); end if;
    if check_expr is not null then statement := statement || format(' with check (%s)', check_expr); end if;
    execute statement;
  end loop;
end
$guard$;
