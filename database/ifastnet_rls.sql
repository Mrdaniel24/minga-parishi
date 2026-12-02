-- PAROKIA_IFASTNET_RLS_V1
-- PostgreSQL 13 policies adapted to run through a non-owner web DB role.
-- Supabase roles map to PUBLIC; auth.uid() still scopes each signed-in request.
-- source: migration/20261015_00_base.sql
alter table public.profiles enable row level security;

-- source: migration/20261015_05_rls.sql
-- ---------------------------------------------------------------------------
-- Enable RLS everywhere
-- ---------------------------------------------------------------------------
do $$ declare t text; begin
  foreach t in array array['audit_log','parishes','org_units','families','parishioners','membership_history',
    'leadership_positions','leadership_assignments','parish_roles','role_permissions','parish_user_roles',
    'financial_years','accounting_periods','funds','ledger_accounts','contribution_categories','campaigns',
    'campaign_targets','pledges','finance_transactions','payment_allocations','journal_entries','journal_lines',
    'receipt_counters','receipts','approval_requests','envelope_batches','envelopes','import_batches',
    'import_issues','reconciliation_results'] loop
    execute format('alter table public.%I enable row level security', t);
  end loop;
end $$;

-- source: migration/20261015_05_rls.sql
-- helper to (re)create a policy idempotently
create or replace function pg_temp.pol(p_table text, p_name text, p_sql text) returns void language plpgsql as $$
begin
  execute format('drop policy if exists %I on public.%I', p_name, p_table);
  execute p_sql;
end $$;

-- source: migration/20261015_05_rls.sql
-- identity & structure: readable by everyone signed in (names only, no money)
select pg_temp.pol('parishes','parishes_read','create policy parishes_read on public.parishes for select to public using (true)');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('parishes','parishes_write','create policy parishes_write on public.parishes for update to public using (public.has_perm(''parish.configure'')) with check (public.has_perm(''parish.configure''))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('org_units','org_units_read','create policy org_units_read on public.org_units for select to public using (true)');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('org_units','org_units_insert','create policy org_units_insert on public.org_units for insert to public with check (public.has_perm(''parish.configure''))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('org_units','org_units_update','create policy org_units_update on public.org_units for update to public using (public.has_perm(''parish.configure'')) with check (public.has_perm(''parish.configure''))');

-- source: migration/20261015_05_rls.sql
-- register (families / parishioners): scoped by community
select pg_temp.pol('families','families_read','create policy families_read on public.families for select to public using ((select public.has_perm(''registry.read'')) or public.has_perm(''registry.read'', jumuiya_id) or id = (select public.my_family_id()))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('families','families_insert','create policy families_insert on public.families for insert to public with check (public.has_perm(''registry.write'', jumuiya_id))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('families','families_update','create policy families_update on public.families for update to public using (public.has_perm(''registry.write'', jumuiya_id)) with check (public.has_perm(''registry.write'', jumuiya_id))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('parishioners','parishioners_read','create policy parishioners_read on public.parishioners for select to public using ((select public.has_perm(''registry.read'')) or public.has_perm(''registry.read'', jumuiya_id) or profile_id = auth.uid() or (family_id is not null and family_id = (select public.my_family_id())))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('parishioners','parishioners_insert','create policy parishioners_insert on public.parishioners for insert to public with check (public.has_perm(''registry.write'', jumuiya_id))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('parishioners','parishioners_update','create policy parishioners_update on public.parishioners for update to public using (public.has_perm(''registry.write'', jumuiya_id)) with check (public.has_perm(''registry.write'', jumuiya_id))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('membership_history','membership_history_read','create policy membership_history_read on public.membership_history for select to public using (public.has_perm_anywhere(''registry.read''))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('leadership_positions','leadership_positions_read','create policy leadership_positions_read on public.leadership_positions for select to public using (true)');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('leadership_positions','leadership_positions_write','create policy leadership_positions_write on public.leadership_positions for all to public using (public.has_perm(''parish.configure'')) with check (public.has_perm(''parish.configure''))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('leadership_assignments','leadership_read','create policy leadership_read on public.leadership_assignments for select to public using (true)');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('leadership_assignments','leadership_write','create policy leadership_write on public.leadership_assignments for all to public using (public.has_perm(''registry.write'', org_unit_id)) with check (public.has_perm(''registry.write'', org_unit_id))');

-- source: migration/20261015_05_rls.sql
-- roles
select pg_temp.pol('parish_roles','parish_roles_read','create policy parish_roles_read on public.parish_roles for select to public using (true)');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('role_permissions','role_permissions_read','create policy role_permissions_read on public.role_permissions for select to public using (true)');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('role_permissions','role_permissions_write','create policy role_permissions_write on public.role_permissions for all to public using (public.is_platform_admin()) with check (public.is_platform_admin())');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('parish_user_roles','pur_read','create policy pur_read on public.parish_user_roles for select to public using (user_id = auth.uid() or (select public.has_perm(''users.manage'')))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('parish_user_roles','pur_insert','create policy pur_insert on public.parish_user_roles for insert to public with check ((select public.has_perm(''users.manage'')))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('parish_user_roles','pur_delete','create policy pur_delete on public.parish_user_roles for delete to public using (public.has_perm(''users.manage'') and user_id <> auth.uid())');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('audit_log','audit_read','create policy audit_read on public.audit_log for select to public using ((select public.has_perm(''audit.read'')))');

-- source: migration/20261015_05_rls.sql
-- locking is done only through set_period_lock / close_financial_year
drop policy if exists accounting_periods_update on public.accounting_periods;

-- source: migration/20261015_05_rls.sql
drop policy if exists financial_years_update on public.financial_years;

-- source: migration/20261015_05_rls.sql
create policy financial_years_update on public.financial_years for update to public
  using (public.has_perm('finance.configure') and status = 'open') with check (status = 'open');

-- source: migration/20261015_05_rls.sql
-- ledger and derived rows: read-only, scoped; members see their own / their family's
select pg_temp.pol('finance_transactions','ft_read','create policy ft_read on public.finance_transactions for select to public using ((select public.has_perm(''finance.read'')) or public.has_perm(''finance.read'', coalesce(org_unit_id, jumuiya_id))
  or (parishioner_id is not null and parishioner_id = (select public.my_parishioner_id()))
  or (family_id is not null and family_id = (select public.my_family_id())))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('pledges','pledges_read','create policy pledges_read on public.pledges for select to public using ((select public.has_perm(''finance.read'')) or public.has_perm(''finance.read'', coalesce(org_unit_id, jumuiya_id))
  or (parishioner_id is not null and parishioner_id = (select public.my_parishioner_id()))
  or (family_id is not null and family_id = (select public.my_family_id())))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('payment_allocations','pa_read','create policy pa_read on public.payment_allocations for select to public using (
  (select public.has_perm(''finance.read'')) or exists (select 1 from public.finance_transactions t where t.id = transaction_id))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('receipts','receipts_read','create policy receipts_read on public.receipts for select to public using (
  (select public.has_perm(''finance.read'')) or exists (select 1 from public.finance_transactions t where t.id = transaction_id))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('journal_entries','je_read','create policy je_read on public.journal_entries for select to public using ((select public.has_perm(''finance.read'')))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('journal_lines','jl_read','create policy jl_read on public.journal_lines for select to public using ((select public.has_perm(''finance.read'')))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('approval_requests','ar_read','create policy ar_read on public.approval_requests for select to public using ((select public.has_perm(''finance.read'')) or requested_by = auth.uid())');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('envelopes','env_read','create policy env_read on public.envelopes for select to public using ((select public.has_perm(''finance.read'')) or public.has_perm(''finance.read'', org_unit_id) or (parishioner_id is not null and parishioner_id = (select public.my_parishioner_id()))
  or (family_id is not null and family_id = (select public.my_family_id())))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('envelopes','env_write','create policy env_write on public.envelopes for insert to public with check (public.has_perm(''finance.record'', org_unit_id))');

-- source: migration/20261015_05_rls.sql
select pg_temp.pol('envelopes','env_update','create policy env_update on public.envelopes for update to public using (public.has_perm(''finance.record'', org_unit_id) and transaction_id is null) with check (public.has_perm(''finance.record'', org_unit_id))');

-- source: migration/20261015_08_scheduled_reports.sql
alter table public.report_snapshots enable row level security;

-- source: migration/20261015_08_scheduled_reports.sql
drop policy if exists report_snapshots_read on public.report_snapshots;

-- source: migration/20261015_08_scheduled_reports.sql
create policy report_snapshots_read on public.report_snapshots for select to public using (public.has_perm('finance.read'));

-- source: migration/20261015_10_profiles_rls.sql
-- ============================================================================
-- Minga Parish Management System — migration 10: who may see login accounts
--   A user sees their own profile. People who manage users (users.manage) and
--   the system administrator see all profiles, so they can give roles by e-mail.
--   Nobody else can list accounts or e-mail addresses.
-- ============================================================================

drop policy if exists profiles_read on public.profiles;

-- source: migration/20261015_10_profiles_rls.sql
create policy profiles_read on public.profiles for select to public
  using (id = auth.uid() or public.is_platform_admin() or public.has_perm('users.manage', null));

-- source: migration/20261015_10_profiles_rls.sql
drop policy if exists profiles_update on public.profiles;

-- source: migration/20261015_10_profiles_rls.sql
create policy profiles_update on public.profiles for update to public
  using (id = auth.uid() or public.is_platform_admin())
  with check (id = auth.uid() or public.is_platform_admin());

-- source: migration/20261015_10_profiles_rls.sql
-- no leftovers from the Kanisa Hub era, if this runs on an old database
drop policy if exists profiles_self_insert on public.profiles;

-- source: migration/20261015_11_rls_performance.sql
-- register
drop policy if exists families_read on public.families;

-- source: migration/20261015_11_rls_performance.sql
create policy families_read on public.families for select to public using (
  (select public.has_perm('registry.read'))
  or jumuiya_id = any ((select public.perm_units('registry.read'))::uuid[])
  or id = (select public.my_family_id()));

-- source: migration/20261015_11_rls_performance.sql
drop policy if exists parishioners_read on public.parishioners;

-- source: migration/20261015_11_rls_performance.sql
create policy parishioners_read on public.parishioners for select to public using (
  (select public.has_perm('registry.read'))
  or jumuiya_id = any ((select public.perm_units('registry.read'))::uuid[])
  or profile_id = (select auth.uid())
  or (family_id is not null and family_id = (select public.my_family_id())));

-- source: migration/20261015_11_rls_performance.sql
-- ledger
drop policy if exists ft_read on public.finance_transactions;

-- source: migration/20261015_11_rls_performance.sql
create policy ft_read on public.finance_transactions for select to public using (
  (select public.has_perm('finance.read'))
  or coalesce(org_unit_id, jumuiya_id) = any ((select public.perm_units('finance.read'))::uuid[])
  or (parishioner_id is not null and parishioner_id = (select public.my_parishioner_id()))
  or (family_id is not null and family_id = (select public.my_family_id())));

-- source: migration/20261015_11_rls_performance.sql
drop policy if exists pledges_read on public.pledges;

-- source: migration/20261015_11_rls_performance.sql
create policy pledges_read on public.pledges for select to public using (
  (select public.has_perm('finance.read'))
  or coalesce(org_unit_id, jumuiya_id) = any ((select public.perm_units('finance.read'))::uuid[])
  or (parishioner_id is not null and parishioner_id = (select public.my_parishioner_id()))
  or (family_id is not null and family_id = (select public.my_family_id())));

-- source: migration/20261015_11_rls_performance.sql
drop policy if exists env_read on public.envelopes;

-- source: migration/20261015_11_rls_performance.sql
create policy env_read on public.envelopes for select to public using (
  (select public.has_perm('finance.read'))
  or org_unit_id = any ((select public.perm_units('finance.read'))::uuid[])
  or (parishioner_id is not null and parishioner_id = (select public.my_parishioner_id()))
  or (family_id is not null and family_id = (select public.my_family_id())));

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
alter table public.kigango_target_allocations enable row level security;

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
drop policy if exists kigango_target_allocations_read on public.kigango_target_allocations;

-- source: migration/20261015_19_kigango_jumuiya_allocations.sql
create policy kigango_target_allocations_read on public.kigango_target_allocations
  for select to public using (
    public.has_perm('finance.read', kigango_id) or public.has_perm('finance.read', jumuiya_id)
    or public.has_perm('finance.pledge', kigango_id) or public.has_perm('finance.pledge', jumuiya_id)
  );

-- source: migration/20261015_23_payment_attachments.sql
alter table public.transaction_attachments enable row level security;

-- source: migration/20261015_23_payment_attachments.sql
drop policy if exists ta_read on public.transaction_attachments;

-- source: migration/20261015_23_payment_attachments.sql
create policy ta_read on public.transaction_attachments for select to public using (
  exists (select 1 from public.finance_transactions t where t.id = transaction_id));

-- source: migration/20261015_30_attendance.sql
alter table public.attendance_sessions enable row level security;

-- source: migration/20261015_30_attendance.sql
alter table public.attendance_marks enable row level security;

-- source: migration/20261015_30_attendance.sql
drop policy if exists attendance_sessions_read on public.attendance_sessions;

-- source: migration/20261015_30_attendance.sql
create policy attendance_sessions_read on public.attendance_sessions for select to public
  using ((select public.has_perm('registry.read')) or public.has_perm('registry.read', org_unit_id) or public.has_perm('attendance.record', org_unit_id));

-- source: migration/20261015_30_attendance.sql
drop policy if exists attendance_marks_read on public.attendance_marks;

-- source: migration/20261015_30_attendance.sql
create policy attendance_marks_read on public.attendance_marks for select to public
  using (exists (select 1 from public.attendance_sessions s where s.id = session_id)
         or parishioner_id = (select public.my_parishioner_id()));

-- source: migration/20261015_31_announcements_sms.sql
alter table public.parish_announcements enable row level security;

-- source: migration/20261015_31_announcements_sms.sql
drop policy if exists parish_announcements_manage on public.parish_announcements;

-- source: migration/20261015_31_announcements_sms.sql
create policy parish_announcements_manage on public.parish_announcements for all to public
  using ((select public.has_perm('comms.send'))) with check ((select public.has_perm('comms.send')));

-- source: migration/20261015_31_announcements_sms.sql
alter table public.sms_messages enable row level security;

-- source: migration/20261015_31_announcements_sms.sql
alter table public.sms_recipients enable row level security;

-- source: migration/20261015_31_announcements_sms.sql
drop policy if exists sms_messages_read on public.sms_messages;

-- source: migration/20261015_31_announcements_sms.sql
create policy sms_messages_read on public.sms_messages for select to public using ((select public.has_perm('comms.send')));

-- source: migration/20261015_31_announcements_sms.sql
drop policy if exists sms_recipients_read on public.sms_recipients;

-- source: migration/20261015_31_announcements_sms.sql
create policy sms_recipients_read on public.sms_recipients for select to public using ((select public.has_perm('comms.send')));

-- source: migration/20261015_36_member_self_registration.sql
alter table public.public_registration_attempts enable row level security;

-- source: migration/20261015_37_receipt_sms.sql
alter table public.receipt_sms_log enable row level security;

-- source: migration/20261118_40_member_portal.sql
alter table public.family_access_grants enable row level security;

-- source: migration/20261118_40_member_portal.sql
alter table public.family_link_requests enable row level security;

-- source: migration/20261118_40_member_portal.sql
alter table public.family_change_requests enable row level security;

-- source: migration/20261118_40_member_portal.sql
-- Ordinary members can see their own payment history and family-level payments only.
drop policy if exists ft_read on public.finance_transactions;

-- source: migration/20261118_40_member_portal.sql
create policy ft_read on public.finance_transactions for select to public using (
  (select public.has_perm('finance.read'))
  or public.has_perm('finance.read', coalesce(org_unit_id, jumuiya_id))
  or (parishioner_id is not null and parishioner_id = (select public.my_parishioner_id()))
  or (parishioner_id is null and family_id is not null and family_id = (select public.my_family_id()))
);

-- source: migration/20261118_40_member_portal.sql
drop policy if exists pledges_read on public.pledges;

-- source: migration/20261118_40_member_portal.sql
create policy pledges_read on public.pledges for select to public using (
  (select public.has_perm('finance.read'))
  or public.has_perm('finance.read', coalesce(org_unit_id, jumuiya_id))
  or (parishioner_id is not null and parishioner_id = (select public.my_parishioner_id()))
  or (parishioner_id is null and family_id is not null and family_id = (select public.my_family_id()))
);

-- source: migration/20261118_40_member_portal.sql
-- A member sees a minimum family roster from member_portal_context(), never phone/address fields.
drop policy if exists families_read on public.families;

-- source: migration/20261118_40_member_portal.sql
create policy families_read on public.families for select to public using (
  (select public.has_perm('registry.read')) or public.has_perm('registry.read',jumuiya_id)
);

-- source: migration/20261118_40_member_portal.sql
drop policy if exists parishioners_read on public.parishioners;

-- source: migration/20261118_40_member_portal.sql
create policy parishioners_read on public.parishioners for select to public using (
  (select public.has_perm('registry.read')) or public.has_perm('registry.read',jumuiya_id) or profile_id=auth.uid()
);

-- source: migration/20261118_40_member_portal.sql
drop policy if exists env_read on public.envelopes;

-- source: migration/20261118_40_member_portal.sql
create policy env_read on public.envelopes for select to public using (
  (select public.has_perm('finance.read')) or public.has_perm('finance.read',org_unit_id)
  or (parishioner_id is not null and parishioner_id=(select public.my_parishioner_id()))
  or (parishioner_id is null and family_id is not null and family_id=(select public.my_family_id()))
);

-- source: migration/20261118_41_leader_scope_and_roster_security.sql
drop policy if exists leadership_read on public.leadership_assignments;

-- source: migration/20261118_41_leader_scope_and_roster_security.sql
create policy leadership_read on public.leadership_assignments for select to public
using (public.has_perm('registry.read', org_unit_id) or parishioner_id = (select public.my_parishioner_id()));

-- source: migration/20261120_47_payment_submissions.sql
-- Custom approvers need to read the pending request and its limited ledger
-- row even if they do not have broad finance.read privileges.
drop policy if exists ar_read on public.approval_requests;

-- source: migration/20261120_47_payment_submissions.sql
create policy ar_read on public.approval_requests for select to public using (
  public.has_perm('finance.read') or public.has_perm('finance.approve') or requested_by=auth.uid()
);

-- source: migration/20261120_47_payment_submissions.sql
drop policy if exists ft_read on public.finance_transactions;

-- source: migration/20261120_47_payment_submissions.sql
create policy ft_read on public.finance_transactions for select to public using (
  public.has_perm('finance.read') or public.has_perm('finance.read',coalesce(org_unit_id,jumuiya_id))
  or (parishioner_id is not null and parishioner_id=public.my_parishioner_id())
  or (parishioner_id is null and family_id is not null and family_id=public.my_family_id())
  or (status='pending' and public.has_perm('finance.approve') and exists(
    select 1 from public.approval_requests ar where ar.transaction_id=finance_transactions.id
      and ar.request_type='payment_submission' and ar.status='pending'))
);

-- source: migration/20261120_49_financial_period_reports.sql
alter table public.financial_period_budgets enable row level security;

-- source: migration/20261120_49_financial_period_reports.sql
drop policy if exists financial_period_budgets_read on public.financial_period_budgets;

-- source: migration/20261120_49_financial_period_reports.sql
create policy financial_period_budgets_read on public.financial_period_budgets for select to public
  using (public.has_perm('finance.read') or public.has_perm('finance.read',org_unit_id));

-- source: migration/20261123_53_family_payment_batches.sql
drop policy if exists ft_family_representative_read on public.finance_transactions;

-- source: migration/20261123_53_family_payment_batches.sql
create policy ft_family_representative_read on public.finance_transactions for select to public using (
  parishioner_id is not null and family_id=public.my_family_id() and public.my_family_is_representative()
);

-- source: migration/20261129_53_family_sacraments_attendance.sql
alter table public.parishioner_sacraments enable row level security;

-- source: migration/20261129_53_family_sacraments_attendance.sql
drop policy if exists parishioner_sacraments_read on public.parishioner_sacraments;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create policy parishioner_sacraments_read on public.parishioner_sacraments for select to public
  using (public.has_perm('registry.read') or public.has_perm('registry.read',jumuiya_id)
    or public.has_perm('registry.write',jumuiya_id));

-- source: migration/20261129_53_family_sacraments_attendance.sql
drop policy if exists parishioner_sacraments_insert on public.parishioner_sacraments;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create policy parishioner_sacraments_insert on public.parishioner_sacraments for insert to public
  with check (public.has_perm('registry.write',jumuiya_id));

-- source: migration/20261129_53_family_sacraments_attendance.sql
drop policy if exists parishioner_sacraments_update on public.parishioner_sacraments;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create policy parishioner_sacraments_update on public.parishioner_sacraments for update to public
  using (public.has_perm('registry.write',jumuiya_id))
  with check (public.has_perm('registry.write',jumuiya_id));

-- source: migration/20261129_53_family_sacraments_attendance.sql
drop policy if exists parishioner_sacraments_delete on public.parishioner_sacraments;

-- source: migration/20261129_53_family_sacraments_attendance.sql
create policy parishioner_sacraments_delete on public.parishioner_sacraments for delete to public
  using (public.has_perm('registry.write',jumuiya_id));

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
alter table public.parishioner_sacraments enable row level security;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
drop policy if exists parishioner_sacraments_read on public.parishioner_sacraments;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create policy parishioner_sacraments_read on public.parishioner_sacraments for select to public
  using (public.has_perm('registry.read') or public.has_perm('registry.read',jumuiya_id)
    or public.has_perm('registry.write',jumuiya_id));

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
drop policy if exists parishioner_sacraments_insert on public.parishioner_sacraments;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create policy parishioner_sacraments_insert on public.parishioner_sacraments for insert to public
  with check (public.has_perm('registry.write',jumuiya_id));

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
drop policy if exists parishioner_sacraments_update on public.parishioner_sacraments;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create policy parishioner_sacraments_update on public.parishioner_sacraments for update to public
  using (public.has_perm('registry.write',jumuiya_id))
  with check (public.has_perm('registry.write',jumuiya_id));

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
drop policy if exists parishioner_sacraments_delete on public.parishioner_sacraments;

-- source: migration/20261130_56_family_marriage_sacrament_guard.sql
create policy parishioner_sacraments_delete on public.parishioner_sacraments for delete to public
  using (public.has_perm('registry.write',jumuiya_id));

-- source: patch/2026-11-27_parish_chat.sql
alter table public.chat_rooms enable row level security;

-- source: patch/2026-11-27_parish_chat.sql
alter table public.chat_messages enable row level security;

-- source: patch/2026-11-27_parish_chat.sql
drop policy if exists chat_rooms_read on public.chat_rooms;

-- source: patch/2026-11-27_parish_chat.sql
create policy chat_rooms_read on public.chat_rooms for select to public
  using (public.chat_can_access(parish_id,org_unit_id));

-- source: patch/2026-11-27_parish_chat.sql
drop policy if exists chat_messages_read on public.chat_messages;

-- source: patch/2026-11-27_parish_chat.sql
create policy chat_messages_read on public.chat_messages for select to public
  using (public.chat_can_access(parish_id,org_unit_id));

-- source: patch/2026-11-27_parish_chat.sql
drop policy if exists chat_messages_send on public.chat_messages;

-- source: patch/2026-11-27_parish_chat.sql
create policy chat_messages_send on public.chat_messages for insert to public
  with check (sender_id=auth.uid() and public.chat_can_access(parish_id,org_unit_id));

-- source: patch/2026-11-28_private_chat_scopes.sql
alter table public.chat_room_participants enable row level security;

-- source: patch/2026-11-28_private_chat_scopes.sql
drop policy if exists chat_rooms_read on public.chat_rooms;

-- source: patch/2026-11-28_private_chat_scopes.sql
create policy chat_rooms_read on public.chat_rooms for select to public
  using (public.chat_can_access_scope(parish_id,org_unit_id,family_id,person_key,id));

-- source: patch/2026-11-28_private_chat_scopes.sql
drop policy if exists chat_messages_read on public.chat_messages;

-- source: patch/2026-11-28_private_chat_scopes.sql
create policy chat_messages_read on public.chat_messages for select to public
  using (public.chat_can_access_scope(parish_id,org_unit_id,family_id,person_key,room_id));

-- source: patch/2026-11-28_private_chat_scopes.sql
drop policy if exists chat_messages_send on public.chat_messages;

-- source: patch/2026-11-28_private_chat_scopes.sql
create policy chat_messages_send on public.chat_messages for insert to public
  with check (sender_id=auth.uid() and public.chat_can_access_scope(parish_id,org_unit_id,family_id,person_key,room_id));

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
alter table public.subscription_plans enable row level security;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
alter table public.parish_subscriptions enable row level security;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
alter table public.parish_subscription_events enable row level security;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
drop policy if exists subscription_plans_read on public.subscription_plans;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create policy subscription_plans_read on public.subscription_plans for select to public using(is_active);

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
-- Chat is part of the paid core plan. Keep its data policies aligned with the
-- same subscription check, including the member and family room paths.
drop policy if exists chat_rooms_read on public.chat_rooms;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create policy chat_rooms_read on public.chat_rooms for select to public
  using (public.subscription_core_enabled(parish_id) and
    public.chat_can_access_scope(parish_id,org_unit_id,family_id,person_key,id));

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
drop policy if exists chat_messages_read on public.chat_messages;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create policy chat_messages_read on public.chat_messages for select to public
  using (public.subscription_core_enabled(parish_id) and
    public.chat_can_access_scope(parish_id,org_unit_id,family_id,person_key,room_id));

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
drop policy if exists chat_messages_send on public.chat_messages;

-- source: patch/2026-11-28_subscriptions_and_entitlements.sql
create policy chat_messages_send on public.chat_messages for insert to public
  with check (sender_id=auth.uid() and public.subscription_core_enabled(parish_id) and
    public.chat_can_access_scope(parish_id,org_unit_id,family_id,person_key,room_id));
