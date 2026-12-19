-- Selfie retention: the cleanup-selfies Edge Function deletes files older than 90 days.
create or replace function public.old_selfies(p_days int, p_limit int)
returns table (id uuid, selfie_path text) language sql stable security definer set search_path = public as $$
  select a.id, a.selfie_path from attendance a
  where a.selfie_path is not null and a.server_time < now() - make_interval(days => p_days)
  order by a.server_time limit p_limit
$$;
create or replace function public.mark_selfies_removed(p_ids uuid[])
returns void language sql security definer set search_path = public as $$
  update attendance set selfie_path = null where id = any(p_ids)
$$;
revoke execute on function public.old_selfies(int, int) from public, anon, authenticated;
revoke execute on function public.mark_selfies_removed(uuid[]) from public, anon, authenticated;
grant execute on function public.old_selfies(int, int) to service_role;
grant execute on function public.mark_selfies_removed(uuid[]) to service_role;
-- The daily schedule (pg_net call with the CRON_SECRET) is added once the project URL exists.
