-- Anonymous visitors may only look up an invite; everything else needs a sign-in.
-- Postgres gives EXECUTE on new functions to PUBLIC, and anon inherits it, so revoking from
-- anon alone is not enough: revoke from PUBLIC too. Signed-in users keep the explicit grant
-- Supabase gives "authenticated" (functions revoked from authenticated earlier stay revoked).
revoke execute on all functions in schema public from public, anon;
alter default privileges in schema public revoke execute on functions from public, anon;
grant execute on function public.invite_info(text) to anon;
