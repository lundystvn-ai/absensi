// staff-auth: staff join (invite link + new PIN) and staff sign-in (workspace code + phone + PIN).
// Staff have no email. Each staff membership gets its own hidden auth user, and this function
// hands back a one-time token that the app swaps for a normal Supabase session.
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});

const staffEmail = (memberId: string) => `s-${memberId}@staff.absensi.invalid`;

function randomPassword() {
  const b = new Uint8Array(32);
  crypto.getRandomValues(b);
  return btoa(String.fromCharCode(...b));
}

async function ensureUser(r: { member_id: string; user_id: string | null }) {
  if (r.user_id) return r.user_id;
  const { data, error } = await admin.auth.admin.createUser({
    email: staffEmail(r.member_id),
    password: randomPassword(),
    email_confirm: true,
    app_metadata: { kind: "staff", member_id: r.member_id },
  });
  if (error || !data.user) throw new Error("create_user_failed");
  const { error: linkErr } = await admin.rpc("link_member_user", { p_member: r.member_id, p_user: data.user.id });
  if (linkErr) throw new Error("link_failed");
  return data.user.id;
}

async function sessionToken(memberId: string) {
  const { data, error } = await admin.auth.admin.generateLink({ type: "magiclink", email: staffEmail(memberId) });
  if (error || !data?.properties?.hashed_token) throw new Error("token_failed");
  return data.properties.hashed_token;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  let body: Record<string, string>;
  try { body = await req.json(); } catch { return json({ error: "bad_json" }, 400); }
  const pin = String(body.pin ?? "");
  const device = String(body.device ?? "");
  try {
    let res;
    if (body.action === "join") {
      res = await admin.rpc("staff_join", { p_token: String(body.token ?? ""), p_pin: pin, p_device: device });
    } else if (body.action === "login") {
      res = await admin.rpc("staff_login_check", {
        p_code: String(body.code ?? ""), p_phone: String(body.phone ?? ""), p_pin: pin, p_device: device,
      });
    } else {
      return json({ error: "bad_action" }, 400);
    }
    if (res.error) return json({ error: "server" }, 500);
    const r = res.data as { error?: string; member_id: string; user_id: string | null; until?: string };
    if (r.error) return json({ error: r.error, until: r.until }, r.error === "device_pending" ? 409 : 401);
    const userId = await ensureUser(r);
    try {
      return json({ token_hash: await sessionToken(r.member_id) });
    } catch {
      // fallback: rotate the hidden password and hand it over once
      const password = randomPassword();
      const { error } = await admin.auth.admin.updateUserById(userId, { password });
      if (error) throw new Error("token_failed");
      return json({ email: staffEmail(r.member_id), password });
    }
  } catch (e) {
    return json({ error: (e as Error).message || "server" }, 500);
  }
});
