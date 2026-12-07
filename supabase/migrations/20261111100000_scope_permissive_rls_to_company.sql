-- Close the policies that gate nothing, and repair the join that made the real ones dead.
--
-- THE DEFECT, part one: anonymous writes.  public.mmm_ui_key_metrics -- the table the
-- pharma dashboard reads -- carried
--
--     mmm_ui_key_metrics_insert   INSERT  to anon, authenticated   using (true)
--     mmm_ui_key_metrics_select   SELECT  to anon, authenticated   using (true)
--
-- The anon key ships inside the frontend bundle, so anyone who had loaded the site
-- could insert rows into the table the dashboard renders.  Nothing had been written
-- through it (0 rows), so this closes a hole rather than cleaning up after one.
--
-- The table and that policy were applied straight to the database and never committed:
-- the database's migration history has create_mmm_ui_key_metrics (20250902030453) and
-- mmm_ui_key_metrics_insert_policy (20250902041918), and supabase/migrations/ has
-- neither.  Same for rls_policy_mmm_model_outputs_public_select (20250902022120) in
-- part two below.  That drift is why a `using (true)` on a tenant table survived
-- unreviewed.
--
-- THE DEFECT, part two, and the one that actually leaked data.  Nine policies across
-- six tables join
--
--     company_members cm ON cm.company_id = <table>.project_id
--
-- but project_id is a brands.id, not a company id (api_auth.py, "Tenancy chain":
-- project -> brands.id -> brands.company_id).  No brand id equals a company id, so the
-- join matched nothing at all: 0 of 142 rows in mmm_models, against 141 under the
-- correct join.  All nine policies were dead.
--
-- Where the table had no other policy -- mmm_models, model_approvals,
-- optimization_scenarios, sales_force_scenarios, scenario_comparisons -- the effect was
-- that authenticated users could read nothing and admins could manage nothing through
-- the client.  The backend never noticed, because it connects as service_role, which
-- holds BYPASSRLS.
--
-- Where the table did have another policy, that policy was the only one doing any work,
-- and on mmm_model_outputs it was `using (true)`.  The three edge functions read that
-- table through the *user's* client and deliberately do not filter by project --
-- orchestrator-stream/index.ts:128 takes the latest 10 rows and leaves the scoping to
-- RLS.  So every signed-in user's assistant context was assembled from every tenant's
-- model outputs.  Measured before this migration: the two members of the smaller
-- tenant could read all 225 rows, 208 of which belong to another company.  That is the
-- leak, and it is the reason this migration goes further than the anon INSERT it
-- started as.
--
-- THE FIX.  Two helpers carry the join once instead of nine times:
-- is_project_member(project) and is_project_admin(project).  SECURITY DEFINER with a
-- pinned search_path, so a policy calling them does not also inherit the RLS of brands
-- and company_members -- the pattern approve_mmm_model() already uses, and what keeps
-- policies from recursing through each other.
--
-- Both require company_members.status = 'active'.  The originals checked no status;
-- mmm_runs_select_member, api_auth.py and approve_mmm_model all do, and a member whose
-- access has not been approved should not be reading a model.  There are 12 active
-- members and 1 pending, with no NULLs, so this excludes exactly the one pending
-- account and no one else.
--
-- ONE DELIBERATE RELAXATION, flagged rather than buried.  The old outputs policy also
-- required mm.is_approved.  Not one of the 142 models is approved -- the governance
-- gate wants convergence evidence these models do not have -- so a literal repair
-- would scope the dashboard correctly and then show nothing.  This migration therefore
-- scopes mmm_model_outputs by company and drops the approval requirement: what a
-- member sees is unchanged, and only what was never theirs is removed.  Approval is
-- still enforced everywhere it decides something -- approve_mmm_model(), and the
-- mmm_models and scenario SELECT policies below, which keep is_approved exactly as
-- they had it.  To restore the stricter reading once something is approved, add an
-- is_approved test to mmm_model_outputs_select_member.
--
-- NOT TOUCHED HERE.  public.aidt_service_override also carries `ALL to authenticated
-- using (true)`.  Its columns -- service_id, tj_name, fee_tjs, annual_volume -- are not
-- CLAIRE's data, so it is left for whoever owns it to decide rather than locked from
-- here.
--
-- Two corrections, added 2026-12-07 once the owner was found.  "Nothing in this
-- repository references it" was true of this repository and wrong about the world: the
-- table is read on every page load by the Agency of Innovation of Tajikistan's
-- service-priority tool, a separate product in the leadership-tool repository, pointed
-- at this database because the organisation had no free Supabase project at the time.
-- And the decision has since been taken -- the table does not stay here with tightened
-- policies, it leaves.  See 20261207103000_drop_aidt_service_override.sql.
--
-- ROWS: none.  This is DDL only.  In particular the 13 mmm_model_outputs rows whose
-- project_id (11111111-2222-3333-4444-555555555555) is not a brand are not deleted;
-- they simply stop being visible to anyone but service_role, which is the right answer
-- for a row with no owner.

-- ---------------------------------------------------------------------------
-- The brands join, written once.
-- ---------------------------------------------------------------------------

create or replace function public.is_project_member(p_project uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
      from public.brands b
      join public.company_members cm on cm.company_id = b.company_id
     where b.id = p_project
       and cm.user_id = auth.uid()
       and cm.status = 'active'::member_status
  );
$$;

comment on function public.is_project_member(uuid) is
  'True when the caller is an active member of the company owning this brand/project. '
  'project_id is a brands.id, never a company id -- see 20261111100000.';

create or replace function public.is_project_admin(p_project uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
      from public.brands b
      join public.company_members cm on cm.company_id = b.company_id
     where b.id = p_project
       and cm.user_id = auth.uid()
       and cm.role = 'admin'::app_role
       and cm.status = 'active'::member_status
  );
$$;

comment on function public.is_project_admin(uuid) is
  'True when the caller is an active admin of the company owning this brand/project.';

-- Only signed-in users ever need these.  Revoking from PUBLIC is not enough on
-- Supabase: default privileges grant EXECUTE to anon directly, so anon has to be named.
-- (Both functions are fail-closed anyway -- auth.uid() is null for anon, so they return
-- false for every input -- but the grant should say what is meant.)
revoke execute on function public.is_project_member(uuid) from public;
revoke execute on function public.is_project_admin(uuid)  from public;
revoke execute on function public.is_project_member(uuid) from anon;
revoke execute on function public.is_project_admin(uuid)  from anon;
grant  execute on function public.is_project_member(uuid) to authenticated;
grant  execute on function public.is_project_admin(uuid)  to authenticated;

-- ---------------------------------------------------------------------------
-- 1. mmm_ui_key_metrics -- the anon INSERT this started as.
--    Writes come from supabase_client.py:318 as service_role, which bypasses RLS, so
--    no write policy is needed.  NOTE: supabase_client.py:24 falls back to the anon
--    key when SUPABASE_SERVICE_ROLE_KEY is unset -- with no INSERT policy that write
--    now fails instead of succeeding, which is the point, but it must fail loudly.
-- ---------------------------------------------------------------------------

drop policy if exists mmm_ui_key_metrics_insert on public.mmm_ui_key_metrics;
drop policy if exists mmm_ui_key_metrics_select on public.mmm_ui_key_metrics;

create policy mmm_ui_key_metrics_select_member
  on public.mmm_ui_key_metrics
  for select to authenticated
  using (public.is_project_member(project_id));

-- ---------------------------------------------------------------------------
-- 2. mmm_model_outputs -- the cross-tenant read.
-- ---------------------------------------------------------------------------

drop policy if exists mmm_model_outputs_select_public on public.mmm_model_outputs;
drop policy if exists "Users can view outputs from approved models" on public.mmm_model_outputs;

create policy mmm_model_outputs_select_member
  on public.mmm_model_outputs
  for select to authenticated
  using (public.is_project_member(project_id));

-- ---------------------------------------------------------------------------
-- 3. The eight remaining dead policies, recreated with the join fixed and their
--    original is_approved / admin semantics kept exactly as they were.
-- ---------------------------------------------------------------------------

drop policy if exists "Users can view approved models from their company" on public.mmm_models;
drop policy if exists "Admins can manage models for their company" on public.mmm_models;

create policy "Users can view approved models from their company"
  on public.mmm_models
  for select to authenticated
  using (is_approved = true and public.is_project_member(project_id));

create policy "Admins can manage models for their company"
  on public.mmm_models
  for all to authenticated
  using (public.is_project_admin(project_id))
  with check (public.is_project_admin(project_id));

-- model_approvals carries no project of its own; it reaches one through its model.
-- The admin ALL policy above is what lets an admin read the unapproved model this
-- subquery looks up.
drop policy if exists "Admins can manage approvals for their company" on public.model_approvals;

create policy "Admins can manage approvals for their company"
  on public.model_approvals
  for all to authenticated
  using (
    exists (
      select 1 from public.mmm_models mm
       where mm.id = model_approvals.model_id
         and public.is_project_admin(mm.project_id)
    )
  )
  with check (
    exists (
      select 1 from public.mmm_models mm
       where mm.id = model_approvals.model_id
         and public.is_project_admin(mm.project_id)
    )
  );

drop policy if exists "Users can view approved scenarios from their company" on public.optimization_scenarios;
drop policy if exists "Admins can manage scenarios for their company" on public.optimization_scenarios;

create policy "Users can view approved scenarios from their company"
  on public.optimization_scenarios
  for select to authenticated
  using (is_approved = true and public.is_project_member(project_id));

create policy "Admins can manage scenarios for their company"
  on public.optimization_scenarios
  for all to authenticated
  using (public.is_project_admin(project_id))
  with check (public.is_project_admin(project_id));

drop policy if exists "Users can view approved sales force scenarios from their compan" on public.sales_force_scenarios;
drop policy if exists "Admins can manage sales force scenarios for their company" on public.sales_force_scenarios;

create policy "Users can view approved sales force scenarios from their compan"
  on public.sales_force_scenarios
  for select to authenticated
  using (is_approved = true and public.is_project_member(project_id));

create policy "Admins can manage sales force scenarios for their company"
  on public.sales_force_scenarios
  for all to authenticated
  using (public.is_project_admin(project_id))
  with check (public.is_project_admin(project_id));

drop policy if exists "Users can view comparisons from their company" on public.scenario_comparisons;

create policy "Users can view comparisons from their company"
  on public.scenario_comparisons
  for select to authenticated
  using (public.is_project_member(project_id));

-- ---------------------------------------------------------------------------
-- 4. The vector tables.  All four were `ALL to authenticated using
--    (auth.role() = 'authenticated')` -- any signed-in user could read or write any
--    tenant's embeddings.  All four are empty and no application code touches them
--    yet, but search_similar_context(), search_similar_metrics() and
--    get_combined_context() are SECURITY INVOKER and each takes project_id as its
--    first argument, so per-project scoping is the access pattern already intended.
-- ---------------------------------------------------------------------------

drop policy if exists "Allow all operations for authenticated users" on public.brand_context_vectors;
drop policy if exists "Allow all operations for authenticated users" on public.combined_vectors;
drop policy if exists "Allow all operations for authenticated users" on public.metric_vectors;
drop policy if exists "Allow all operations for authenticated users" on public.vectorization_jobs;

create policy brand_context_vectors_project_member
  on public.brand_context_vectors
  for all to authenticated
  using (public.is_project_member(project_id))
  with check (public.is_project_member(project_id));

create policy combined_vectors_project_member
  on public.combined_vectors
  for all to authenticated
  using (public.is_project_member(project_id))
  with check (public.is_project_member(project_id));

create policy metric_vectors_project_member
  on public.metric_vectors
  for all to authenticated
  using (public.is_project_member(project_id))
  with check (public.is_project_member(project_id));

create policy vectorization_jobs_project_member
  on public.vectorization_jobs
  for all to authenticated
  using (public.is_project_member(project_id))
  with check (public.is_project_member(project_id));
