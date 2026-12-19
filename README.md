# Absensi web app, Phase 1 (attendance + deposit billing)

Handoff for whoever sets this up on the Supabase project "absensi"
(ref auuhcguhkgczgcdoghjq, lundystvn-ai's Org, Singapore, Free plan).
Written 19 Dec 2026.

## Status (19 Dec 2026)
Live at https://lundystvn-ai.github.io/absensi/ (repo lundystvn-ai/absensi, GitHub Pages via Actions).
Done on project "absensi": migrations 0001-0008 applied, test passed (ALL_TESTS_PASSED),
platform admin = lundystvn@gmail.com, pg_cron + pg_net on, both Edge Functions deployed with
verify_jwt off, selfie cleanup scheduled and tested (right secret 200, wrong secret 403),
web/config.js filled in, Auth Site URL + redirect set to the Pages address, Security Advisor:
0 errors, 28 warnings all intentional (SECURITY DEFINER RPCs that check the caller themselves).
Still to do: own domain (then update Site URL + redirect URLs), custom SMTP before real customers.
Fixes made after review: anon could run every public function (0005 now revokes from PUBLIC),
offline entries with a phone time >30 min off are flagged "cek jam" on the owner board (0003),
time zone limited to WIB/WITA/WIT (0001), cron secret made and kept in Vault (0007).

## What's in the folder
- supabase/migrations/0001..0008: apply in this order (all-migrations.sql = the same eight files joined)
  - 0001 tables (companies = workspaces, members, branches, shifts, attendance) + Row Level Security
  - 0002 workspace + staff RPCs: create_workspace, add_staff, update_staff, reset_staff_pin, approve_device,
    set_member_active, staff_join / staff_login_check (service role only), invite_info (public)
  - 0003 clock_event (server time, GPS distance, late check, offline sync), staff_home, today_board,
    monthly_report, attendance_export, private "selfies" storage bucket + policies
  - 0004 price_settings, wallet_ledger, topup_requests, billing_months, monthly billing on the 1st (pg_cron),
    grace -> locked, owner billing_summary / request_topup, platform-admin RPCs
  - 0005 anon may only call invite_info
  - 0006 helper functions for deleting selfies after 90 days
  - 0007 cron secret in Vault + daily selfie-cleanup schedule (needs the project URL)
  - 0008 Security Advisor fixes (search_path on helpers, pg_net in schema extensions)
- supabase/functions/staff-auth: staff join + sign-in with workspace code, phone, 6-digit PIN (no SMS, no email)
- supabase/functions/cleanup-selfies: deletes selfie files older than 90 days
- web/: the installable web app (PWA), plain HTML/JS, no build step
- tests/rls_and_flow_test.sql: one test block; it rolls everything back

## Setup steps
1. Apply the migrations 0001 to 0006 in order (or all-migrations.sql in the SQL Editor).
   Needs extensions pgcrypto and pg_cron (Database > Extensions if the SQL can't enable them).
2. Run tests/rls_and_flow_test.sql. Success is an error that says ALL_TESTS_PASSED
   (the raise is on purpose, it undoes the test data). Any other error = a bug to fix first.
3. Make yourself platform admin (confirms bank-transfer top-ups, sees all workspaces):
     insert into public.platform_admins (email) values ('<the email you sign in with>');
4. Deploy Edge Functions:
   - staff-auth with verify_jwt = false (it checks the PIN itself; staff have no JWT yet)
   - cleanup-selfies with verify_jwt = false (it checks the Vault secret through cron_secret_ok)
5. Apply 0007_cron_secret.sql (pg_net must be enabled): it makes the secret inside Vault and
   schedules the daily selfie cleanup. No secret is typed or copied anywhere.
6. Put the project URL and the publishable key in web/config.js.
7. Auth settings (Authentication > URL Configuration): set Site URL and redirect URLs to the address
   where web/ is hosted, so owner sign-up confirmation and password reset links come back to the app.
   Supabase's built-in email only sends a few emails an hour; add custom SMTP before real customers.
8. Host web/ on any static host with https (GPS, camera and "Add to Home Screen" need https).
9. Run the security advisor (Advisors > Security) and fix any warnings.

## How it works
- Owner: email + password sign-up -> creates a workspace -> gets a code like KOPI-482, 14-day trial.
- Owner adds staff (name, phone) -> invite link + QR + WhatsApp share button. Link works once, 7 days.
- Staff opens link on their own phone -> sets a 6-digit PIN -> phone is bound to the account.
  Fresh sign-in: workspace code + phone + PIN. New phone -> owner approves in the Staf tab.
  5 wrong PINs -> locked 15 minutes. Owner can reset the PIN (makes a new invite link).
- Clock-in/out: GPS + selfie (owner can turn selfie off), server time recorded, distance to the nearest
  branch, "outside" flagged not blocked, late = minutes after shift start when past the grace minutes.
  No signal -> saved on the phone and sent later with the phone's time, marked offline.
- Owner dashboard: today's board (in, out, absent, late, outside, selfies), staff, places and shifts,
  monthly report + CSV export for Excel, balance, settings.
- Billing: Rp8,000 per staff who clocked in that month, + selfie add-on per staff (Rp1,500, price still
  open), minimum Rp49,000. Charged from the deposit on the 1st (00:05 WIB). Months fully inside the
  trial and months with no clock-ins are free. Negative balance -> 7 days grace -> locked (dashboard
  read-only, staff can still clock in). Topping up unlocks.
- Top-up for now: owner transfers by bank and sends a request in the Saldo tab; the platform admin
  confirms it in the Admin tab. Xendit/QRIS automatic payment is NOT wired yet (needs a merchant
  account); the ledger is ready for a webhook to call the same ledger_add function later.
- Prices live in public.price_settings (new row with a later valid_from to change them).

## Not in this build
Leave and overtime requests, payslips, BPJS, PPh 21, Google sign-in, WhatsApp automatic messages,
fake-GPS detection, Android app wrapper, app name and domain.
