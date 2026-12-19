import { $, $$, app, esc, toast, errText, rpc, rp, fmtDate } from "./lib.js";

// Platform admin (the app's owner): confirm bank-transfer top-ups, see all workspaces.
export async function renderAdmin(el) {
  el = el || app();
  const [pending, overview] = await Promise.all([rpc("admin_pending_topups"), rpc("admin_overview")]);
  el.innerHTML = `
    <div class="card"><h2 style="margin-top:0">Top-up menunggu (${pending.length})</h2>
      <p class="small muted">Cek dulu transfernya masuk ke rekening kamu, baru konfirmasi. Saldo owner hanya bertambah setelah dikonfirmasi.</p>
      ${pending.length ? `<table><tr><th>Usaha</th><th>Jumlah</th><th>Catatan</th><th></th></tr>${pending.map((p) => `<tr>
        <td>${esc(p.company)}<div class="small muted">${esc(p.code)} · ${fmtDate(p.created_at)}</div></td><td>${rp(p.amount)}</td>
        <td class="small">${esc(p.note || "")}</td>
        <td><div class="row"><button class="primary" data-ok="${p.id}">Transfer masuk</button><button data-no="${p.id}">Tolak</button></div></td></tr>`).join("")}</table>`
        : `<p class="muted">Tidak ada.</p>`}
    </div>
    <div class="card tablewrap"><h2 style="margin-top:0">Semua workspace (${overview.length})</h2>
      <table><tr><th>Usaha</th><th>Status</th><th>Staf</th><th>Saldo</th></tr>${overview.map((c) => `<tr>
        <td>${esc(c.name)}<div class="small muted">${esc(c.code)} · sejak ${fmtDate(c.created_at)}</div></td>
        <td><span class="pill ${c.status === "locked" ? "bad" : c.status === "grace" ? "warn" : "ok"}">${c.status}</span></td>
        <td>${c.staff}</td><td>${rp(c.balance)}</td></tr>`).join("")}</table></div>`;
  const decide = async (id, ok) => {
    try {
      await rpc("admin_decide_topup", { p_request: id, p_confirm: ok, p_note: ok ? "Top-up transfer bank" : null });
      toast(ok ? "Saldo ditambahkan" : "Ditolak"); renderAdmin(el);
    } catch (e) { toast(errText(e), 4500); }
  };
  $$("[data-ok]", el).forEach((b) => (b.onclick = () => confirm("Transfer sudah masuk ke rekening kamu?") && decide(+b.dataset.ok, true)));
  $$("[data-no]", el).forEach((b) => (b.onclick = () => decide(+b.dataset.no, false)));
}
