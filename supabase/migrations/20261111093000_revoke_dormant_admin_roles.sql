-- Revoke admin from three accounts that are not used.
--
-- As of 2026-11-11 five accounts held an admin role. Three had not signed in for a
-- long time or at all:
--
--   designer@gmail.com        admin, never signed in, no company_members row
--   hemantarya02@gmail.com    admin, last sign-in 2025-08-29
--   finance@gmail.com         admin + commercial, last sign-in 2025-08-26
--
-- The accounts stay; only the admin grant goes. Two are kept deliberately:
-- fayoz.azami@trigma.ai (the operator) and trigma@gmail.com, which is also an enforced
-- company admin last used 2026-02-01 and is left for a separate decision.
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
--   designer        user_roles admin, no membership -> NOT an app admin. The grant
--                                                      bought an "admin" display label,
--                                                      the admin persona prompt, and
--                                                      read access to all of user_roles
--                                                      (see below). No Admin Panel, no
--                                                      admin RPC, no admin policy.
--   hemantarya02    admin in both tables            -> admin, enforced server-side, and
--                                                      the only one of the three that
--                                                      deleting from user_roles alone
--                                                      would NOT have revoked.
--   finance         user_roles admin, membership 'finance'
--                                                   -> NOT an app admin either; the
--                                                      membership row is the one read.
--
-- The one thing a user_roles admin row did buy is the policy "Admins can view all
-- roles" on public.user_roles, which calls get_user_role(auth.uid()) -- the single place
-- in the database that reads user_roles at all. That let designer and finance read the
-- whole role roster. Narrow, but real, and reason enough to remove the rows.
--
-- Worth noting while reading that policy: get_user_role() is
-- "select role from user_roles where user_id = $1 limit 1" with no ordering, so for an
-- account holding several rows -- finance held both 'admin' and 'commercial' -- which
-- role it returns is undetermined. Removing the admin row makes that moot here, but the
-- function is worth fixing on its own.
--
-- hemantarya02 is demoted rather than unenrolled: dropping the membership row would
-- leave an account with no membership at all, which is designer's shape and the one
-- that produced a stray role nobody intended. 'commercial' is the enum's ordinary
-- non-privileged role and the one most accounts already carry.
--
-- Reversing this is two inserts and one update. Nothing is deleted but role grants --
-- no account, chat, brand or model is touched.
--
-- Matching on email rather than uuid keeps this readable and auditable. On a fresh
-- database these accounts do not exist, both statements match zero rows, and the
-- migration is a no-op.

-- The user_roles copy, for all three.
delete from public.user_roles
where role = 'admin'::public.app_role
  and user_id in (
    select id from auth.users
    where email in (
      'designer@gmail.com',
      'hemantarya02@gmail.com',
      'finance@gmail.com'
    )
  );

-- The company_members copy, which is the one the server-side checks enforce.
-- Only hemantarya02 holds admin here; designer has no row and finance is 'finance'.
update public.company_members
set role = 'commercial'::public.app_role
where role = 'admin'::public.app_role
  and user_id in (
    select id from auth.users where email = 'hemantarya02@gmail.com'
  );
