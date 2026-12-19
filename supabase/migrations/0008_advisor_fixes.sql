-- Security Advisor clean-up: fixed search_path on helper functions, pg_net out of public.
-- The 28 warnings left are on purpose: every SECURITY DEFINER RPC checks the caller itself
-- (is_manager / is_owner / is_platform_admin / auth.uid()), and invite_info is the public invite lookup.
alter function public.norm_phone(text) set search_path = '';
alter function public.make_token() set search_path = '';
alter function public.haversine_m(double precision, double precision, double precision, double precision) set search_path = '';
drop extension if exists pg_net;
create extension pg_net with schema extensions;
