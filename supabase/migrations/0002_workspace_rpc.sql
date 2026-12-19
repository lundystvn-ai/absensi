-- Workspace and staff management RPCs.

-- Prices and billing rules (only the platform admin edits; app reads through RPCs)
create table public.price_settings (
  id bigint generated always as identity primary key,
  price_per_staff integer not null,     -- Rupiah per staff who clocked in, per month
  selfie_per_staff integer not null,    -- add-on per staff when selfie is on
  monthly_min integer not null,
  trial_days integer not null default 14,
  grace_days integer not null default 7,
  valid_from date not null unique
);
alter table public.price_settings enable row level security;
revoke all on public.price_settings from anon, authenticated;
-- Selfie add-on price is still open (Rp1.500 is the working figure).
insert into public.price_settings (price_per_staff, selfie_per_staff, monthly_min, trial_days, grace_days, valid_from)
values (8000, 1500, 49000, 14, 7, '2026-01-01');

create or replace function public.current_prices(p_on date default current_date)
returns public.price_settings language sql stable security definer set search_path = public as $$
  select * from price_settings where valid_from <= p_on order by valid_from desc limit 1
$$;

-- short code like KOPI-482
create or replace function public.make_company_code(p_name text) returns text
language plpgsql volatile set search_path = public as $$
declare
  v_prefix text := upper(left(regexp_replace(coalesce(p_name,''), '[^A-Za-z]', '', 'g'), 4));
  v_code text;
begin
  if length(v_prefix) < 3 then v_prefix := rpad(v_prefix, 3, 'X'); end if;
  loop
    v_code := v_prefix || '-' || lpad((floor(random() * 1000))::int::text, 3, '0');
    exit when not exists (select 1 from companies where code = v_code);
  end loop;
  return v_code;
end $$;

create or replace function public.make_token() returns text
language sql volatile as $$
  select translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/=', '-_')
$$;

-- Owner signs up (email login), then creates the workspace.
create or replace function public.create_workspace(p_company_name text, p_owner_name text)
returns public.companies language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_c companies;
  v_p price_settings := current_prices();
begin
  if v_uid is null then raise exception 'not_signed_in'; end if;
  if exists (select 1 from members where user_id = v_uid and role = 'staff') then
    raise exception 'staff_account';
  end if;
  if (select count(*) from members where user_id = v_uid and role = 'owner') >= 5 then
    raise exception 'too_many_workspaces';
  end if;
  insert into companies (name, code, created_by, trial_ends_at)
  values (trim(p_company_name), make_company_code(p_company_name), v_uid,
          now() + make_interval(days => v_p.trial_days))
  returning * into v_c;
  insert into members (company_id, user_id, role, full_name)
  values (v_c.id, v_uid, 'owner', coalesce(nullif(trim(p_owner_name), ''), 'Owner'));
  insert into shifts (company_id, name, start_time, end_time, grace_min)
  values (v_c.id, 'Pagi', '08:00', '17:00', 10);
  return v_c;
end $$;

-- Owner/admin adds a staff member; returns the member with a fresh invite token.
create or replace function public.add_staff(p_company uuid, p_name text, p_phone text,
                                            p_shift uuid default null, p_branch uuid default null)
returns public.members language plpgsql security definer set search_path = public as $$
declare v_m members; v_phone text := norm_phone(p_phone);
begin
  if not is_manager(p_company) then raise exception 'not_allowed'; end if;
  if not company_writable(p_company) then raise exception 'workspace_locked'; end if;
  if v_phone is null or length(v_phone) < 10 or length(v_phone) > 15 then raise exception 'bad_phone'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'bad_name'; end if;
  if p_shift is not null and not exists (select 1 from shifts where id = p_shift and company_id = p_company)
    then raise exception 'bad_shift'; end if;
  if p_branch is not null and not exists (select 1 from branches where id = p_branch and company_id = p_company)
    then raise exception 'bad_branch'; end if;
  insert into members (company_id, role, full_name, phone, shift_id, branch_id,
                       invite_token, invite_expires_at)
  values (p_company, 'staff', trim(p_name), v_phone, p_shift, p_branch,
          make_token(), now() + interval '7 days')
  returning * into v_m;
  v_m.pin_hash := null;
  return v_m;
exception when unique_violation then raise exception 'phone_exists';
end $$;

create or replace function public.update_staff(p_member uuid, p_name text, p_phone text,
                                               p_shift uuid, p_branch uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_c uuid;
begin
  select company_id into v_c from members where id = p_member and role = 'staff';
  if v_c is null or not is_manager(v_c) then raise exception 'not_allowed'; end if;
  if not company_writable(v_c) then raise exception 'workspace_locked'; end if;
  if p_shift is not null and not exists (select 1 from shifts where id = p_shift and company_id = v_c)
    then raise exception 'bad_shift'; end if;
  if p_branch is not null and not exists (select 1 from branches where id = p_branch and company_id = v_c)
    then raise exception 'bad_branch'; end if;
  update members set full_name = coalesce(nullif(trim(p_name), ''), full_name),
                     phone = coalesce(norm_phone(p_phone), phone),
                     shift_id = p_shift, branch_id = p_branch
  where id = p_member;
exception when unique_violation then raise exception 'phone_exists';
end $$;

-- Reset PIN: clears the PIN and the bound phone, makes a new invite link.
create or replace function public.reset_staff_pin(p_member uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v_c uuid; v_t text := make_token();
begin
  select company_id into v_c from members where id = p_member and role = 'staff';
  if v_c is null or not is_manager(v_c) then raise exception 'not_allowed'; end if;
  update members set pin_hash = null, device_id = null, pending_device_id = null,
                     failed_pin = 0, locked_until = null,
                     invite_token = v_t, invite_expires_at = now() + interval '7 days'
  where id = p_member;
  return v_t;
end $$;

-- Approve a phone change the staff member asked for at sign-in.
create or replace function public.approve_device(p_member uuid, p_approve boolean default true)
returns void language plpgsql security definer set search_path = public as $$
declare v_c uuid;
begin
  select company_id into v_c from members where id = p_member and role = 'staff';
  if v_c is null or not is_manager(v_c) then raise exception 'not_allowed'; end if;
  if p_approve then
    update members set device_id = pending_device_id, pending_device_id = null
    where id = p_member and pending_device_id is not null;
  else
    update members set pending_device_id = null where id = p_member;
  end if;
end $$;

create or replace function public.set_member_active(p_member uuid, p_active boolean)
returns void language plpgsql security definer set search_path = public as $$
declare v_c uuid; v_role text;
begin
  select company_id, role into v_c, v_role from members where id = p_member;
  if v_c is null or not is_manager(v_c) then raise exception 'not_allowed'; end if;
  if v_role = 'owner' then raise exception 'cannot_change_owner'; end if;
  update members set active = p_active where id = p_member;
end $$;

-- ---------- staff sign-in (called only by the staff-auth Edge Function) ----------
-- Join with the invite link: set PIN, bind this phone.
create or replace function public.staff_join(p_token text, p_pin text, p_device text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_m members;
begin
  if p_pin !~ '^\d{6}$' then return jsonb_build_object('error', 'bad_pin_format'); end if;
  if p_pin ~ '^(\d)\1{5}$' or p_pin in ('123456','654321','012345') then
    return jsonb_build_object('error', 'pin_too_easy');
  end if;
  if coalesce(length(p_device), 0) < 8 then return jsonb_build_object('error', 'bad_device'); end if;
  select * into v_m from members
   where invite_token = p_token and role = 'staff' for update;
  if v_m.id is null then return jsonb_build_object('error', 'invite_invalid'); end if;
  if v_m.invite_expires_at < now() then return jsonb_build_object('error', 'invite_expired'); end if;
  if not v_m.active then return jsonb_build_object('error', 'inactive'); end if;
  update members set pin_hash = crypt(p_pin, gen_salt('bf', 8)), device_id = p_device,
                     pending_device_id = null, invite_token = null, invite_expires_at = null,
                     failed_pin = 0, locked_until = null
  where id = v_m.id;
  return jsonb_build_object('member_id', v_m.id, 'company_id', v_m.company_id, 'user_id', v_m.user_id);
end $$;

-- Fresh sign-in: workspace code + phone + PIN, on the bound phone.
create or replace function public.staff_login_check(p_code text, p_phone text, p_pin text, p_device text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_m members; v_company companies;
begin
  select * into v_company from companies where code = upper(trim(p_code));
  if v_company.id is null then return jsonb_build_object('error', 'login_failed'); end if;
  select * into v_m from members
   where company_id = v_company.id and role = 'staff' and phone = norm_phone(p_phone) for update;
  if v_m.id is null or v_m.pin_hash is null then return jsonb_build_object('error', 'login_failed'); end if;
  if not v_m.active then return jsonb_build_object('error', 'inactive'); end if;
  if v_m.locked_until is not null and v_m.locked_until > now() then
    return jsonb_build_object('error', 'locked', 'until', v_m.locked_until);
  end if;
  if crypt(p_pin, v_m.pin_hash) <> v_m.pin_hash then
    update members set failed_pin = failed_pin + 1,
      locked_until = case when failed_pin + 1 >= 5 then now() + interval '15 minutes' else null end
    where id = v_m.id;
    return jsonb_build_object('error', 'login_failed');
  end if;
  update members set failed_pin = 0, locked_until = null where id = v_m.id;
  if v_m.device_id is distinct from p_device then
    update members set pending_device_id = p_device where id = v_m.id;
    return jsonb_build_object('error', 'device_pending');
  end if;
  return jsonb_build_object('member_id', v_m.id, 'company_id', v_m.company_id, 'user_id', v_m.user_id);
end $$;

create or replace function public.link_member_user(p_member uuid, p_user uuid)
returns void language sql security definer set search_path = public as $$
  update members set user_id = p_user where id = p_member and user_id is null;
$$;

revoke execute on function public.staff_join(text, text, text) from public, anon, authenticated;
revoke execute on function public.staff_login_check(text, text, text, text) from public, anon, authenticated;
revoke execute on function public.link_member_user(uuid, uuid) from public, anon, authenticated;
grant execute on function public.staff_join(text, text, text) to service_role;
grant execute on function public.staff_login_check(text, text, text, text) to service_role;
grant execute on function public.link_member_user(uuid, uuid) to service_role;

-- public lookup so the join page can show the shop name before the PIN is set
create or replace function public.invite_info(p_token text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('company', c.name, 'code', c.code, 'name', m.full_name,
                            'expired', m.invite_expires_at < now())
  from members m join companies c on c.id = m.company_id
  where m.invite_token = p_token and m.role = 'staff'
$$;
grant execute on function public.invite_info(text) to anon, authenticated;

revoke execute on function public.make_company_code(text) from public, anon, authenticated;
revoke execute on function public.make_token() from public, anon, authenticated;
