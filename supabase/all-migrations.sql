-- Absensi app: core schema (workspaces, members, branches, shifts, attendance)
-- Every tenant row carries company_id; RLS keeps workspaces apart.

create extension if not exists pgcrypto with schema extensions;

-- ---------- tables ----------
create table public.platform_admins (
  email text primary key
);

create table public.companies (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 2 and 80),
  code text not null unique,
  timezone text not null default 'Asia/Jakarta'
    check (timezone in ('Asia/Jakarta','Asia/Makassar','Asia/Jayapura')),  -- WIB, WITA, WIT
  selfie_required boolean not null default true,
  status text not null default 'trial' check (status in ('trial','active','grace','locked')),
  trial_ends_at timestamptz,
  grace_until timestamptz,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table public.branches (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id) on delete cascade,
  name text not null,
  lat double precision not null check (lat between -90 and 90),
  lng double precision not null check (lng between -180 and 180),
  radius_m integer not null default 100 check (radius_m between 20 and 5000),
  created_at timestamptz not null default now()
);
create index on public.branches(company_id);

create table public.shifts (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id) on delete cascade,
  name text not null,
  start_time time not null,
  end_time time not null,
  grace_min integer not null default 10 check (grace_min between 0 and 240),
  created_at timestamptz not null default now()
);
create index on public.shifts(company_id);

create table public.members (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id) on delete cascade,
  user_id uuid references auth.users(id) on delete set null,
  role text not null check (role in ('owner','admin','staff')),
  full_name text not null,
  phone text,                       -- normalised 62xxxxxxxx, staff only
  pin_hash text,                    -- bcrypt, never readable by clients
  device_id text,                   -- bound phone
  pending_device_id text,           -- waiting for owner approval
  invite_token text unique,         -- one-time join token
  invite_expires_at timestamptz,
  failed_pin integer not null default 0,
  locked_until timestamptz,
  shift_id uuid references public.shifts(id) on delete set null,
  branch_id uuid references public.branches(id) on delete set null,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (company_id, user_id)
);
create unique index members_company_phone on public.members(company_id, phone) where role = 'staff';
create index on public.members(user_id);

create table public.attendance (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id) on delete cascade,
  member_id uuid not null references public.members(id) on delete cascade,
  kind text not null check (kind in ('in','out')),
  server_time timestamptz not null default now(),
  phone_time timestamptz,
  event_time timestamptz not null,         -- server time, or phone time for offline entries
  lat double precision,
  lng double precision,
  accuracy_m double precision,
  branch_id uuid references public.branches(id) on delete set null,
  distance_m integer,
  selfie_path text,
  is_late boolean not null default false,
  late_min integer not null default 0,
  outside boolean not null default false,
  low_accuracy boolean not null default false,
  offline boolean not null default false,
  time_gap boolean not null default false, -- offline phone time far from server time
  client_ref text,                          -- offline queue id, stops double sync
  created_at timestamptz not null default now(),
  unique (member_id, client_ref)
);
create index on public.attendance(company_id, event_time);
create index on public.attendance(member_id, event_time);

-- ---------- helpers ----------
create or replace function public.norm_phone(p text) returns text
language sql immutable as $$
  select case
    when d is null or d = '' then null
    when d like '62%' then d
    when d like '0%' then '62' || substr(d, 2)
    when d like '8%' then '62' || d
    else d end
  from (select regexp_replace(coalesce(p,''), '\D', '', 'g') as d) s
$$;

create or replace function public.is_platform_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from platform_admins
                 where lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')))
$$;

create or replace function public.is_member(p_company uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members
                 where company_id = p_company and user_id = auth.uid() and active)
$$;

create or replace function public.is_manager(p_company uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members
                 where company_id = p_company and user_id = auth.uid() and active
                   and role in ('owner','admin'))
$$;

create or replace function public.is_owner(p_company uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from members
                 where company_id = p_company and user_id = auth.uid() and active
                   and role = 'owner')
$$;

-- locked workspaces are read-only for managers (staff can still clock in)
create or replace function public.company_writable(p_company uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select status <> 'locked' from companies where id = p_company), false)
$$;

create or replace function public.haversine_m(lat1 double precision, lng1 double precision,
                                              lat2 double precision, lng2 double precision)
returns double precision language sql immutable as $$
  select 2 * 6371000 * asin(sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)))
$$;

-- ---------- RLS ----------
alter table public.platform_admins enable row level security;
alter table public.companies enable row level security;
alter table public.branches enable row level security;
alter table public.shifts enable row level security;
alter table public.members enable row level security;
alter table public.attendance enable row level security;

-- platform_admins: nobody reads it through the API
create policy companies_select on public.companies for select to authenticated
  using (public.is_member(id) or public.is_platform_admin());
create policy companies_update on public.companies for update to authenticated
  using (public.is_manager(id) and public.company_writable(id))
  with check (public.is_manager(id));

create policy branches_select on public.branches for select to authenticated
  using (public.is_member(company_id));
create policy branches_write on public.branches for all to authenticated
  using (public.is_manager(company_id) and public.company_writable(company_id))
  with check (public.is_manager(company_id) and public.company_writable(company_id));

create policy shifts_select on public.shifts for select to authenticated
  using (public.is_member(company_id));
create policy shifts_write on public.shifts for all to authenticated
  using (public.is_manager(company_id) and public.company_writable(company_id))
  with check (public.is_manager(company_id) and public.company_writable(company_id));

create policy members_select on public.members for select to authenticated
  using (public.is_manager(company_id) or user_id = auth.uid());

create policy attendance_select on public.attendance for select to authenticated
  using (public.is_manager(company_id)
         or member_id in (select id from public.members where user_id = auth.uid()));

-- table privileges: writes to members/attendance/companies only through RPCs
revoke all on public.platform_admins from anon, authenticated;
revoke all on public.companies, public.members, public.attendance,
              public.branches, public.shifts from anon;
revoke insert, delete on public.companies from authenticated;
revoke update on public.companies from authenticated;
grant update (name, timezone, selfie_required) on public.companies to authenticated;
revoke all on public.members from authenticated;
grant select (id, company_id, user_id, role, full_name, phone, device_id, pending_device_id,
              invite_token, invite_expires_at, shift_id, branch_id, active, created_at,
              locked_until)
  on public.members to authenticated;
revoke insert, update, delete on public.attendance from authenticated;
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
-- Clock-in / clock-out, today's board, monthly report, selfie storage.

-- Staff clock in or out. Server time is the record; phone time is kept for offline entries.
create or replace function public.clock_event(
  p_kind text, p_lat double precision, p_lng double precision, p_accuracy double precision,
  p_device text, p_selfie_path text default null, p_offline boolean default false,
  p_phone_time timestamptz default null, p_client_ref text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_m members; v_c companies; v_s shifts;
  v_now timestamptz := now();
  v_event timestamptz;
  v_last attendance;
  v_branch uuid; v_dist double precision; v_radius int;
  v_late int := 0; v_outside boolean := false; v_gap boolean := false;
  v_local timestamp; v_row attendance;
begin
  if p_kind not in ('in','out') then raise exception 'bad_kind'; end if;
  select * into v_m from members where user_id = auth.uid() and role = 'staff';
  if v_m.id is null then raise exception 'not_staff'; end if;
  if not v_m.active then raise exception 'inactive'; end if;
  if v_m.device_id is distinct from p_device then raise exception 'device_not_bound'; end if;
  select * into v_c from companies where id = v_m.company_id;

  -- same offline entry synced twice: return the first one
  if p_client_ref is not null then
    select * into v_row from attendance where member_id = v_m.id and client_ref = p_client_ref;
    if v_row.id is not null then return to_jsonb(v_row) || jsonb_build_object('duplicate', true); end if;
  end if;

  if v_c.selfie_required and p_selfie_path is null then raise exception 'selfie_required'; end if;
  if p_selfie_path is not null and
     p_selfie_path not like v_m.company_id::text || '/' || v_m.id::text || '/%' then
    raise exception 'bad_selfie_path';
  end if;

  if p_offline and p_phone_time is not null then
    v_event := least(p_phone_time, v_now);
    -- phone time is set by the phone, so a big gap is flagged for the owner to check
    -- (a staff member could otherwise send an "offline" entry with an earlier time to dodge "late")
    v_gap := v_now - p_phone_time > interval '30 minutes' or p_phone_time > v_now + interval '5 minutes';
  else
    v_event := v_now;
  end if;

  -- in and out must alternate within the same local day
  select * into v_last from attendance where member_id = v_m.id
   order by event_time desc limit 1;
  if v_last.id is not null
     and (v_last.event_time at time zone v_c.timezone)::date = (v_event at time zone v_c.timezone)::date
     and v_last.kind = p_kind then
    raise exception 'already_%', case p_kind when 'in' then 'clocked_in' else 'clocked_out' end;
  end if;
  if p_kind = 'out' and (v_last.id is null or v_last.kind <> 'in') then
    raise exception 'not_clocked_in';
  end if;

  -- nearest branch (the staff member's own branch first)
  if p_lat is not null and p_lng is not null then
    select b.id, haversine_m(p_lat, p_lng, b.lat, b.lng), b.radius_m
      into v_branch, v_dist, v_radius
      from branches b where b.company_id = v_m.company_id
     order by (b.id = v_m.branch_id) desc, haversine_m(p_lat, p_lng, b.lat, b.lng) asc
     limit 1;
    if v_branch is not null then
      v_outside := v_dist > v_radius + least(coalesce(p_accuracy, 0), 100);
    end if;
  else
    v_outside := exists (select 1 from branches where company_id = v_m.company_id);
  end if;

  -- late check against the shift start in the workspace's time zone
  if p_kind = 'in' and v_m.shift_id is not null then
    select * into v_s from shifts where id = v_m.shift_id;
    v_local := v_event at time zone v_c.timezone;
    v_late := greatest(0, floor(extract(epoch from (v_local::time - v_s.start_time)) / 60)::int - v_s.grace_min);
    -- an early-morning clock-in for a late shift is not late
    if v_local::time < v_s.start_time then v_late := 0; end if;
    if v_late > 0 then v_late := v_late + v_s.grace_min; end if;
  end if;

  insert into attendance (company_id, member_id, kind, server_time, phone_time, event_time,
                          lat, lng, accuracy_m, branch_id, distance_m, selfie_path,
                          is_late, late_min, outside, low_accuracy, offline, time_gap, client_ref)
  values (v_m.company_id, v_m.id, p_kind, v_now, p_phone_time, v_event,
          p_lat, p_lng, p_accuracy, v_branch, round(v_dist)::int, p_selfie_path,
          v_late > 0, v_late, v_outside, coalesce(p_accuracy, 9999) > 150, coalesce(p_offline, false),
          v_gap, p_client_ref)
  returning * into v_row;
  return to_jsonb(v_row);
end $$;
revoke execute on function public.clock_event(text, double precision, double precision, double precision, text, text, boolean, timestamptz, text) from public, anon;
grant execute on function public.clock_event(text, double precision, double precision, double precision, text, text, boolean, timestamptz, text) to authenticated;

-- Staff home screen: who am I, today's events
create or replace function public.staff_home()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'member', jsonb_build_object('id', m.id, 'name', m.full_name, 'phone', m.phone),
    'company', jsonb_build_object('id', c.id, 'name', c.name, 'code', c.code,
                                  'selfie_required', c.selfie_required, 'timezone', c.timezone),
    'shift', (select jsonb_build_object('name', s.name, 'start', s.start_time, 'end', s.end_time)
              from shifts s where s.id = m.shift_id),
    'today', coalesce((select jsonb_agg(jsonb_build_object('kind', a.kind, 'time', a.event_time,
                         'late_min', a.late_min, 'outside', a.outside, 'distance_m', a.distance_m)
                         order by a.event_time)
              from attendance a where a.member_id = m.id
               and (a.event_time at time zone c.timezone)::date = (now() at time zone c.timezone)::date), '[]'::jsonb),
    'recent', coalesce((select jsonb_agg(x order by x.time desc) from (
              select a.kind, a.event_time as time, a.late_min, a.outside
              from attendance a where a.member_id = m.id order by a.event_time desc limit 20) x), '[]'::jsonb))
  from members m join companies c on c.id = m.company_id
  where m.user_id = auth.uid() and m.role = 'staff'
$$;

-- Owner's board for one day
create or replace function public.today_board(p_company uuid, p_day date default null)
returns table (member_id uuid, full_name text, shift_name text, first_in timestamptz, last_out timestamptz,
               late_min int, outside boolean, offline boolean, status text, selfie_in text, selfie_out text,
               distance_in int, time_gap boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare v_tz text; v_day date;
begin
  if not is_manager(p_company) then raise exception 'not_allowed'; end if;
  select timezone into v_tz from companies where id = p_company;
  v_day := coalesce(p_day, (now() at time zone v_tz)::date);
  return query
  with ev as (
    select a.* from attendance a
    where a.company_id = p_company and (a.event_time at time zone v_tz)::date = v_day)
  select m.id, m.full_name, s.name,
         (select min(e.event_time) from ev e where e.member_id = m.id and e.kind = 'in'),
         (select max(e.event_time) from ev e where e.member_id = m.id and e.kind = 'out'),
         coalesce((select max(e.late_min) from ev e where e.member_id = m.id and e.kind = 'in'), 0),
         coalesce((select bool_or(e.outside) from ev e where e.member_id = m.id), false),
         coalesce((select bool_or(e.offline) from ev e where e.member_id = m.id), false),
         case
           when not exists (select 1 from ev e where e.member_id = m.id) then 'absent'
           when (select e.kind from ev e where e.member_id = m.id order by e.event_time desc limit 1) = 'in' then 'in'
           else 'out' end,
         (select e.selfie_path from ev e where e.member_id = m.id and e.kind = 'in' order by e.event_time limit 1),
         (select e.selfie_path from ev e where e.member_id = m.id and e.kind = 'out' order by e.event_time desc limit 1),
         (select e.distance_m from ev e where e.member_id = m.id and e.kind = 'in' order by e.event_time limit 1),
         coalesce((select bool_or(e.time_gap) from ev e where e.member_id = m.id), false)
  from members m left join shifts s on s.id = m.shift_id
  where m.company_id = p_company and m.role = 'staff' and m.active
  order by m.full_name;
end $$;

-- Monthly recap per staff member (p_month = any day in the month)
create or replace function public.monthly_report(p_company uuid, p_month date)
returns table (member_id uuid, full_name text, phone text, days_present int, late_days int,
               late_minutes int, outside_count int, offline_count int, missing_out int, work_minutes int)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare v_tz text; v_start date := date_trunc('month', p_month)::date;
begin
  if not is_manager(p_company) then raise exception 'not_allowed'; end if;
  select timezone into v_tz from companies where id = p_company;
  return query
  with ev as (
    select a.*, (a.event_time at time zone v_tz)::date as d from attendance a
    where a.company_id = p_company
      and (a.event_time at time zone v_tz)::date >= v_start
      and (a.event_time at time zone v_tz)::date < (v_start + interval '1 month')::date),
  per_day as (
    select ev.member_id, ev.d,
           min(ev.event_time) filter (where kind = 'in') as fin,
           max(ev.event_time) filter (where kind = 'out') as lout,
           max(ev.late_min) filter (where kind = 'in') as late,
           count(*) filter (where outside) as outs,
           count(*) filter (where offline) as offs
    from ev group by ev.member_id, ev.d)
  select m.id, m.full_name, m.phone,
         count(p.d)::int,
         count(p.d) filter (where p.late > 0)::int,
         coalesce(sum(p.late), 0)::int,
         coalesce(sum(p.outs), 0)::int,
         coalesce(sum(p.offs), 0)::int,
         count(p.d) filter (where p.fin is not null and p.lout is null)::int,
         coalesce(sum(extract(epoch from (p.lout - p.fin)) / 60) filter (where p.lout > p.fin), 0)::int
  from members m left join per_day p on p.member_id = m.id
  where m.company_id = p_company and m.role = 'staff'
  group by m.id, m.full_name, m.phone
  order by m.full_name;
end $$;

-- Raw rows for the Excel/CSV export
create or replace function public.attendance_export(p_company uuid, p_month date)
returns table (full_name text, phone text, local_time timestamp, kind text, late_min int,
               outside boolean, distance_m int, offline boolean, branch text)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare v_tz text; v_start date := date_trunc('month', p_month)::date;
begin
  if not is_manager(p_company) then raise exception 'not_allowed'; end if;
  select timezone into v_tz from companies where id = p_company;
  return query
  select m.full_name, m.phone, (a.event_time at time zone v_tz), a.kind, a.late_min, a.outside,
         a.distance_m, a.offline, b.name
  from attendance a join members m on m.id = a.member_id left join branches b on b.id = a.branch_id
  where a.company_id = p_company
    and (a.event_time at time zone v_tz)::date >= v_start
    and (a.event_time at time zone v_tz)::date < (v_start + interval '1 month')::date
  order by m.full_name, a.event_time;
end $$;

-- ---------- selfie storage ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('selfies', 'selfies', false, 300000, array['image/jpeg','image/webp'])
on conflict (id) do nothing;

-- staff upload only into <company_id>/<member_id>/
create policy selfies_staff_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'selfies' and exists (
    select 1 from public.members m
    where m.user_id = auth.uid() and m.role = 'staff' and m.active
      and (storage.foldername(name))[1] = m.company_id::text
      and (storage.foldername(name))[2] = m.id::text));

create policy selfies_read on storage.objects for select to authenticated
  using (bucket_id = 'selfies' and exists (
    select 1 from public.members m
    where m.user_id = auth.uid() and m.active
      and m.company_id::text = (storage.foldername(name))[1]
      and (m.role in ('owner','admin') or (storage.foldername(name))[2] = m.id::text)));
-- Deposit balance, top-up requests, monthly billing, grace and lock.
-- Live payment (Xendit/QRIS) is not wired yet: owners ask for a top-up, the platform
-- admin confirms the bank transfer, and only then a ledger row is written.

create table public.wallet_ledger (
  id bigint generated always as identity primary key,
  company_id uuid not null references public.companies(id) on delete cascade,
  kind text not null check (kind in ('topup','charge','refund','adjust')),
  amount bigint not null,              -- + adds to balance, - takes away
  balance_after bigint not null,
  ref text,
  note text,
  created_by uuid,
  created_at timestamptz not null default now()
);
create index on public.wallet_ledger(company_id, id);

create table public.topup_requests (
  id bigint generated always as identity primary key,
  company_id uuid not null references public.companies(id) on delete cascade,
  amount bigint not null check (amount between 10000 and 100000000),
  method text not null default 'bank_transfer' check (method in ('bank_transfer','qris')),
  note text,
  status text not null default 'pending' check (status in ('pending','confirmed','rejected','cancelled')),
  requested_by uuid,
  decided_by uuid,
  ledger_id bigint references public.wallet_ledger(id),
  created_at timestamptz not null default now(),
  decided_at timestamptz
);
create index on public.topup_requests(company_id, created_at desc);

create table public.billing_months (
  company_id uuid not null references public.companies(id) on delete cascade,
  month date not null,                 -- first day of the billed month
  staff_count int not null,
  selfie_staff int not null,
  price_per_staff int not null,
  selfie_per_staff int not null,
  monthly_min int not null,
  amount bigint not null,
  waived_reason text,                  -- 'trial' when the month was free
  ledger_id bigint references public.wallet_ledger(id),
  created_at timestamptz not null default now(),
  primary key (company_id, month)
);

alter table public.wallet_ledger enable row level security;
alter table public.topup_requests enable row level security;
alter table public.billing_months enable row level security;
revoke all on public.wallet_ledger, public.topup_requests, public.billing_months from anon, authenticated;
grant select on public.wallet_ledger, public.topup_requests, public.billing_months to authenticated;

create policy ledger_select on public.wallet_ledger for select to authenticated
  using (public.is_owner(company_id) or public.is_platform_admin());
create policy topup_select on public.topup_requests for select to authenticated
  using (public.is_owner(company_id) or public.is_platform_admin());
create policy billing_select on public.billing_months for select to authenticated
  using (public.is_owner(company_id) or public.is_platform_admin());

-- the balance is always the ledger's last running total
create or replace function public.company_balance(p_company uuid) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce((select balance_after from wallet_ledger where company_id = p_company
                   order by id desc limit 1), 0)
$$;
revoke execute on function public.company_balance(uuid) from public, anon, authenticated;

-- single writer for the ledger; locks the company row so totals never race
create or replace function public.ledger_add(p_company uuid, p_kind text, p_amount bigint,
                                             p_ref text, p_note text, p_by uuid)
returns public.wallet_ledger language plpgsql security definer set search_path = public as $$
declare v_bal bigint; v_row wallet_ledger;
begin
  perform 1 from companies where id = p_company for update;
  v_bal := company_balance(p_company) + p_amount;
  insert into wallet_ledger (company_id, kind, amount, balance_after, ref, note, created_by)
  values (p_company, p_kind, p_amount, v_bal, p_ref, p_note, p_by) returning * into v_row;
  -- money back in: lift grace or lock
  if v_bal >= 0 then
    update companies set status = 'active', grace_until = null
     where id = p_company and status in ('grace','locked');
  end if;
  return v_row;
end $$;
revoke execute on function public.ledger_add(uuid, text, bigint, text, text, uuid) from public, anon, authenticated;

-- what one month costs for a company (staff who clocked in that month)
create or replace function public.month_charge(p_company uuid, p_month date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_start date := date_trunc('month', p_month)::date;
  v_end date := (date_trunc('month', p_month) + interval '1 month')::date;
  v_tz text; v_p price_settings := current_prices(v_start);
  v_staff int; v_selfie int; v_amount bigint;
begin
  select timezone into v_tz from companies where id = p_company;
  select count(distinct a.member_id),
         count(distinct a.member_id) filter (where a.selfie_path is not null)
    into v_staff, v_selfie
    from attendance a join members m on m.id = a.member_id and m.role = 'staff'
   where a.company_id = p_company
     and (a.event_time at time zone v_tz)::date >= v_start
     and (a.event_time at time zone v_tz)::date < v_end;
  v_amount := greatest(v_p.monthly_min, v_staff * v_p.price_per_staff + v_selfie * v_p.selfie_per_staff);
  return jsonb_build_object('month', v_start, 'staff_count', v_staff, 'selfie_staff', v_selfie,
    'price_per_staff', v_p.price_per_staff, 'selfie_per_staff', v_p.selfie_per_staff,
    'monthly_min', v_p.monthly_min, 'amount', v_amount);
end $$;
revoke execute on function public.month_charge(uuid, date) from public, anon, authenticated;

-- Runs on the 1st (pg_cron). Bills the month before. Safe to run twice.
create or replace function public.run_monthly_billing(p_month date default null)
returns int language plpgsql security definer set search_path = public as $$
declare
  v_month date := date_trunc('month', coalesce(p_month, (now() at time zone 'Asia/Jakarta')::date - interval '1 month'))::date;
  v_month_end timestamptz;
  c companies; j jsonb; v_led wallet_ledger; v_n int := 0; v_p price_settings := current_prices(v_month);
begin
  for c in select * from companies where created_at < (v_month + interval '1 month') loop
    continue when exists (select 1 from billing_months where company_id = c.id and month = v_month);
    j := month_charge(c.id, v_month);
    v_month_end := ((v_month + interval '1 month')::timestamp at time zone c.timezone);
    if (j->>'staff_count')::int = 0 then
      insert into billing_months values (c.id, v_month, 0, 0, v_p.price_per_staff, v_p.selfie_per_staff,
                                         v_p.monthly_min, 0, 'no_clock_ins', null, now());
    elsif c.trial_ends_at is not null and c.trial_ends_at >= v_month_end then
      insert into billing_months values (c.id, v_month, (j->>'staff_count')::int, (j->>'selfie_staff')::int,
        v_p.price_per_staff, v_p.selfie_per_staff, v_p.monthly_min, 0, 'trial', null, now());
    else
      v_led := ledger_add(c.id, 'charge', -((j->>'amount')::bigint), 'bill:' || to_char(v_month, 'YYYY-MM'),
                          'Tagihan ' || to_char(v_month, 'MM/YYYY') || ': ' || (j->>'staff_count') || ' staf', null);
      insert into billing_months values (c.id, v_month, (j->>'staff_count')::int, (j->>'selfie_staff')::int,
        v_p.price_per_staff, v_p.selfie_per_staff, v_p.monthly_min, (j->>'amount')::bigint, null, v_led.id, now());
      if v_led.balance_after < 0 then
        update companies set status = 'grace', grace_until = now() + make_interval(days => v_p.grace_days)
         where id = c.id and status in ('trial','active');
      end if;
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end $$;
revoke execute on function public.run_monthly_billing(date) from public, anon, authenticated;

-- Daily: end trials, lock workspaces whose grace ran out unpaid.
create or replace function public.enforce_billing_status()
returns void language plpgsql security definer set search_path = public as $$
begin
  update companies set status = 'active' where status = 'trial' and trial_ends_at < now();
  update companies c set status = 'locked'
   where c.status = 'grace' and c.grace_until < now() and company_balance(c.id) < 0;
  update companies c set status = 'active', grace_until = null
   where c.status in ('grace','locked') and company_balance(c.id) >= 0;
end $$;
revoke execute on function public.enforce_billing_status() from public, anon, authenticated;

-- ---------- owner side ----------
create or replace function public.billing_summary(p_company uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_c companies; v_this jsonb; v_bal bigint; v_p price_settings := current_prices();
begin
  if not is_owner(p_company) and not is_platform_admin() then raise exception 'not_allowed'; end if;
  select * into v_c from companies where id = p_company;
  v_bal := company_balance(p_company);
  v_this := month_charge(p_company, (now() at time zone v_c.timezone)::date);
  return jsonb_build_object(
    'balance', v_bal, 'status', v_c.status, 'trial_ends_at', v_c.trial_ends_at,
    'grace_until', v_c.grace_until,
    'prices', jsonb_build_object('price_per_staff', v_p.price_per_staff,
               'selfie_per_staff', v_p.selfie_per_staff, 'monthly_min', v_p.monthly_min),
    'this_month', v_this,
    'low_balance', v_bal < (v_this->>'amount')::bigint,
    'next_bill_date', (date_trunc('month', now() at time zone v_c.timezone) + interval '1 month')::date);
end $$;

create or replace function public.request_topup(p_company uuid, p_amount bigint, p_note text default null)
returns public.topup_requests language plpgsql security definer set search_path = public as $$
declare v_r topup_requests;
begin
  if not is_owner(p_company) then raise exception 'not_allowed'; end if;
  if (select count(*) from topup_requests where company_id = p_company and status = 'pending') >= 3 then
    raise exception 'too_many_pending';
  end if;
  insert into topup_requests (company_id, amount, note, requested_by)
  values (p_company, p_amount, left(p_note, 200), auth.uid()) returning * into v_r;
  return v_r;
end $$;

create or replace function public.cancel_topup(p_request bigint)
returns void language plpgsql security definer set search_path = public as $$
declare v_c uuid;
begin
  select company_id into v_c from topup_requests where id = p_request and status = 'pending';
  if v_c is null or not is_owner(v_c) then raise exception 'not_allowed'; end if;
  update topup_requests set status = 'cancelled', decided_at = now(), decided_by = auth.uid() where id = p_request;
end $$;

-- ---------- platform admin (you) ----------
create or replace function public.admin_decide_topup(p_request bigint, p_confirm boolean, p_note text default null)
returns public.topup_requests language plpgsql security definer set search_path = public as $$
declare v_r topup_requests; v_led wallet_ledger;
begin
  if not is_platform_admin() then raise exception 'not_allowed'; end if;
  select * into v_r from topup_requests where id = p_request for update;
  if v_r.id is null or v_r.status <> 'pending' then raise exception 'not_pending'; end if;
  if p_confirm then
    v_led := ledger_add(v_r.company_id, 'topup', v_r.amount, 'topup:' || v_r.id,
                        coalesce(p_note, 'Top-up transfer bank'), auth.uid());
    update topup_requests set status = 'confirmed', decided_by = auth.uid(), decided_at = now(),
                              ledger_id = v_led.id where id = p_request returning * into v_r;
  else
    update topup_requests set status = 'rejected', decided_by = auth.uid(), decided_at = now(),
                              note = coalesce(p_note, note) where id = p_request returning * into v_r;
  end if;
  return v_r;
end $$;

create or replace function public.admin_adjust(p_company uuid, p_amount bigint, p_note text)
returns public.wallet_ledger language plpgsql security definer set search_path = public as $$
begin
  if not is_platform_admin() then raise exception 'not_allowed'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'note_required'; end if;
  return ledger_add(p_company, case when p_amount >= 0 then 'adjust' else 'refund' end,
                    p_amount, 'admin', p_note, auth.uid());
end $$;

create or replace function public.admin_overview()
returns table (company_id uuid, name text, code text, status text, balance bigint, staff int,
               pending_topups bigint, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not is_platform_admin() then raise exception 'not_allowed'; end if;
  return query
  select c.id, c.name, c.code, c.status, company_balance(c.id),
         (select count(*)::int from members m where m.company_id = c.id and m.role = 'staff' and m.active),
         (select coalesce(sum(t.amount), 0)::bigint from topup_requests t where t.company_id = c.id and t.status = 'pending'),
         c.created_at
  from companies c order by c.created_at desc;
end $$;

-- platform admins can read every pending request with its shop name
create or replace function public.admin_pending_topups()
returns table (id bigint, company_id uuid, company text, code text, amount bigint, note text, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not is_platform_admin() then raise exception 'not_allowed'; end if;
  return query select t.id, t.company_id, c.name, c.code, t.amount, t.note, t.created_at
  from topup_requests t join companies c on c.id = t.company_id
  where t.status = 'pending' order by t.created_at;
end $$;

-- me: what can this user see (owner/admin workspaces, staff, platform admin)
create or replace function public.my_context()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'platform_admin', is_platform_admin(),
    'workspaces', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'code', c.code,
                     'role', m.role, 'status', c.status) order by c.created_at)
                   from members m join companies c on c.id = m.company_id
                   where m.user_id = auth.uid() and m.active), '[]'::jsonb))
$$;

-- schedules (pg_cron runs in UTC; 17:05 UTC = 00:05 WIB; billing only acts on the 1st WIB)
create extension if not exists pg_cron;
select cron.schedule('absensi-monthly-billing', '5 17 * * *',
  $$ select public.run_monthly_billing() where (now() at time zone 'Asia/Jakarta')::date
       = date_trunc('month', now() at time zone 'Asia/Jakarta')::date $$);
select cron.schedule('absensi-billing-status', '15 17 * * *', $$ select public.enforce_billing_status() $$);
-- Anonymous visitors may only look up an invite; everything else needs a sign-in.
-- Postgres gives EXECUTE on new functions to PUBLIC, and anon inherits it, so revoking from
-- anon alone is not enough: revoke from PUBLIC too. Signed-in users keep the explicit grant
-- Supabase gives "authenticated" (functions revoked from authenticated earlier stay revoked).
revoke execute on all functions in schema public from public, anon;
alter default privileges in schema public revoke execute on functions from public, anon;
grant execute on function public.invite_info(text) to anon;
-- Selfie retention: the cleanup-selfies Edge Function deletes files older than 90 days.
create or replace function public.old_selfies(p_days int, p_limit int)
returns table (id uuid, selfie_path text) language sql stable security definer set search_path = public as $$
  select a.id, a.selfie_path from attendance a
  where a.selfie_path is not null and a.server_time < now() - make_interval(days => p_days)
  order by a.server_time limit p_limit
$$;
create or replace function public.mark_selfies_removed(p_ids uuid[])
returns void language sql security definer set search_path = public as $$
  update attendance set selfie_path = null where id = any(p_ids)
$$;
revoke execute on function public.old_selfies(int, int) from public, anon, authenticated;
revoke execute on function public.mark_selfies_removed(uuid[]) from public, anon, authenticated;
grant execute on function public.old_selfies(int, int) to service_role;
grant execute on function public.mark_selfies_removed(uuid[]) to service_role;
-- The daily schedule (pg_net call with the CRON_SECRET) is added once the project URL exists.
-- Selfie cleanup schedule. The shared secret is made by the database itself and kept in Vault,
-- so nobody has to type or copy it: pg_cron reads it from Vault, and the cleanup-selfies
-- Edge Function checks it through cron_secret_ok() (service role only).
select vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'absensi_cron_secret',
                           'Shared secret between pg_cron and the cleanup-selfies Edge Function')
where not exists (select 1 from vault.secrets where name = 'absensi_cron_secret');

create or replace function public.cron_secret_ok(p_secret text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(p_secret, '') <> '' and exists (
    select 1 from vault.decrypted_secrets where name = 'absensi_cron_secret' and decrypted_secret = p_secret)
$$;
revoke execute on function public.cron_secret_ok(text) from public, anon, authenticated;
grant execute on function public.cron_secret_ok(text) to service_role;

-- daily at 18:30 UTC = 01:30 WIB
select cron.schedule('absensi-cleanup-selfies', '30 18 * * *', $$
  select net.http_post(
    url := 'https://auuhcguhkgczgcdoghjq.supabase.co/functions/v1/cleanup-selfies',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret',
      (select decrypted_secret from vault.decrypted_secrets where name = 'absensi_cron_secret')),
    body := '{}'::jsonb)
$$);
-- Security Advisor clean-up: fixed search_path on helper functions, pg_net out of public.
-- The 28 warnings left are on purpose: every SECURITY DEFINER RPC checks the caller itself
-- (is_manager / is_owner / is_platform_admin / auth.uid()), and invite_info is the public invite lookup.
alter function public.norm_phone(text) set search_path = '';
alter function public.make_token() set search_path = '';
alter function public.haversine_m(double precision, double precision, double precision, double precision) set search_path = '';
drop extension if exists pg_net;
create extension pg_net with schema extensions;
