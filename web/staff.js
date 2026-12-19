import { sb, FN_URL, $, app, esc, toast, errText, rpc, fmtTime, fmtDate, deviceId } from "./lib.js";
import { SUPABASE_KEY } from "./config.js";

const QKEY = "absensi_queue";
const HKEY = "absensi_home_cache";

async function callStaffAuth(body) {
  const res = await fetch(`${FN_URL}/staff-auth`, {
    method: "POST",
    headers: { "Content-Type": "application/json", apikey: SUPABASE_KEY },
    body: JSON.stringify({ ...body, device: deviceId() }),
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok || data.error) throw new Error(data.error || `http_${res.status}`);
  if (data.token_hash) {
    const { error } = await sb.auth.verifyOtp({ token_hash: data.token_hash, type: "magiclink" });
    if (error) throw error;
  } else if (data.email && data.password) {
    const { error } = await sb.auth.signInWithPassword({ email: data.email, password: data.password });
    if (error) throw error;
  } else throw new Error("server");
}

const pinInput = (id, label) => `
  <label for="${id}">${label}</label>
  <input id="${id}" inputmode="numeric" pattern="\\d{6}" maxlength="6" autocomplete="off" type="password" required>`;

export async function renderJoin(token) {
  app().innerHTML = `<p class="muted center">Memeriksa undangan…</p>`;
  let info = null;
  try { info = await rpc("invite_info", { p_token: token }); } catch { /* shown below */ }
  if (!info) {
    app().innerHTML = `<div class="card narrow"><h1>Undangan tidak berlaku</h1>
      <p class="muted">Link ini sudah dipakai atau salah. Minta link baru ke owner, atau masuk dengan kode workspace.</p>
      <a class="btn primary" href="#/staff/login">Masuk sebagai staf</a></div>`;
    return;
  }
  app().innerHTML = `
    <form class="card narrow" id="joinForm">
      <h1>Halo, ${esc(info.name)}</h1>
      <p class="muted">Kamu diundang absen di <b>${esc(info.company)}</b>. Kode workspace: <code class="code">${esc(info.code)}</code></p>
      ${info.expired ? `<div class="banner bad">Link ini sudah kedaluwarsa. Minta link baru ke owner.</div>` : ""}
      <p class="small muted">Buat PIN 6 angka. PIN ini untuk masuk lagi kalau kamu keluar. Akun kamu akan terhubung ke HP ini.</p>
      ${pinInput("pin1", "PIN baru")}
      ${pinInput("pin2", "Ulangi PIN")}
      <button class="primary block" ${info.expired ? "disabled" : ""}>Simpan PIN dan mulai</button>
    </form>`;
  $("#joinForm").onsubmit = async (ev) => {
    ev.preventDefault();
    const p1 = $("#pin1").value, p2 = $("#pin2").value;
    if (!/^\d{6}$/.test(p1)) return toast("PIN harus 6 angka.");
    if (p1 !== p2) return toast("PIN tidak sama.");
    const btn = ev.submitter; btn.disabled = true;
    try {
      await callStaffAuth({ action: "join", token, pin: p1 });
      localStorage.setItem("absensi_last_code", info.code);
      toast("PIN tersimpan. Tambahkan aplikasi ini ke layar utama HP.");
      location.hash = "#/staff";
    } catch (e) { toast(errText(e), 4000); btn.disabled = false; }
  };
}

export function renderStaffLogin() {
  app().innerHTML = `
    <form class="card narrow" id="staffLogin">
      <h1>Masuk sebagai staf</h1>
      <label for="code">Kode workspace</label>
      <input id="code" placeholder="contoh: KOPI-482" autocapitalize="characters" required value="${esc(localStorage.getItem("absensi_last_code") || "")}">
      <label for="phone">Nomor HP</label>
      <input id="phone" inputmode="tel" placeholder="08…" required>
      ${pinInput("pin", "PIN")}
      <button class="primary block">Masuk</button>
      <p class="small muted">Lupa PIN? Minta owner mereset PIN kamu, lalu buka link baru darinya.</p>
    </form>`;
  $("#staffLogin").onsubmit = async (ev) => {
    ev.preventDefault();
    const btn = ev.submitter; btn.disabled = true;
    const code = $("#code").value.trim().toUpperCase();
    try {
      await callStaffAuth({ action: "login", code, phone: $("#phone").value, pin: $("#pin").value });
      localStorage.setItem("absensi_last_code", code);
      location.hash = "#/staff";
    } catch (e) { toast(errText(e), 5000); btn.disabled = false; }
  };
}

// ---------- offline queue ----------
const getQ = () => JSON.parse(localStorage.getItem(QKEY) || "[]");
const setQ = (q) => localStorage.setItem(QKEY, JSON.stringify(q));
const isNetErr = (e) => /Failed to fetch|NetworkError|Load failed|fetch/i.test(String(e?.message || e));

async function uploadSelfie(blob, home) {
  const path = `${home.company.id}/${home.member.id}/${Date.now()}-${Math.random().toString(36).slice(2, 8)}.jpg`;
  const { error } = await sb.storage.from("selfies").upload(path, blob, { contentType: "image/jpeg", upsert: false });
  if (error) throw error;
  return path;
}

async function sendEvent(ev, home, offline) {
  let path = null;
  if (ev.selfie) path = await uploadSelfie(await (await fetch(ev.selfie)).blob(), home);
  return rpc("clock_event", {
    p_kind: ev.kind, p_lat: ev.lat, p_lng: ev.lng, p_accuracy: ev.acc, p_device: deviceId(),
    p_selfie_path: path, p_offline: offline, p_phone_time: ev.phone_time, p_client_ref: ev.ref,
  });
}

export async function syncQueue() {
  const q = getQ();
  if (!q.length || !navigator.onLine) return 0;
  const home = JSON.parse(localStorage.getItem(HKEY) || "null");
  if (!home) return 0;
  let sent = 0; const left = [];
  for (const ev of q) {
    try { await sendEvent(ev, home, true); sent++; }
    catch (e) {
      if (isNetErr(e)) left.push(ev);
      else toast(`Absen offline ${fmtTime(ev.phone_time)} ditolak: ${errText(e)}`, 5000);
    }
  }
  setQ(left);
  return sent;
}

// ---------- GPS and camera ----------
function getPosition() {
  return new Promise((resolve) => {
    if (!navigator.geolocation) return resolve({ error: "Browser ini tidak mendukung GPS." });
    navigator.geolocation.getCurrentPosition(
      (p) => resolve({ lat: p.coords.latitude, lng: p.coords.longitude, acc: Math.round(p.coords.accuracy) }),
      (e) => resolve({ error: e.code === 1 ? "Izin lokasi ditolak. Izinkan lokasi di pengaturan browser." : "Lokasi belum didapat. Coba di tempat terbuka." }),
      { enableHighAccuracy: true, timeout: 20000, maximumAge: 0 });
  });
}

async function takeSelfie() {
  const dlg = document.createElement("dialog");
  dlg.innerHTML = `<h2>Selfie</h2><video autoplay playsinline muted></video>
    <div class="row"><button class="primary" id="snap">Ambil foto</button><button id="cancelSnap">Batal</button></div>`;
  document.body.appendChild(dlg); dlg.showModal();
  const video = dlg.querySelector("video");
  let stream;
  try {
    stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: "user", width: { ideal: 640 } }, audio: false });
    video.srcObject = stream;
  } catch {
    dlg.remove(); throw new Error("Kamera tidak bisa dibuka. Izinkan kamera di pengaturan browser.");
  }
  return new Promise((resolve, reject) => {
    const done = (v, err) => { stream.getTracks().forEach((t) => t.stop()); dlg.close(); dlg.remove(); err ? reject(err) : resolve(v); };
    dlg.querySelector("#cancelSnap").onclick = () => done(null, new Error("cancel"));
    dlg.querySelector("#snap").onclick = () => {
      const w = 480, h = Math.round((video.videoHeight / video.videoWidth) * w) || 640;
      const c = document.createElement("canvas"); c.width = w; c.height = h;
      const g = c.getContext("2d"); g.translate(w, 0); g.scale(-1, 1); g.drawImage(video, 0, 0, w, h);
      done(c.toDataURL("image/jpeg", 0.7));
    };
  });
}

// ---------- staff home ----------
export async function renderStaff() {
  let home;
  try {
    home = await rpc("staff_home");
    if (!home) throw new Error("not_staff");
    localStorage.setItem(HKEY, JSON.stringify(home));
    const n = await syncQueue();
    if (n) { toast(`${n} absen offline terkirim`); home = await rpc("staff_home"); }
  } catch (e) {
    home = JSON.parse(localStorage.getItem(HKEY) || "null");
    if (!home || !isNetErr(e)) {
      app().innerHTML = `<div class="card narrow"><p>${esc(errText(e))}</p></div>`;
      return;
    }
  }
  const tz = home.company.timezone;
  const queued = getQ();
  const events = [...home.today, ...queued.map((q) => ({ kind: q.kind, time: q.phone_time, queued: true }))];
  const last = events[events.length - 1];
  const nextKind = last && last.kind === "in" ? "out" : "in";
  const s = home.shift;

  app().innerHTML = `
    <div class="narrow">
      <p class="muted center">${esc(home.company.name)} · ${esc(home.member.name)}</p>
      <div class="bigclock" id="clock">--:--</div>
      <p class="muted center small">${fmtDate(new Date().toISOString(), tz)}${s ? ` · Shift ${esc(s.name)} ${String(s.start).slice(0, 5)}–${String(s.end).slice(0, 5)}` : ""}</p>
      ${queued.length ? `<div class="banner warn">${queued.length} absen tersimpan di HP dan akan terkirim saat ada internet.</div>` : ""}
      ${!navigator.onLine ? `<div class="banner warn">Kamu sedang offline. Absen tetap tersimpan di HP.</div>` : ""}
      <button class="clockbtn ${nextKind}" id="clockBtn">${nextKind === "in" ? "Absen masuk" : "Absen pulang"}</button>
      <p class="small muted center" id="gpsInfo">${home.company.selfie_required ? "Perlu lokasi dan selfie." : "Perlu lokasi."}</p>
      <div class="card">
        <h2>Hari ini</h2>
        ${events.length ? `<table>${events.map((e) => `<tr><td>${e.kind === "in" ? "Masuk" : "Pulang"}</td>
          <td>${fmtTime(e.time, tz)}</td>
          <td>${e.queued ? `<span class="pill warn">menunggu internet</span>` : ""}
              ${e.late_min > 0 ? `<span class="pill bad">telat ${e.late_min} mnt</span>` : ""}
              ${e.outside ? `<span class="pill warn">di luar lokasi</span>` : ""}</td></tr>`).join("")}</table>`
          : `<p class="muted">Belum ada absen hari ini.</p>`}
      </div>
      <details class="card"><summary>Riwayat terakhir</summary>
        <table>${(home.recent || []).map((e) => `<tr><td>${fmtDate(e.time, tz)}</td><td>${e.kind === "in" ? "Masuk" : "Pulang"}</td><td>${fmtTime(e.time, tz)}</td>
          <td>${e.late_min > 0 ? `<span class="pill bad">telat ${e.late_min}</span>` : ""}</td></tr>`).join("")}</table>
      </details>
      <p class="small muted center">Tip: buka menu browser, pilih "Tambahkan ke layar utama".</p>
    </div>`;

  const tick = () => { const el = $("#clock"); if (el) el.textContent = new Date().toLocaleTimeString("id-ID", { hour: "2-digit", minute: "2-digit", second: "2-digit", timeZone: tz }); };
  tick(); const h = setInterval(() => { if (!$("#clock")) clearInterval(h); else tick(); }, 1000);

  $("#clockBtn").onclick = async (ev) => {
    const btn = ev.currentTarget; btn.disabled = true;
    try {
      $("#gpsInfo").textContent = "Mencari lokasi…";
      const pos = await getPosition();
      if (pos.error) { toast(pos.error, 5000); $("#gpsInfo").textContent = pos.error; btn.disabled = false; return; }
      $("#gpsInfo").textContent = `Lokasi didapat (akurasi ±${pos.acc} m)`;
      let selfie = null;
      if (home.company.selfie_required) {
        try { selfie = await takeSelfie(); } catch (e) {
          if (e.message !== "cancel") toast(e.message, 5000);
          btn.disabled = false; return;
        }
      }
      const item = { ref: crypto.randomUUID(), kind: nextKind, lat: pos.lat, lng: pos.lng, acc: pos.acc,
                     phone_time: new Date().toISOString(), selfie };
      try {
        const r = await sendEvent(item, home, false);
        toast(`${nextKind === "in" ? "Absen masuk" : "Absen pulang"} tercatat ${fmtTime(r.event_time, tz)}` +
              (r.is_late ? ` · telat ${r.late_min} menit` : "") + (r.outside ? " · di luar lokasi" : ""), 4500);
      } catch (e) {
        if (!isNetErr(e)) throw e;
        setQ([...getQ(), item]);
        toast("Tidak ada internet. Absen disimpan di HP dan dikirim nanti.", 5000);
      }
      renderStaff();
    } catch (e) { toast(errText(e), 5000); btn.disabled = false; }
  };
}
