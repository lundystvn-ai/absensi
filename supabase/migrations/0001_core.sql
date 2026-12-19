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
