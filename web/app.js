import { sb, app, esc, toast, errText, rpc } from "./lib.js";
import { APP_NAME } from "./config.js";
import { renderOwner, renderOwnerLogin, renderSetup } from "./owner.js";
import { renderStaff, renderStaffLogin, renderJoin, syncQueue } from "./staff.js";

document.getElementById("brandName").textContent = APP_NAME;
document.title = APP_NAME;

if ("serviceWorker" in navigator && location.protocol === "https:") {
  navigator.serviceWorker.register("sw.js").catch(() => {});
}

async function sessionKind() {
  const { data } = await sb.auth.getSession();
  const s = data.session;
  if (!s) return { kind: null };
  const isStaff = s.user?.app_metadata?.kind === "staff";
  return { kind: isStaff ? "staff" : "owner", session: s };
}

function renderTopRight(kind) {
  const el = document.getElementById("topRight");
  el.innerHTML = kind ? `<button id="logoutBtn" class="small">Keluar</button>` : "";
  if (kind) document.getElementById("logoutBtn").onclick = async () => {
    if (kind === "staff" && !confirm("Keluar? Untuk masuk lagi kamu perlu kode workspace, nomor HP dan PIN.")) return;
    await sb.auth.signOut();
    location.hash = "#/";
  };
}

function renderHome() {
  app().innerHTML = `
    <div class="narrow">
      <h1>Absensi karyawan pakai HP</h1>
      <p class="muted">Staf absen masuk dan pulang dengan GPS dan selfie. Owner melihat siapa yang hadir, telat, atau absen hari ini.</p>
      <div class="card">
        <h2>Saya staf</h2>
        <p class="muted small">Buka link undangan dari owner, atau masuk dengan kode workspace, nomor HP dan PIN.</p>
        <a class="btn primary" href="#/staff/login">Masuk sebagai staf</a>
      </div>
      <div class="card">
        <h2>Saya owner atau admin</h2>
        <p class="muted small">Daftar gratis, coba 14 hari. Bayar hanya untuk staf yang absen.</p>
        <a class="btn" href="#/owner/login">Masuk atau daftar</a>
      </div>
    </div>`;
}

async function route() {
  const hash = location.hash || "#/";
  const [, section, sub] = hash.split("/");
  const { kind } = await sessionKind();
  renderTopRight(kind);
  try {
    if (section === "join" && sub) return renderJoin(decodeURIComponent(sub));
    if (section === "staff") {
      if (sub === "login") return kind === "staff" ? (location.hash = "#/staff") : renderStaffLogin();
      if (kind !== "staff") return (location.hash = "#/staff/login");
      return renderStaff();
    }
    if (section === "owner") {
      if (sub === "login") return kind === "owner" ? (location.hash = "#/owner") : renderOwnerLogin();
      if (kind !== "owner") return (location.hash = "#/owner/login");
      const ctx = await rpc("my_context");
      const ws = ctx.workspaces.filter((w) => w.role !== "staff");
      if (sub === "setup" || (!ws.length && !ctx.platform_admin)) return renderSetup();
      return renderOwner(ctx, ws);
    }
    if (kind === "staff") return (location.hash = "#/staff");
    if (kind === "owner") return (location.hash = "#/owner");
    renderHome();
  } catch (e) {
    app().innerHTML = `<div class="card narrow"><p>${esc(errText(e))}</p><a class="btn" href="#/">Kembali</a></div>`;
  }
}

window.addEventListener("hashchange", route);
window.addEventListener("online", () => syncQueue().then((n) => n && toast(`${n} absen offline terkirim`)));
sb.auth.onAuthStateChange((event) => { if (event === "SIGNED_OUT") route(); });
route();
