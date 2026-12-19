import { sb, $, $$, app, esc, toast, errText, rpc, rp, fmtTime, fmtDate, todayISO } from "./lib.js";
import { renderAdmin } from "./admin.js";

// ---------- sign in / sign up ----------
export function renderOwnerLogin() {
  let mode = "login";
  const draw = () => {
    app().innerHTML = `
      <form class="card narrow" id="ownerForm">
        <h1>${mode === "login" ? "Masuk owner" : "Daftar owner"}</h1>
        <label for="email">Email</label><input id="email" type="email" autocomplete="email" required>
        <label for="pw">Password</label><input id="pw" type="password" minlength="8" autocomplete="${mode === "login" ? "current-password" : "new-password"}" required>
        <button class="primary block">${mode === "login" ? "Masuk" : "Daftar"}</button>
        <p class="small muted">${mode === "login" ? `Belum punya akun? <a href="#" id="swap">Daftar gratis</a>` : `Sudah punya akun? <a href="#" id="swap">Masuk</a>`}</p>
        ${mode === "login" ? `<p class="small"><a href="#" id="forgot">Lupa password?</a></p>` : ""}
      </form>`;
    $("#swap").onclick = (e) => { e.preventDefault(); mode = mode === "login" ? "signup" : "login"; draw(); };
    const f = $("#forgot");
    if (f) f.onclick = async (e) => {
      e.preventDefault();
      const email = $("#email").value.trim();
      if (!email) return toast("Isi email dulu.");
      const { error } = await sb.auth.resetPasswordForEmail(email, { redirectTo: location.origin + location.pathname + "#/owner" });
      toast(error ? errText(error) : "Link reset password dikirim ke email kamu.", 4000);
    };
    $("#ownerForm").onsubmit = async (ev) => {
      ev.preventDefault();
      const btn = ev.submitter; btn.disabled = true;
      const email = $("#email").value.trim(), password = $("#pw").value;
      try {
        if (mode === "login") {
          const { error } = await sb.auth.signInWithPassword({ email, password });
          if (error) throw error;
          location.hash = "#/owner";
        } else {
          const { data, error } = await sb.auth.signUp({ email, password,
            options: { emailRedirectTo: location.origin + location.pathname + "#/owner/setup" } });
          if (error) throw error;
          if (data.session) location.hash = "#/owner/setup";
          else app().innerHTML = `<div class="card narrow"><h1>Cek email kamu</h1><p class="muted">Kami kirim link konfirmasi ke <b>${esc(email)}</b>. Buka link itu untuk lanjut membuat workspace.</p></div>`;
        }
      } catch (e) { toast(errText(e), 4500); btn.disabled = false; }
    };
  };
  draw();
}

export function renderSetup() {
  app().innerHTML = `
    <form class="card narrow" id="setupForm">
      <h1>Buat workspace</h1>
      <p class="muted small">Satu workspace untuk satu usaha. Gratis 14 hari, lalu Rp8.000 per staf yang absen per bulan (minimal Rp49.000).</p>
      <label for="cname">Nama usaha</label><input id="cname" required maxlength="80" placeholder="contoh: Kopi Senja">
      <label for="oname">Nama kamu</label><input id="oname" required maxlength="80">
      <button class="primary block">Buat workspace</button>
    </form>`;
  $("#setupForm").onsubmit = async (ev) => {
    ev.preventDefault();
    const btn = ev.submitter; btn.disabled = true;
    try {
      const c = await rpc("create_workspace", { p_company_name: $("#cname").value, p_owner_name: $("#oname").value });
      localStorage.setItem("absensi_ws", c.id);
      toast(`Workspace dibuat. Kodenya ${c.code}`, 4000);
      location.hash = "#/owner";
    } catch (e) { toast(errText(e), 4500); btn.disabled = false; }
  };
}

// ---------- dashboard ----------
let state = { ws: null, tab: "today", ctx: null, company: null };

export async function renderOwner(ctx, workspaces) {
  state.ctx = ctx;
  if (!workspaces.length) return renderAdmin(); // platform admin with no workspace of their own
  const saved = localStorage.getItem("absensi_ws");
  state.ws = workspaces.find((w) => w.id === saved) || workspaces[0];
  localStorage.setItem("absensi_ws", state.ws.id);
  const { data: company } = await sb.from("companies").select("*").eq("id", state.ws.id).single();
  state.company = company;
  const isOwner = state.ws.role === "owner";
  const tabs = [["today", "Hari ini"], ["staff", "Staf"], ["places", "Lokasi & shift"], ["report", "Laporan"]];
  if (isOwner) tabs.push(["billing", "Saldo"]);
  tabs.push(["settings", "Pengaturan"]);
  if (ctx.platform_admin) tabs.push(["admin", "Admin"]);

  app().innerHTML = `
    <div class="row" style="justify-content:space-between">
      <div><h1 style="margin-bottom:2px">${esc(company.name)}</h1>
        <span class="muted small">Kode workspace <code>${esc(company.code)}</code></span></div>
      ${workspaces.length > 1 ? `<select id="wsPick" style="width:auto">${workspaces.map((w) => `<option value="${w.id}" ${w.id === state.ws.id ? "selected" : ""}>${esc(w.name)}</option>`).join("")}</select>` : ""}
    </div>
    <div id="statusBanner"></div>
    <nav class="tabs">${tabs.map(([k, l]) => `<button data-tab="${k}" class="${state.tab === k ? "on" : ""}">${l}</button>`).join("")}</nav>
    <section id="tab"></section>`;
  const p = $("#wsPick");
  if (p) p.onchange = () => { localStorage.setItem("absensi_ws", p.value); renderOwner(ctx, workspaces); };
  $$(".tabs button").forEach((b) => (b.onclick = () => { state.tab = b.dataset.tab; renderOwner(ctx, workspaces); }));
  statusBanner(company, isOwner);
  if (!tabs.some(([k]) => k === state.tab)) state.tab = "today";
  const fn = { today: tabToday, staff: tabStaff, places: tabPlaces, report: tabReport, billing: tabBilling,
               settings: tabSettings, admin: () => renderAdmin($("#tab")) }[state.tab];
  try { await fn($("#tab")); } catch (e) { $("#tab").innerHTML = `<div class="card">${esc(errText(e))}</div>`; }
}

async function statusBanner(c, isOwner) {
  const el = $("#statusBanner");
  if (c.status === "locked") el.innerHTML = `<div class="banner bad">Workspace dikunci karena saldo kurang. Staf tetap bisa absen, tapi data tidak bisa diubah sampai saldo diisi.</div>`;
  else if (c.status === "grace") el.innerHTML = `<div class="banner warn">Saldo kurang untuk tagihan bulan lalu. Isi saldo sebelum ${fmtDate(c.grace_until)} agar workspace tidak dikunci.</div>`;
  else if (c.status === "trial") el.innerHTML = `<div class="banner ok">Masa coba gratis sampai ${fmtDate(c.trial_ends_at)}.</div>`;
  if (isOwner && (c.status === "active" || c.status === "trial")) {
    try {
      const b = await rpc("billing_summary", { p_company: c.id });
      if (b.low_balance && c.status === "active")
        el.innerHTML += `<div class="banner warn">Saldo ${rp(b.balance)} kurang dari perkiraan tagihan ${rp(b.this_month.amount)} tanggal ${fmtDate(b.next_bill_date)}.</div>`;
    } catch { /* banner is optional */ }
  }
}

// ---------- tab: today ----------
async function tabToday(el, day) {
  day = day || todayISO(state.company.timezone);
  const rows = await rpc("today_board", { p_company: state.ws.id, p_day: day });
  const tz = state.company.timezone;
  const count = (s) => rows.filter((r) => r.status === s).length;
  const late = rows.filter((r) => r.late_min > 0).length;
  const outside = rows.filter((r) => r.outside).length;
  el.innerHTML = `
    <div class="row"><input type="date" id="day" value="${day}" style="width:auto"><button id="refresh">Muat ulang</button></div>
    <div class="stats" style="margin-top:12px">
      <div class="stat"><span class="muted small">Sedang masuk</span><b>${count("in")}</b></div>
      <div class="stat"><span class="muted small">Sudah pulang</span><b>${count("out")}</b></div>
      <div class="stat"><span class="muted small">Belum absen</span><b>${count("absent")}</b></div>
      <div class="stat"><span class="muted small">Telat</span><b>${late}</b></div>
      <div class="stat"><span class="muted small">Di luar lokasi</span><b>${outside}</b></div>
    </div>
    <div class="card tablewrap">
      ${rows.length ? `<table><tr><th>Staf</th><th>Masuk</th><th>Pulang</th><th>Catatan</th><th class="hide-sm">Selfie</th></tr>
      ${rows.map((r) => `<tr>
        <td>${esc(r.full_name)}<div class="small muted">${esc(r.shift_name || "")}</div></td>
        <td>${fmtTime(r.first_in, tz)}</td><td>${fmtTime(r.last_out, tz)}</td>
        <td>${r.status === "absent" ? `<span class="pill">belum absen</span>` : ""}
            ${r.late_min > 0 ? `<span class="pill bad">telat ${r.late_min} mnt</span>` : ""}
            ${r.outside ? `<span class="pill warn">di luar lokasi${r.distance_in != null ? ` (${r.distance_in} m)` : ""}</span>` : ""}
            ${r.offline ? `<span class="pill">offline</span>` : ""}
            ${r.time_gap ? `<span class="pill" title="Jam di HP jauh dari jam server saat terkirim. Cek apakah jam absen ini wajar.">cek jam</span>` : ""}</td>
        <td class="hide-sm">${r.selfie_in ? `<img class="thumb" data-path="${esc(r.selfie_in)}" alt="selfie masuk">` : ""}
            ${r.selfie_out ? `<img class="thumb" data-path="${esc(r.selfie_out)}" alt="selfie pulang">` : ""}</td></tr>`).join("")}
      </table>` : `<p class="muted">Belum ada staf. Tambahkan di tab Staf.</p>`}
    </div>`;
  $("#refresh").onclick = () => tabToday(el, $("#day").value);
  $("#day").onchange = () => tabToday(el, $("#day").value);
  const imgs = $$(".thumb", el);
  if (imgs.length) {
    const { data } = await sb.storage.from("selfies").createSignedUrls(imgs.map((i) => i.dataset.path), 300);
    (data || []).forEach((d, i) => { if (d.signedUrl) imgs[i].src = d.signedUrl; });
    imgs.forEach((i) => (i.onclick = () => {
      const dlg = document.createElement("dialog");
      dlg.innerHTML = `<img class="selfie" src="${i.src}" alt=""><button class="block" autofocus>Tutup</button>`;
      document.body.appendChild(dlg); dlg.showModal();
      dlg.querySelector("button").onclick = () => { dlg.close(); dlg.remove(); };
    }));
  }
}

// ---------- tab: staff ----------
const inviteUrl = (t) => `${location.origin}${location.pathname}#/join/${encodeURIComponent(t)}`;
const waLink = (phone, text) => `https://wa.me/${phone}?text=${encodeURIComponent(text)}`;

async function tabStaff(el) {
  const [{ data: members }, { data: shifts }, { data: branches }] = await Promise.all([
    sb.from("members").select("id,company_id,user_id,role,full_name,phone,device_id,pending_device_id,invite_token,invite_expires_at,shift_id,branch_id,active,created_at").eq("company_id", state.ws.id).order("role").order("full_name"),
    sb.from("shifts").select("*").eq("company_id", state.ws.id).order("start_time"),
    sb.from("branches").select("*").eq("company_id", state.ws.id).order("name"),
  ]);
  const opt = (list, sel) => `<option value="">–</option>` + list.map((x) => `<option value="${x.id}" ${x.id === sel ? "selected" : ""}>${esc(x.name)}</option>`).join("");
  const staff = members.filter((m) => m.role === "staff");
  const statusOf = (m) => !m.active ? `<span class="pill">nonaktif</span>`
    : m.pending_device_id ? `<span class="pill warn">minta ganti HP</span>`
    : m.invite_token ? `<span class="pill warn">belum gabung</span>` : `<span class="pill ok">aktif</span>`;
  el.innerHTML = `
    <form class="card" id="addStaff">
      <h2 style="margin-top:0">Tambah staf</h2>
      <div class="grid2">
        <div><label for="sName">Nama</label><input id="sName" required maxlength="80"></div>
        <div><label for="sPhone">Nomor HP</label><input id="sPhone" inputmode="tel" required placeholder="08…"></div>
        <div><label for="sShift">Shift</label><select id="sShift">${opt(shifts, shifts[0]?.id)}</select></div>
        <div><label for="sBranch">Lokasi</label><select id="sBranch">${opt(branches, branches[0]?.id)}</select></div>
      </div>
      <button class="primary block">Tambah dan buat link undangan</button>
    </form>
    <div class="card tablewrap">
      <h2 style="margin-top:0">Staf (${staff.length})</h2>
      ${staff.length ? `<table><tr><th>Nama</th><th>Status</th><th class="hide-sm">Shift</th><th class="hide-sm">Lokasi</th><th></th></tr>
      ${staff.map((m) => `<tr data-id="${m.id}">
        <td>${esc(m.full_name)}<div class="small muted">${esc(m.phone)}</div></td><td>${statusOf(m)}</td>
        <td class="hide-sm"><select data-f="shift">${opt(shifts, m.shift_id)}</select></td>
        <td class="hide-sm"><select data-f="branch">${opt(branches, m.branch_id)}</select></td>
        <td><div class="row">
          ${m.invite_token ? `<button data-a="invite">Undangan</button>` : ""}
          ${m.pending_device_id ? `<button data-a="approve" class="primary">Setujui HP</button><button data-a="deny">Tolak</button>` : ""}
          ${!m.invite_token && m.active ? `<button data-a="reset">Reset PIN</button>` : ""}
          <button data-a="toggle" class="${m.active ? "danger" : ""}">${m.active ? "Nonaktifkan" : "Aktifkan"}</button>
        </div></td></tr>`).join("")}</table>` : `<p class="muted">Belum ada staf.</p>`}
    </div>
    <div class="card"><h2 style="margin-top:0">Owner dan admin</h2>
      ${members.filter((m) => m.role !== "staff").map((m) => `<div>${esc(m.full_name)} <span class="pill">${m.role}</span></div>`).join("")}
      <p class="small muted">Akun owner dan admin gratis dan tidak dihitung di tagihan.</p></div>`;

  $("#addStaff").onsubmit = async (ev) => {
    ev.preventDefault();
    const btn = ev.submitter; btn.disabled = true;
    try {
      const m = await rpc("add_staff", { p_company: state.ws.id, p_name: $("#sName").value, p_phone: $("#sPhone").value,
        p_shift: $("#sShift").value || null, p_branch: $("#sBranch").value || null });
      await showInvite(m);
      tabStaff(el);
    } catch (e) { toast(errText(e), 4500); btn.disabled = false; }
  };
  $$("tr[data-id]", el).forEach((tr) => {
    const m = staff.find((x) => x.id === tr.dataset.id);
    $$("select[data-f]", tr).forEach((s) => (s.onchange = async () => {
      try {
        await rpc("update_staff", { p_member: m.id, p_name: m.full_name, p_phone: m.phone,
          p_shift: $('select[data-f="shift"]', tr).value || null, p_branch: $('select[data-f="branch"]', tr).value || null });
        toast("Tersimpan");
      } catch (e) { toast(errText(e), 4500); }
    }));
    $$("button[data-a]", tr).forEach((b) => (b.onclick = async () => {
      try {
        const a = b.dataset.a;
        if (a === "invite") return showInvite(m);
        if (a === "approve") { await rpc("approve_device", { p_member: m.id, p_approve: true }); toast("HP baru disetujui. Staf bisa masuk lagi."); }
        if (a === "deny") { await rpc("approve_device", { p_member: m.id, p_approve: false }); toast("Permintaan ganti HP ditolak."); }
        if (a === "reset") {
          if (!confirm(`Reset PIN ${m.full_name}? HP yang terhubung juga dilepas, dan staf perlu membuka link baru.`)) return;
          const t = await rpc("reset_staff_pin", { p_member: m.id });
          await showInvite({ ...m, invite_token: t });
        }
        if (a === "toggle") await rpc("set_member_active", { p_member: m.id, p_active: !m.active });
        tabStaff(el);
      } catch (e) { toast(errText(e), 4500); }
    }));
  });
}

async function showInvite(m) {
  const url = inviteUrl(m.invite_token);
  const msg = `Halo ${m.full_name}, ini link absensi ${state.company.name}. Buka di HP kamu dan buat PIN 6 angka: ${url}\nKode workspace: ${state.company.code}`;
  const dlg = document.createElement("dialog");
  dlg.innerHTML = `<h2>Undangan untuk ${esc(m.full_name)}</h2>
    <p class="small muted">Berlaku 7 hari dan hanya bisa dipakai sekali. Staf membuka link ini di HP-nya sendiri.</p>
    <div class="center"><div class="qr"><canvas id="qrc"></canvas></div></div>
    <label>Link</label><input readonly value="${esc(url)}" id="invUrl">
    <div class="row" style="margin-top:10px">
      <button id="copyInv">Salin link</button>
      <a class="btn primary" target="_blank" rel="noopener" href="${esc(waLink(m.phone, msg))}">Kirim lewat WhatsApp</a>
      <button id="closeInv">Tutup</button></div>`;
  document.body.appendChild(dlg); dlg.showModal();
  try {
    const QR = (await import("https://esm.sh/qrcode@1.5.4")).default;
    await QR.toCanvas(dlg.querySelector("#qrc"), url, { width: 220, margin: 1 });
  } catch { dlg.querySelector(".qr").remove(); }
  dlg.querySelector("#copyInv").onclick = async () => {
    try { await navigator.clipboard.writeText(url); toast("Link disalin"); } catch { dlg.querySelector("#invUrl").select(); }
  };
  dlg.querySelector("#closeInv").onclick = () => { dlg.close(); dlg.remove(); };
}

// ---------- tab: places and shifts ----------
async function tabPlaces(el) {
  const [{ data: branches }, { data: shifts }] = await Promise.all([
    sb.from("branches").select("*").eq("company_id", state.ws.id).order("name"),
    sb.from("shifts").select("*").eq("company_id", state.ws.id).order("start_time"),
  ]);
  el.innerHTML = `
    <div class="card">
      <h2 style="margin-top:0">Lokasi kerja</h2>
      <p class="small muted">Absen di luar radius tetap tercatat, tapi ditandai "di luar lokasi".</p>
      ${branches.length ? `<table><tr><th>Nama</th><th>Radius</th><th class="hide-sm">Titik</th><th></th></tr>${branches.map((b) => `<tr>
        <td>${esc(b.name)}</td><td>${b.radius_m} m</td>
        <td class="hide-sm"><a target="_blank" rel="noopener" href="https://www.google.com/maps?q=${b.lat},${b.lng}">${b.lat.toFixed(5)}, ${b.lng.toFixed(5)}</a></td>
        <td><button data-del-branch="${b.id}" class="danger">Hapus</button></td></tr>`).join("")}</table>` : `<p class="muted">Belum ada lokasi. Tanpa lokasi, absen tidak dicek jaraknya.</p>`}
      <form id="addBranch">
        <div class="grid2">
          <div><label for="bName">Nama lokasi</label><input id="bName" required placeholder="contoh: Toko utama"></div>
          <div><label for="bRad">Radius (meter)</label><input id="bRad" type="number" min="20" max="5000" value="100" required></div>
          <div><label for="bLat">Latitude</label><input id="bLat" required inputmode="decimal"></div>
          <div><label for="bLng">Longitude</label><input id="bLng" required inputmode="decimal"></div>
        </div>
        <div class="row" style="margin-top:10px"><button type="button" id="useHere">Pakai lokasi saya sekarang</button>
          <button class="primary">Simpan lokasi</button></div>
      </form>
    </div>
    <div class="card">
      <h2 style="margin-top:0">Shift</h2>
      <p class="small muted">Staf dihitung telat kalau absen masuk lewat dari jam mulai ditambah toleransi.</p>
      ${shifts.length ? `<table><tr><th>Nama</th><th>Jam</th><th>Toleransi</th><th></th></tr>${shifts.map((s) => `<tr>
        <td>${esc(s.name)}</td><td>${s.start_time.slice(0, 5)}–${s.end_time.slice(0, 5)}</td><td>${s.grace_min} mnt</td>
        <td><button data-del-shift="${s.id}" class="danger">Hapus</button></td></tr>`).join("")}</table>` : ""}
      <form id="addShift"><div class="grid2">
        <div><label for="shName">Nama shift</label><input id="shName" required placeholder="contoh: Siang"></div>
        <div><label for="shGrace">Toleransi (menit)</label><input id="shGrace" type="number" min="0" max="240" value="10"></div>
        <div><label for="shStart">Mulai</label><input id="shStart" type="time" required value="08:00"></div>
        <div><label for="shEnd">Selesai</label><input id="shEnd" type="time" required value="17:00"></div>
      </div><button class="primary block">Tambah shift</button></form>
    </div>`;
  $("#useHere").onclick = () => navigator.geolocation.getCurrentPosition(
    (p) => { $("#bLat").value = p.coords.latitude.toFixed(6); $("#bLng").value = p.coords.longitude.toFixed(6); toast(`Akurasi ±${Math.round(p.coords.accuracy)} m`); },
    () => toast("Lokasi tidak bisa dibaca. Izinkan lokasi di browser."), { enableHighAccuracy: true, timeout: 20000 });
  const write = async (q) => { const { error } = await q; if (error) throw error; tabPlaces(el); };
  $("#addBranch").onsubmit = (ev) => { ev.preventDefault();
    write(sb.from("branches").insert({ company_id: state.ws.id, name: $("#bName").value.trim(), radius_m: +$("#bRad").value,
      lat: +$("#bLat").value, lng: +$("#bLng").value })).catch((e) => toast(errText(e), 4500)); };
  $("#addShift").onsubmit = (ev) => { ev.preventDefault();
    write(sb.from("shifts").insert({ company_id: state.ws.id, name: $("#shName").value.trim(), start_time: $("#shStart").value,
      end_time: $("#shEnd").value, grace_min: +$("#shGrace").value || 0 })).catch((e) => toast(errText(e), 4500)); };
  $$("[data-del-branch]", el).forEach((b) => (b.onclick = () => confirm("Hapus lokasi ini?") &&
    write(sb.from("branches").delete().eq("id", b.dataset.delBranch)).catch((e) => toast(errText(e)))));
  $$("[data-del-shift]", el).forEach((b) => (b.onclick = () => confirm("Hapus shift ini?") &&
    write(sb.from("shifts").delete().eq("id", b.dataset.delShift)).catch((e) => toast(errText(e)))));
}

// ---------- tab: report ----------
async function tabReport(el, month) {
  month = month || todayISO(state.company.timezone).slice(0, 7);
  const rows = await rpc("monthly_report", { p_company: state.ws.id, p_month: month + "-01" });
  const h = (m) => `${Math.floor(m / 60)}j ${m % 60}m`;
  el.innerHTML = `
    <div class="row"><input type="month" id="mon" value="${month}" style="width:auto"><button id="csv">Unduh Excel (CSV)</button></div>
    <div class="card tablewrap"><table>
      <tr><th>Staf</th><th>Hadir</th><th>Telat</th><th>Total telat</th><th class="hide-sm">Di luar lokasi</th><th class="hide-sm">Lupa pulang</th><th class="hide-sm">Jam kerja</th></tr>
      ${rows.map((r) => `<tr><td>${esc(r.full_name)}</td><td>${r.days_present} hari</td><td>${r.late_days}x</td><td>${r.late_minutes} mnt</td>
        <td class="hide-sm">${r.outside_count}</td><td class="hide-sm">${r.missing_out}</td><td class="hide-sm">${h(r.work_minutes)}</td></tr>`).join("")}
    </table></div>`;
  $("#mon").onchange = () => tabReport(el, $("#mon").value);
  $("#csv").onclick = async () => {
    try {
      const data = await rpc("attendance_export", { p_company: state.ws.id, p_month: month + "-01" });
      const cell = (v) => `"${String(v ?? "").replace(/"/g, '""')}"`;
      const lines = [["Nama", "HP", "Waktu", "Jenis", "Telat (menit)", "Di luar lokasi", "Jarak (m)", "Offline", "Lokasi"].map(cell).join(";"),
        ...data.map((r) => [r.full_name, r.phone, String(r.local_time).replace("T", " ").slice(0, 16), r.kind === "in" ? "Masuk" : "Pulang",
          r.late_min, r.outside ? "Ya" : "", r.distance_m, r.offline ? "Ya" : "", r.branch].map(cell).join(";")),
        "", ["Rekap"].map(cell).join(";"),
        ["Nama", "Hadir (hari)", "Telat (kali)", "Total telat (menit)", "Di luar lokasi", "Lupa pulang", "Jam kerja (menit)"].map(cell).join(";"),
        ...rows.map((r) => [r.full_name, r.days_present, r.late_days, r.late_minutes, r.outside_count, r.missing_out, r.work_minutes].map(cell).join(";"))];
      const blob = new Blob(["\ufeff" + lines.join("\r\n")], { type: "text/csv;charset=utf-8" });
      const a = document.createElement("a"); a.href = URL.createObjectURL(blob);
      a.download = `absensi-${state.company.code}-${month}.csv`; a.click();
    } catch (e) { toast(errText(e), 4500); }
  };
}

// ---------- tab: billing ----------
async function tabBilling(el) {
  const b = await rpc("billing_summary", { p_company: state.ws.id });
  const [{ data: ledger }, { data: reqs }, { data: months }] = await Promise.all([
    sb.from("wallet_ledger").select("*").eq("company_id", state.ws.id).order("id", { ascending: false }).limit(50),
    sb.from("topup_requests").select("*").eq("company_id", state.ws.id).order("created_at", { ascending: false }).limit(20),
    sb.from("billing_months").select("*").eq("company_id", state.ws.id).order("month", { ascending: false }).limit(12),
  ]);
  const t = b.this_month;
  el.innerHTML = `
    <div class="stats">
      <div class="stat"><span class="muted small">Saldo</span><b>${rp(b.balance)}</b></div>
      <div class="stat"><span class="muted small">Perkiraan tagihan ${fmtDate(b.next_bill_date)}</span><b>${rp(t.amount)}</b>
        <span class="small muted">${t.staff_count} staf absen${t.selfie_staff ? `, ${t.selfie_staff} dengan selfie` : ""}</span></div>
    </div>
    <p class="small muted">Harga: ${rp(b.prices.price_per_staff)} per staf yang absen per bulan, tambahan ${rp(b.prices.selfie_per_staff)} per staf dengan selfie, minimal ${rp(b.prices.monthly_min)}. Tagihan dipotong dari saldo setiap tanggal 1.${b.status === "trial" ? ` Bulan yang seluruhnya masih masa coba tidak ditagih.` : ""}</p>
    <form class="card" id="topup">
      <h2 style="margin-top:0">Isi saldo</h2>
      <p class="small muted">Untuk sekarang top-up lewat transfer bank. Setelah transfer, kirim permintaan di sini. Saldo bertambah setelah transfer kami cek.</p>
      <div class="grid2"><div><label for="amt">Jumlah</label>
        <select id="amt"><option value="100000">Rp100.000</option><option value="250000" selected>Rp250.000</option><option value="500000">Rp500.000</option><option value="1000000">Rp1.000.000</option></select></div>
        <div><label for="tnote">Catatan transfer (nama pengirim, bank)</label><input id="tnote" maxlength="200"></div></div>
      <button class="primary block">Kirim permintaan top-up</button>
    </form>
    ${reqs.length ? `<div class="card"><h2 style="margin-top:0">Permintaan top-up</h2><table>${reqs.map((r) => `<tr>
      <td>${fmtDate(r.created_at)}</td><td>${rp(r.amount)}</td>
      <td><span class="pill ${r.status === "confirmed" ? "ok" : r.status === "pending" ? "warn" : ""}">${{ pending: "menunggu", confirmed: "masuk", rejected: "ditolak", cancelled: "dibatalkan" }[r.status]}</span></td>
      <td>${r.status === "pending" ? `<button data-cancel="${r.id}">Batalkan</button>` : ""}</td></tr>`).join("")}</table></div>` : ""}
    <div class="card tablewrap"><h2 style="margin-top:0">Riwayat saldo</h2>
      ${ledger.length ? `<table><tr><th>Tanggal</th><th>Keterangan</th><th>Jumlah</th><th>Saldo</th></tr>${ledger.map((l) => `<tr>
        <td>${fmtDate(l.created_at)}</td><td>${esc(l.note || l.kind)}</td>
        <td style="color:${l.amount < 0 ? "var(--bad)" : "var(--ok)"}">${l.amount < 0 ? "−" : "+"}${rp(Math.abs(l.amount))}</td><td>${rp(l.balance_after)}</td></tr>`).join("")}</table>` : `<p class="muted">Belum ada transaksi.</p>`}
    </div>
    ${months.length ? `<div class="card tablewrap"><h2 style="margin-top:0">Tagihan bulanan</h2><table><tr><th>Bulan</th><th>Staf</th><th>Jumlah</th><th></th></tr>
      ${months.map((m) => `<tr><td>${m.month.slice(0, 7)}</td><td>${m.staff_count}</td><td>${rp(m.amount)}</td>
        <td class="small muted">${m.waived_reason === "trial" ? "gratis (masa coba)" : m.waived_reason === "no_clock_ins" ? "tidak ada absen" : ""}</td></tr>`).join("")}</table></div>` : ""}`;
  $("#topup").onsubmit = async (ev) => {
    ev.preventDefault();
    try { await rpc("request_topup", { p_company: state.ws.id, p_amount: +$("#amt").value, p_note: $("#tnote").value });
      toast("Permintaan top-up terkirim"); tabBilling(el); } catch (e) { toast(errText(e), 4500); }
  };
  $$("[data-cancel]", el).forEach((b) => (b.onclick = async () => {
    try { await rpc("cancel_topup", { p_request: +b.dataset.cancel }); tabBilling(el); } catch (e) { toast(errText(e)); }
  }));
}

// ---------- tab: settings ----------
async function tabSettings(el) {
  const c = state.company;
  el.innerHTML = `
    <form class="card" id="settings">
      <label for="stName">Nama usaha</label><input id="stName" value="${esc(c.name)}" maxlength="80">
      <label for="stTz">Zona waktu</label>
      <select id="stTz">${[["Asia/Jakarta", "WIB"], ["Asia/Makassar", "WITA"], ["Asia/Jayapura", "WIT"]].map(([v, l]) => `<option value="${v}" ${c.timezone === v ? "selected" : ""}>${l}</option>`).join("")}</select>
      <label><input type="checkbox" id="stSelfie" ${c.selfie_required ? "checked" : ""} style="width:auto"> Wajib selfie saat absen</label>
      <p class="small muted">Selfie disimpan 90 hari sebagai bukti, lalu dihapus. Selfie menambah ${rp(1500)} per staf per bulan.</p>
      <button class="primary block">Simpan</button>
    </form>
    <div class="card"><p class="small muted">Kode workspace <code class="code">${esc(c.code)}</code>. Staf memakai kode ini saat masuk ulang di HP baru.</p>
      <a class="btn" href="#/owner/setup">Buat workspace lain</a></div>`;
  $("#settings").onsubmit = async (ev) => {
    ev.preventDefault();
    const { error } = await sb.from("companies").update({ name: $("#stName").value.trim(), timezone: $("#stTz").value,
      selfie_required: $("#stSelfie").checked }).eq("id", c.id);
    toast(error ? errText(error) : "Tersimpan");
    if (!error) location.reload();
  };
}
