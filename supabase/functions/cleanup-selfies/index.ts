// cleanup-selfies: deletes selfie photos older than 90 days (UU PDP: keep only as long as needed).
// Called daily by pg_cron through pg_net with the x-cron-secret header (secret kept in Vault).
import { createClient } from "npm:@supabase/supabase-js@2";

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});

Deno.serve(async (req) => {
  // the secret lives in Vault (see migration 0007); the database checks it
  const { data: ok } = await admin.rpc("cron_secret_ok", { p_secret: req.headers.get("x-cron-secret") ?? "" });
  if (ok !== true) return new Response("forbidden", { status: 403 });
  let removed = 0;
  for (let round = 0; round < 20; round++) {
    const { data, error } = await admin.rpc("old_selfies", { p_days: 90, p_limit: 500 });
    if (error) return new Response(JSON.stringify({ error: error.message }), { status: 500 });
    const rows = (data ?? []) as { id: string; selfie_path: string }[];
    if (!rows.length) break;
    const { error: rmErr } = await admin.storage.from("selfies").remove(rows.map((r) => r.selfie_path));
    if (rmErr) return new Response(JSON.stringify({ error: rmErr.message }), { status: 500 });
    const { error: mkErr } = await admin.rpc("mark_selfies_removed", { p_ids: rows.map((r) => r.id) });
    if (mkErr) return new Response(JSON.stringify({ error: mkErr.message }), { status: 500 });
    removed += rows.length;
  }
  return new Response(JSON.stringify({ removed }), { headers: { "Content-Type": "application/json" } });
});
