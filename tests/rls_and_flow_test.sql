-- End-to-end database test. Runs as one block and rolls everything back at the end
-- (the final RAISE), so it leaves no test data behind. Success = error text 'ALL_TESTS_PASSED'.
do $$
declare
  ua uuid := gen_random_uuid(); ub uuid := gen_random_uuid(); us uuid := gen_random_uuid(); uadm uuid := gen_random_uuid();
  ca public.companies; cb public.companies; m public.members; r jsonb; n int; t text; bal bigint;
  v_branch uuid; tr public.topup_requests; last_month date := date_trunc('month', now() - interval '1 month')::date;
  ok boolean;
begin
  -- fake auth users (rolled back)
  insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
                          raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  values (ua, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'owner-a@test.invalid', '', now(), '{}', '{}', now(), now()),
         (ub, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'owner-b@test.invalid', '', now(), '{}', '{}', now(), now()),
         (us, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 's-x@staff.absensi.invalid', '', now(), '{"kind":"staff"}', '{}', now(), now()),
         (uadm, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'platform-admin@test.invalid', '', now(), '{}', '{}', now(), now());
  insert into public.platform_admins values ('platform-admin@test.invalid');

  -- ===== owner A creates a workspace, a branch and a staff member =====
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'email', 'owner-a@test.invalid', 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  ca := public.create_workspace('Kopi Test', 'Owner A');
  assert ca.code ~ '^KOPI-\d{3}$', 'workspace code format: ' || ca.code;
  assert ca.status = 'trial' and ca.trial_ends_at > now() + interval '13 days', 'trial set';
  insert into public.branches (company_id, name, lat, lng, radius_m) values (ca.id, 'Toko', -7.257500, 112.752100, 100)
    returning id into v_branch;
  m := public.add_staff(ca.id, 'Budi', '0812-3456-7890', null, v_branch);
  assert m.phone = '6281234567890', 'phone normalised: ' || m.phone;
  assert m.invite_token is not null and m.pin_hash is null, 'invite token made';
  perform set_config('role', 'postgres', true);

  -- direct writes to members by owners are blocked (RPC only)
  begin
    perform set_config('role', 'authenticated', true);
    update public.members set full_name = 'hack' where id = m.id;
    raise exception 'members direct update should fail';
  exception when insufficient_privilege then null; end;
  perform set_config('role', 'postgres', true);
  raise notice 'ok: owner flow';

  -- ===== owner B: separate workspace, cannot see A =====
  perform set_config('request.jwt.claims', json_build_object('sub', ub, 'email', 'owner-b@test.invalid', 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  cb := public.create_workspace('Bengkel Test', 'Owner B');
  select count(*) into n from public.companies; assert n = 1, 'B sees only own company, saw ' || n;
  select count(*) into n from public.members where company_id = ca.id; assert n = 0, 'B sees no A members';
  select count(*) into n from public.branches where company_id = ca.id; assert n = 0, 'B sees no A branches';
  update public.companies set name = 'hacked' where id = ca.id; get diagnostics n = row_count; assert n = 0, 'B cannot rename A';
  begin insert into public.branches (company_id, name, lat, lng) values (ca.id, 'x', 0, 0);
        raise exception 'B insert into A branch should fail';
  exception when insufficient_privilege then null; end;
  begin perform public.add_staff(ca.id, 'X', '081111111111'); raise exception 'B add_staff into A should fail';
  exception when raise_exception then if sqlerrm not like 'not_allowed%' then raise; end if; end;
  begin perform * from public.today_board(ca.id); raise exception 'B board of A should fail';
  exception when raise_exception then if sqlerrm not like 'not_allowed%' then raise; end if; end;
  perform set_config('role', 'postgres', true);
  raise notice 'ok: workspace isolation';

  -- ===== staff joins with invite (service role path) =====
  r := public.staff_join(m.invite_token, '111111', 'device-aaaa1111'); assert r->>'error' = 'pin_too_easy', 'easy pin rejected';
  r := public.staff_join(m.invite_token, '482913', 'device-aaaa1111'); assert r->>'error' is null, 'join ok: ' || r::text;
  perform public.link_member_user(m.id, us);
  r := public.staff_join(m.invite_token, '482913', 'device-aaaa1111'); assert r->>'error' = 'invite_invalid', 'token single use';
  -- sign-in checks
  r := public.staff_login_check(ca.code, '081234567890', '482913', 'device-aaaa1111'); assert r->>'error' is null, 'login ok: ' || r::text;
  r := public.staff_login_check(lower(ca.code), '+62 812 3456 7890', '482913', 'device-aaaa1111'); assert r->>'error' is null, 'login ok with other formats';
  r := public.staff_login_check(cb.code, '081234567890', '482913', 'device-aaaa1111'); assert r->>'error' = 'login_failed', 'wrong workspace';
  for i in 1..5 loop r := public.staff_login_check(ca.code, '081234567890', '000001', 'device-aaaa1111'); end loop;
  r := public.staff_login_check(ca.code, '081234567890', '482913', 'device-aaaa1111'); assert r->>'error' = 'locked', 'lockout after 5: ' || r::text;
  update public.members set locked_until = null, failed_pin = 0 where id = m.id;
  r := public.staff_login_check(ca.code, '081234567890', '482913', 'device-bbbb2222'); assert r->>'error' = 'device_pending', 'new phone needs approval';
  raise notice 'ok: staff join and sign-in';

  -- owner A approves the new phone
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'email', 'owner-a@test.invalid', 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  perform public.approve_device(m.id, true);
  perform set_config('role', 'postgres', true);
  r := public.staff_login_check(ca.code, '081234567890', '482913', 'device-bbbb2222'); assert r->>'error' is null, 'approved phone logs in';
  r := public.staff_login_check(ca.code, '081234567890', '482913', 'device-aaaa1111'); assert r->>'error' = 'device_pending', 'old phone now unbound';
  update public.members set pending_device_id = null where id = m.id;

  -- ===== staff clocks in =====
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  begin perform public.clock_event('in', -7.2575, 112.7521, 10, 'device-bbbb2222'); raise exception 'selfie should be required';
  exception when raise_exception then if sqlerrm not like 'selfie_required%' then raise; end if; end;
  begin perform public.clock_event('in', -7.2575, 112.7521, 10, 'device-aaaa1111', ca.id || '/' || m.id || '/a.jpg'); raise exception 'unbound device should fail';
  exception when raise_exception then if sqlerrm not like 'device_not_bound%' then raise; end if; end;
  begin perform public.clock_event('in', -7.2575, 112.7521, 10, 'device-bbbb2222', cb.id || '/x/a.jpg'); raise exception 'foreign selfie path should fail';
  exception when raise_exception then if sqlerrm not like 'bad_selfie_path%' then raise; end if; end;
  -- about 55 m from the branch: inside the 100 m radius
  r := public.clock_event('in', -7.2580, 112.7521, 12, 'device-bbbb2222', ca.id || '/' || m.id || '/1.jpg');
  assert (r->>'outside')::boolean = false and (r->>'distance_m')::int between 45 and 65, 'inside radius: ' || r::text;
  assert (r->>'branch_id')::uuid = v_branch, 'branch matched';
  begin perform public.clock_event('in', -7.2580, 112.7521, 12, 'device-bbbb2222', ca.id || '/' || m.id || '/2.jpg'); raise exception 'double clock-in should fail';
  exception when raise_exception then if sqlerrm not like 'already_clocked_in%' then raise; end if; end;
  -- about 1.1 km away: flagged, not blocked
  r := public.clock_event('out', -7.2675, 112.7521, 15, 'device-bbbb2222', ca.id || '/' || m.id || '/3.jpg');
  assert (r->>'outside')::boolean = true, 'outside flagged: ' || r::text;
  -- offline entry synced twice is stored once
  r := public.clock_event('in', -7.2575, 112.7521, 10, 'device-bbbb2222', ca.id || '/' || m.id || '/4.jpg', true, now() - interval '5 minutes', 'ref-1');
  assert (r->>'offline')::boolean and (r->>'event_time')::timestamptz < now() - interval '4 minutes', 'offline uses phone time';
  r := public.clock_event('in', -7.2575, 112.7521, 10, 'device-bbbb2222', ca.id || '/' || m.id || '/4.jpg', true, now() - interval '5 minutes', 'ref-1');
  assert (r->>'duplicate')::boolean, 'offline duplicate detected';
  -- staff sees only themselves, never PIN hashes, cannot use owner RPCs
  select count(*) into n from public.members; assert n = 1, 'staff sees only own member row, saw ' || n;
  begin perform pin_hash from public.members; raise exception 'pin_hash must not be readable';
  exception when insufficient_privilege then null; end;
  select count(*) into n from public.attendance; assert n = 3, 'staff sees own 3 events, saw ' || n;
  begin perform * from public.today_board(ca.id); raise exception 'staff board should fail';
  exception when raise_exception then if sqlerrm not like 'not_allowed%' then raise; end if; end;
  r := public.staff_home(); assert jsonb_array_length(r->'today') = 3, 'staff_home today: ' || r::text;
  perform set_config('role', 'postgres', true);
  raise notice 'ok: clock-in rules';

  -- late check: shift 08:00 + 10 min grace, clock-in at 08:25 WIB = 25 min late
  update public.shifts set start_time = '08:00', grace_min = 10 where company_id = ca.id;
  update public.members set shift_id = (select id from public.shifts where company_id = ca.id limit 1) where id = m.id;
  delete from public.attendance where member_id = m.id;
  perform set_config('role', 'authenticated', true);
  -- simulate with an offline entry dated today 08:25 WIB
  r := public.clock_event('in', -7.2575, 112.7521, 10, 'device-bbbb2222', ca.id || '/' || m.id || '/5.jpg', true,
        ((now() at time zone 'Asia/Jakarta')::date + time '08:25') at time zone 'Asia/Jakarta', 'ref-late');
  if (now() at time zone 'Asia/Jakarta')::time > time '08:25' then
    assert (r->>'late_min')::int = 25 and (r->>'is_late')::boolean, 'late 25 min: ' || r::text;
  end if;
  perform set_config('role', 'postgres', true);

  -- owner A board and report
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'email', 'owner-a@test.invalid', 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  select count(*) into n from public.today_board(ca.id); assert n = 1, 'board has 1 staff';
  select count(*) into n from public.attendance; assert n = 1, 'owner sees A attendance only';
  select count(*) into n from public.monthly_report(ca.id, current_date); assert n = 1, 'report row';
  perform set_config('role', 'postgres', true);
  raise notice 'ok: board and report';

  -- ===== billing =====
  -- put the clock-in into last month, end the trial, bill last month
  update public.attendance set event_time = last_month + interval '2 days 2 hours', server_time = last_month + interval '2 days 2 hours'
   where member_id = m.id;
  update public.companies set trial_ends_at = last_month, status = 'active', created_at = last_month - interval '1 month' where id = ca.id;
  update public.companies set created_at = last_month - interval '1 month' where id = cb.id;
  n := public.run_monthly_billing(last_month);
  assert n = 1, 'one company charged (B had no clock-ins), got ' || n;
  bal := public.company_balance(ca.id); assert bal = -49000, 'minimum Rp49.000 charged, balance ' || bal;
  assert (select status from public.companies where id = ca.id) = 'grace', 'negative balance -> grace';
  n := public.run_monthly_billing(last_month); assert n = 0, 'second run charges nothing';
  assert public.company_balance(ca.id) = -49000, 'no double charge';
  assert (select waived_reason from public.billing_months where company_id = cb.id and month = last_month) = 'no_clock_ins', 'B not billed';

  -- grace runs out -> locked: owner cannot add staff, staff can still clock in
  update public.companies set grace_until = now() - interval '1 minute' where id = ca.id;
  perform public.enforce_billing_status();
  assert (select status from public.companies where id = ca.id) = 'locked', 'locked after grace';
  perform set_config('request.jwt.claims', json_build_object('sub', ua, 'email', 'owner-a@test.invalid', 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  begin perform public.add_staff(ca.id, 'Sari', '081299998888'); raise exception 'locked add_staff should fail';
  exception when raise_exception then if sqlerrm not like 'workspace_locked%' then raise; end if; end;
  update public.branches set radius_m = 200 where company_id = ca.id; get diagnostics n = row_count;
  assert n = 0, 'locked workspace branches read-only';
  -- owner sees own ledger, asks for a top-up; owner B cannot see it
  select count(*) into n from public.wallet_ledger; assert n = 1, 'A sees own ledger row';
  tr := public.request_topup(ca.id, 100000, 'BCA a.n. Owner A');
  r := public.billing_summary(ca.id); assert (r->>'balance')::bigint = -49000, 'summary balance';
  begin perform public.admin_decide_topup(tr.id, true); raise exception 'owner cannot confirm own top-up';
  exception when raise_exception then if sqlerrm not like 'not_allowed%' then raise; end if; end;
  begin insert into public.wallet_ledger (company_id, kind, amount, balance_after) values (ca.id, 'topup', 999999, 999999);
        raise exception 'direct ledger insert should fail';
  exception when insufficient_privilege then null; end;
  perform set_config('role', 'postgres', true);
  perform set_config('request.jwt.claims', json_build_object('sub', us, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  r := public.clock_event('out', -7.2575, 112.7521, 10, 'device-bbbb2222', ca.id || '/' || m.id || '/6.jpg');
  assert r->>'id' is not null, 'staff can clock while locked';
  select count(*) into n from public.wallet_ledger; assert n = 0, 'staff sees no ledger';
  perform set_config('role', 'postgres', true);
  perform set_config('request.jwt.claims', json_build_object('sub', ub, 'email', 'owner-b@test.invalid', 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  select count(*) into n from public.wallet_ledger; assert n = 0, 'B sees no A ledger';
  select count(*) into n from public.topup_requests; assert n = 0, 'B sees no A top-ups';
  begin perform public.billing_summary(ca.id); raise exception 'B summary of A should fail';
  exception when raise_exception then if sqlerrm not like 'not_allowed%' then raise; end if; end;
  perform set_config('role', 'postgres', true);

  -- platform admin confirms the transfer -> balance 51.000, workspace active again
  perform set_config('request.jwt.claims', json_build_object('sub', uadm, 'email', 'platform-admin@test.invalid', 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  select count(*) into n from public.admin_pending_topups(); assert n = 1, 'admin sees pending top-up';
  tr := public.admin_decide_topup(tr.id, true);
  assert tr.status = 'confirmed', 'confirmed';
  begin perform public.admin_decide_topup(tr.id, true); raise exception 'cannot confirm twice';
  exception when raise_exception then if sqlerrm not like 'not_pending%' then raise; end if; end;
  perform set_config('role', 'postgres', true);
  assert public.company_balance(ca.id) = 51000, 'balance after top-up ' || public.company_balance(ca.id);
  assert (select status from public.companies where id = ca.id) = 'active', 'unlocked after top-up';

  -- price check: 10 staff with selfie = 10 x 9.500 = 95.000
  for i in 1..9 loop
    insert into public.members (company_id, role, full_name, phone) values (ca.id, 'staff', 'S' || i, '6281200000' || lpad(i::text, 3, '0'))
      returning * into m;
    insert into public.attendance (company_id, member_id, kind, event_time, selfie_path)
      values (ca.id, m.id, 'in', last_month + interval '3 days', 'x');
  end loop;
  r := public.month_charge(ca.id, last_month);
  assert (r->>'staff_count')::int = 10 and (r->>'amount')::bigint = 95000, 'month charge for 10 staff: ' || r::text;

  -- anonymous visitors: only invite lookups
  perform set_config('request.jwt.claims', '', true);
  perform set_config('role', 'anon', true);
  begin perform count(*) from public.companies; raise exception 'anon companies should fail';
  exception when insufficient_privilege then null; end;
  begin perform public.create_workspace('x', 'y'); raise exception 'anon create should fail';
  exception when insufficient_privilege then null; end;
  perform public.invite_info('nope');
  perform set_config('role', 'postgres', true);

  raise exception 'ALL_TESTS_PASSED';
end $$;
