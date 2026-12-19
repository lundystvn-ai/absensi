-- Selfie cleanup schedule. The shared secret is made by the database itself and kept in Vault,
-- so nobody has to type or copy it: pg_cron reads it from Vault, and the cleanup-selfies
-- Edge Function checks it through cron_secret_ok() (service role only).
select vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'absensi_cron_secret',
                           'Shared secret between pg_cron and the cleanup-selfies Edge Function')
where not exists (select 1 from vault.secrets where name = 'absensi_cron_secret');

create or replace function public.cron_secret_ok(p_secret text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(p_secret, '') <> '' and exists (
    select 1 from vault.decrypted_secrets where name = 'absensi_cron_secret' and decrypted_secret = p_secret)
$$;
revoke execute on function public.cron_secret_ok(text) from public, anon, authenticated;
grant execute on function public.cron_secret_ok(text) to service_role;

-- daily at 18:30 UTC = 01:30 WIB
select cron.schedule('absensi-cleanup-selfies', '30 18 * * *', $$
  select net.http_post(
    url := 'https://auuhcguhkgczgcdoghjq.supabase.co/functions/v1/cleanup-selfies',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret',
      (select decrypted_secret from vault.decrypted_secrets where name = 'absensi_cron_secret')),
    body := '{}'::jsonb)
$$);
