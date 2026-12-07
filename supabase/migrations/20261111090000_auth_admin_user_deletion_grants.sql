-- Let a user actually be deleted.
--
-- THE DEFECT. Deleting a user from the dashboard returned 500 and the row stayed in
-- auth.users. Three attempts on 2026-11-11 08:46 UTC failed this way, against two
-- ordinary user accounts -- the accounts are identified in the auth log, not here, since
-- this file is the fix and not the incident record. The log gives the cause exactly:
--
--     ERROR: permission denied for table chats (SQLSTATE 42501)
--
-- GoTrue issues the DELETE as supabase_auth_admin. Seven tables in public reference
-- auth.users with a referential action, so that one DELETE fans out into writes on
-- tables supabase_auth_admin held no privilege on whatsoever -- it had neither SELECT
-- nor DELETE on any of them. public.chats is simply the first one Postgres reaches;
-- granting only chats would move the error to profiles, then user_roles, and so on.
--
-- Note what is NOT wrong here, because both were checked and both would have sent the
-- fix in the wrong direction:
--
--   * No foreign key is blocking. The five tables that reference auth.users with
--     ON DELETE NO ACTION (mmm_models.created_by and .approved_by,
--     model_approvals.approver_id, optimization_scenarios, sales_force_scenarios,
--     scenario_comparisons) hold zero rows for every one of the 19 users. A no-action
--     constraint still has to run a SELECT to prove that, which is why they appear
--     below with SELECT and nothing more.
--
--   * RLS is not involved, although it is enabled on all seven tables. Postgres
--     bypasses row security for referential integrity checks and cascades, so no
--     policy is needed for this role -- and that is also why the symptom was a hard
--     privilege error rather than a cascade silently matching zero rows.
--
-- WHAT THIS GRANTS, and the privilege it costs. Each table gets the least that its own
-- referential action requires. A cascade delete needs DELETE, plus SELECT, because the
-- cascade's WHERE clause reads a column. A SET NULL needs UPDATE on the same grounds.
--
--   cascade from auth.users   chats, profiles, user_roles, company_members
--   cascade from those        messages (from chats),
--                             member_permissions (from company_members)
--   set null                  brands.owner_user_id
--   no action, check only     mmm_models, model_approvals, optimization_scenarios,
--                             sales_force_scenarios, scenario_comparisons
--
-- The real cost is that supabase_auth_admin can now read public.chats and
-- public.messages, which hold conversation content. That is inherent to deleting a
-- user through an ON DELETE CASCADE from auth.users: the role performing the delete
-- must be able to see the rows it removes. The alternative is to drop those two
-- foreign keys and move the cleanup into a SECURITY DEFINER trigger owned by postgres,
-- which keeps the grant off the chat tables entirely. That is a larger change than
-- unblocking deletion and is left as a follow-up rather than folded in here.
--
-- supabase_auth_admin is Supabase's own managed auth role, not an application role, so
-- these grants widen no path that an application user or the anon key can reach.

-- Cascade targets: the delete has to read the rows, then remove them.
grant select, delete on table
  public.chats,
  public.messages,
  public.profiles,
  public.user_roles,
  public.company_members,
  public.member_permissions
to supabase_auth_admin;

-- brands.owner_user_id is ON DELETE SET NULL, so this is an update, not a delete.
-- The column is nullable, so the action cannot fail a not-null constraint.
grant select, update on table public.brands to supabase_auth_admin;

-- No-action constraints: the check is a SELECT looking for orphans. Read only --
-- these tables are never written during a user delete, and must not be.
grant select on table
  public.mmm_models,
  public.model_approvals,
  public.optimization_scenarios,
  public.sales_force_scenarios,
  public.scenario_comparisons
to supabase_auth_admin;
