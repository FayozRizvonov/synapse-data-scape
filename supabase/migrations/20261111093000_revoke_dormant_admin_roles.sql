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
-- WHY THIS TOUCHES TWO TABLES. Admin is stored twice and the two copies disagree.
-- src/contexts/AuthContext.tsx resolves a role as "prefer company_members, fall back to
-- user_roles", while the security-definer functions list_company_members() and
-- is_company_admin() (20250822133000_admin_list_company_members.sql) read
-- company_members.role and never look at user_roles. So the effective grant differs per
-- account, and deleting from user_roles alone would not have revoked anything from the
-- one account that mattered most:
--
--   designer        user_roles admin, no membership -> admin, via the fallback
--   hemantarya02    admin in both tables            -> admin, enforced server-side
--   finance         user_roles admin, membership 'finance'
--                                                   -> NOT admin; the membership row
--                                                      shadows it and the server-side
--                                                      check never sees user_roles
--
-- finance@gmail.com is therefore already not an admin in practice. Its user_roles row
-- is removed anyway, because that latent grant would activate the moment its
-- company_members row were deleted -- which is exactly the state designer@gmail.com is
-- in, and is how that account came to hold admin without anyone intending it.
--
-- hemantarya02 is demoted rather than unenrolled: dropping the membership row would
-- hand it designer's problem, an account with no membership falling back to whatever
-- user_roles says. 'commercial' is the enum's ordinary non-privileged role and the one
-- most accounts already carry.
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
