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
