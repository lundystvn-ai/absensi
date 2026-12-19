import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.4";
import { SUPABASE_URL, SUPABASE_KEY } from "./config.js";

export const sb = createClient(SUPABASE_URL, SUPABASE_KEY, {
  auth: { persistSession: true, autoRefreshToken: true, storageKey: "absensi-auth" },
});
export const FN_URL = `${SUPABASE_URL}/functions/v1`;

export const $ = (s, el = document) => el.querySelector(s);
export const $$ = (s, el = document) => [...el.querySelectorAll(s)];
export const app = () => document.getElementById("app");

export function esc(v) {
  return String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}
export function toast(msg, ms = 2600) {
  const t = document.getElementById("toast");
  t.textContent = msg; t.classList.add("show");
  clearTimeout(t._h); t._h = setTimeout(() => t.classList.remove("show"), ms);
}
export const rp = (n) => "Rp" + Number(n || 0).toLocaleString("id-ID");
export function fmtTime(iso, tz = "Asia/Jakarta") {
  if (!iso) return "–";
  return new Date(iso).toLocaleTimeString("id-ID", { hour: "2-digit", minute: "2-digit", timeZone: tz });
}
export function fmtDate(iso, tz = "Asia/Jakarta") {
  if (!iso) return "–";
  return new Date(iso).toLocaleDateString("id-ID", { day: "numeric", month: "short", year: "numeric", timeZone: tz });
}
export function todayISO(tz = "Asia/Jakarta") {
  return new Intl.DateTimeFormat("en-CA", { timeZone: tz }).format(new Date());
}

// One id per phone/browser. The server binds each staff account to it.
export function deviceId() {
  let d = localStorage.getItem("absensi_device");
  if (!d) { d = crypto.randomUUID(); localStorage.setItem("absensi_device", d); }
  return d;
}

const ERR = {
  not_allowed: "Kamu tidak punya akses untuk ini.",
  workspace_locked: "Workspace dikunci karena saldo habis. Isi saldo dulu.",
  bad_phone: "Nomor HP tidak valid.", bad_name: "Nama wajib diisi.", phone_exists: "Nomor HP ini sudah terdaftar di workspace.",
  selfie_required: "Selfie wajib untuk absen.", device_not_bound: "HP ini belum disetujui untuk akun kamu.",
  already_clocked_in: "Kamu sudah absen masuk.", already_clocked_out: "Kamu sudah absen pulang.",
  not_clocked_in: "Absen masuk dulu sebelum pulang.", inactive: "Akun kamu dinonaktifkan oleh owner.",
  login_failed: "Kode workspace, nomor HP atau PIN salah.", locked: "Terlalu banyak salah PIN. Coba lagi 15 menit lagi.",
  device_pending: "Ini HP baru. Minta owner menyetujui HP ini, lalu masuk lagi.",
  invite_invalid: "Link undangan tidak berlaku. Minta link baru ke owner.", invite_expired: "Link undangan sudah kedaluwarsa. Minta link baru ke owner.",
  bad_pin_format: "PIN harus 6 angka.", pin_too_easy: "PIN terlalu mudah ditebak. Pilih PIN lain.",
  too_many_pending: "Masih ada 3 permintaan top-up yang menunggu.", not_staff: "Akun ini bukan akun staf.",
  staff_account: "Akun staf tidak bisa membuat workspace.", not_pending: "Permintaan ini sudah diproses.",
};
export function errText(e) {
  const m = (e && (e.message || e.error || e)) + "";
  for (const k of Object.keys(ERR)) if (m.includes(k)) return ERR[k];
  if (/Invalid login credentials/i.test(m)) return "Email atau password salah.";
  if (/Email not confirmed/i.test(m)) return "Email belum dikonfirmasi. Cek kotak masuk email kamu.";
  if (/Failed to fetch|NetworkError/i.test(m)) return "Tidak ada koneksi internet.";
  return "Terjadi kesalahan: " + m;
}
export async function rpc(name, args) {
  const { data, error } = await sb.rpc(name, args);
  if (error) throw error;
  return data;
}
