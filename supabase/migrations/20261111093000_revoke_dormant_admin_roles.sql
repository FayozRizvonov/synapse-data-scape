-- Revoke admin from three accounts that are not used.
--
-- As of 2026-11-11 five accounts held an admin role. Three had not signed in for a
-- long time or at all. They are identified below by the first segment of their
-- auth.users id rather than by address: this repository is public, and which person
-- holds which grant is not something it needs to publish.
--
--   53de08e4   admin, never signed in, no company_members row
--   e29c938b   admin, last sign-in 2025-08-29
--   6475102a   admin + commercial, last sign-in 2025-08-26
--
-- The accounts stay; only the admin grant goes. Two are kept deliberately: the
-- operator's own account, and one further enforced company admin last used
-- 2026-02-01, which is left for a separate decision.
--
-- WHY THIS TOUCHES TWO TABLES. Admin is stored twice, and only one copy grants admin
-- access. Every gate that matters reads company_members:
--
--   * src/contexts/AuthContext.tsx sets isCompanyAdmin from company_members.role alone
--     (:65). Its user_roles fallback (:80-90) sets isCompanyAdmin = false explicitly,
--     so a user_roles row can never open the Admin Panel.
--   * All fifteen role-gated RLS policies read company_members. Not one reads
--     user_roles, and there is no has_role() function.
--   * The five admin RPCs -- list_company_members, list_member_permissions_for_admin,
--     list_pending_members, admin_approve_member, admin_set_permission -- are all
--     SECURITY DEFINER and all check company_members.role = 'admin'.
--
-- So the effective grant per account was:
--
--   53de08e4   user_roles admin, no membership -> NOT an app admin. The grant
--                                                 bought an "admin" display label, the
--                                                 admin persona prompt, and read access
--                                                 to all of user_roles (see below). No
--                                                 Admin Panel, no admin RPC, no admin
--                                                 policy.
--   e29c938b   admin in both tables            -> admin, enforced server-side, and the
--                                                 only one of the three that deleting
--                                                 from user_roles alone would NOT have
--                                                 revoked.
--   6475102a   user_roles admin, membership 'finance'
--                                              -> NOT an app admin either; the
--                                                 membership row is the one read.
--
-- The one thing a user_roles admin row did buy is the policy "Admins can view all
-- roles" on public.user_roles, which calls get_user_role(auth.uid()) -- the single place
-- in the database that reads user_roles at all. That let 53de08e4 and 6475102a read the
-- whole role roster. Narrow, but real, and reason enough to remove the rows.
--
-- Worth noting while reading that policy: get_user_role() is
-- "select role from user_roles where user_id = $1 limit 1" with no ordering, so for an
-- account holding several rows -- 6475102a held both 'admin' and 'commercial' -- which
-- role it returns is undetermined. Removing the admin row makes that moot here, but the
-- function is worth fixing on its own.
--
-- e29c938b is demoted rather than unenrolled: dropping the membership row would
-- leave an account with no membership at all, which is 53de08e4's shape and the one
-- that produced a stray role nobody intended. 'commercial' is the enum's ordinary
-- non-privileged role and the one most accounts already carry.
--
-- Reversing this is two inserts and one update. Nothing is deleted but role grants --
-- no account, chat, brand or model is touched.
--
-- Matching on auth.users id rather than on email keeps the addresses out of a public
-- repository, and is the more exact match in any case: an address can be changed, an id
-- cannot. The cost is that the statements no longer read as English, which is what the
-- comments above are for. On a fresh database these ids do not exist, both statements
-- match zero rows, and the migration is a no-op.

-- The user_roles copy, for all three.
delete from public.user_roles
where role = 'admin'::public.app_role
  and user_id in (
    '53de08e4-54d1-40fc-8df5-73e59255f558',   -- never signed in, no membership
    'e29c938b-e19f-42b6-bd5c-86201c42a156',   -- admin in both tables
    '6475102a-a76c-4566-b406-bc2b9b998b56'    -- membership is 'finance'
  );

-- The company_members copy, which is the one the server-side checks enforce. Only
-- e29c938b holds admin here; 53de08e4 has no row and 6475102a is 'finance'.
update public.company_members
set role = 'commercial'::public.app_role
where role = 'admin'::public.app_role
  and user_id = 'e29c938b-e19f-42b6-bd5c-86201c42a156';
