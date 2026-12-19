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
