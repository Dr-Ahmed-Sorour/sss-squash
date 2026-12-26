-- S.S.S · Sorour Squash School
-- Paste this whole file in Supabase → SQL Editor → Run. Safe to run again.


-- ===== Tables =====
create table if not exists coaches (email text primary key);

create table if not exists settings (
  id int primary key default 1 check (id = 1),
  start_date date not null default date '2027-01-01',   -- accounts are counted from this day
  court_rent int not null default 130
);
insert into settings (id) values (1) on conflict do nothing;

create table if not exists players (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  phone text not null default '',
  price int not null default 600,          -- per session
  monday_flat int,                         -- fixed monthly price for Mondays (null = normal)
  opening_balance int not null default 0,  -- owed before start_date (negative = credit)
  token text not null unique default replace(gen_random_uuid()::text, '-', ''),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

-- Regular weekly schedule. A new row with a later from_day replaces the older one from that day on.
create table if not exists weekly (
  dow smallint not null check (dow in (1, 3, 6)),   -- 6 Sat, 1 Mon, 3 Wed
  slot smallint not null check (slot between 0 and 7),
  from_day date not null,
  player_id uuid references players on delete set null,
  blocked boolean not null default false,
  primary key (dow, slot, from_day)
);

-- One-day change. player_id null and blocked false = free that day.
create table if not exists overrides (
  day date not null,
  slot smallint not null check (slot between 0 and 7),
  player_id uuid references players on delete set null,
  blocked boolean not null default false,
  primary key (day, slot)
);

create table if not exists cancels (
  day date not null,
  slot smallint not null check (slot between 0 and 7),
  kind text not null check (kind in ('coach', 'early', 'same')),
  primary key (day, slot)
);

create table if not exists payments (
  id bigint generated always as identity primary key,
  player_id uuid not null references players on delete cascade,
  amount int not null,
  paid_on date not null default ((now() at time zone 'Africa/Cairo')::date),
  note text
);

-- ===== Who is the coach =====
create or replace function is_coach() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from coaches where lower(email) = lower(coalesce(auth.jwt() ->> 'email', '')))
$$;

alter table coaches   enable row level security;
alter table settings  enable row level security;
alter table players   enable row level security;
alter table weekly    enable row level security;
alter table overrides enable row level security;
alter table cancels   enable row level security;
alter table payments  enable row level security;

do $$
declare t text;
begin
  foreach t in array array['settings','players','weekly','overrides','cancels','payments'] loop
    execute format('drop policy if exists coach_all on %I', t);
    execute format('create policy coach_all on %I for all to authenticated using (is_coach()) with check (is_coach())', t);
  end loop;
end $$;
drop policy if exists coach_read on coaches;
create policy coach_read on coaches for select to authenticated using (is_coach());

-- ===== Schedule helpers (run with the caller's rights) =====
create or replace function cairo_today() returns date
language sql stable set search_path = public as $$ select (now() at time zone 'Africa/Cairo')::date $$;

create or replace function grid(d1 date, d2 date)
returns table (day date, slot int, player_id uuid, blocked boolean, cancel text)
language sql stable set search_path = public as $$
  select g.d::date, s,
         case when o.day is not null then o.player_id else w.player_id end,
         case when o.day is not null then o.blocked else coalesce(w.blocked, false) end,
         k.kind
  from generate_series(d1, d2, interval '1 day') g(d)
  cross join generate_series(0, 7) s
  left join overrides o on o.day = g.d::date and o.slot = s
  left join lateral (
    select w.player_id, w.blocked from weekly w
    where w.dow = extract(dow from g.d) and w.slot = s and w.from_day <= g.d::date
    order by w.from_day desc limit 1
  ) w on true
  left join cancels k on k.day = g.d::date and k.slot = s
  where extract(dow from g.d) in (1, 3, 6)
  order by 1, 2
$$;

-- Running account of every player up to the end of the current month.
create or replace function balances()
returns table (player_id uuid, month_sessions int, month_due int, total_due int, paid int, balance int)
language sql stable set search_path = public as $$
  with st as (select start_date from settings where id = 1),
  g as (
    select g.* from st, grid(st.start_date,
      (date_trunc('month', cairo_today()) + interval '1 month - 1 day')::date) g
    where g.player_id is not null and not g.blocked and (g.cancel is null or g.cancel = 'same')
  ),
  per as (
    select g.player_id, date_trunc('month', g.day)::date m, count(*)::int n,
      sum(case when p.monday_flat is not null and extract(dow from g.day) = 1 then 0 else p.price end)::int amt,
      bool_or(p.monday_flat is not null and extract(dow from g.day) = 1) hasmon,
      max(p.monday_flat) mf
    from g join players p on p.id = g.player_id
    group by 1, 2
  ),
  pm as (select player_id, m, n, amt + case when hasmon then mf else 0 end total from per),
  pay as (select player_id, sum(amount)::int s from payments group by 1),
  cur as (select date_trunc('month', cairo_today())::date m)
  select p.id,
    coalesce((select n from pm, cur where pm.player_id = p.id and pm.m = cur.m), 0),
    coalesce((select total from pm, cur where pm.player_id = p.id and pm.m = cur.m), 0),
    (p.opening_balance + coalesce((select sum(total) from pm where pm.player_id = p.id), 0))::int,
    coalesce(pay.s, 0),
    (p.opening_balance + coalesce((select sum(total) from pm where pm.player_id = p.id), 0) - coalesce(pay.s, 0))::int
  from players p left join pay on pay.player_id = p.id
$$;

-- ===== What a mother sees (only through her private link) =====
create or replace function mom_view(tok text) returns json
language plpgsql stable security definer set search_path = public as $$
declare
  p players; t date := cairo_today(); b record; nx record; days json;
begin
  select * into p from players where token = tok and active;
  if not found then return null; end if;

  select json_agg(json_build_object('day', d.day, 'slots', d.slots) order by d.day) into days from (
    select g.day, json_agg(json_build_object('slot', g.slot, 'state',
      case
        when g.player_id = p.id then case when g.cancel is null then 'mine' else 'off' end
        when g.blocked then 'busy'
        when g.player_id is null or g.cancel = 'early' then 'free'
        else 'busy'
      end) order by g.slot) slots
    from grid(t, t + 6) g
    where g.day in (select x.day from grid(t, t + 6) x group by x.day order by x.day limit 3)
    group by g.day
  ) d;

  select g.day, g.slot into nx from grid(t, t + 35) g
  where g.player_id = p.id and g.cancel is null and not g.blocked order by g.day, g.slot limit 1;

  select * into b from balances() x where x.player_id = p.id;

  return json_build_object(
    'name', p.name, 'days', days,
    'next', case when nx.day is null then null else json_build_object('day', nx.day, 'slot', nx.slot) end,
    'month_sessions', coalesce(b.month_sessions, 0),
    'balance', coalesce(b.balance, 0));
end $$;

revoke execute on function mom_view(text) from public;
grant execute on function mom_view(text) to anon, authenticated;
revoke execute on function is_coach() from public, anon;
grant execute on function is_coach() to authenticated;

-- ===== Public: free/busy for the next 3 training days (no names) =====
create or replace function public_week() returns json
language sql stable security definer set search_path = public as $$
  select json_agg(json_build_object('day', d.day, 'slots', d.slots) order by d.day) from (
    select g.day, json_agg(json_build_object('slot', g.slot, 'state',
      case when g.blocked then 'busy'
           when g.player_id is null or g.cancel = 'early' then 'free'
           else 'busy' end) order by g.slot) slots
    from grid(cairo_today(), cairo_today() + 6) g
    where g.day in (select x.day from grid(cairo_today(), cairo_today() + 6) x group by x.day order by x.day limit 3)
    group by g.day
  ) d
$$;
revoke execute on function public_week() from public;
grant execute on function public_week() to anon, authenticated;

-- ===== 2026-12-25: billing from the 25th + families =====
-- From the 25th, balances include next month's package (payment window 25 → 3).
-- Players sharing `family` are one account with one link (mom_view sums them).
alter table players add column if not exists family text;

create or replace function bill_month() returns date
language sql stable set search_path = public as $$
  select case when extract(day from cairo_today()) >= 25
    then (date_trunc('month', cairo_today()) + interval '1 month')::date
    else date_trunc('month', cairo_today())::date end
$$;

drop function if exists balances();
create function balances()
returns table (player_id uuid, month_sessions int, month_due int, total_due int, paid int, balance int, bill_month date)
language sql stable set search_path = public as $$
  with st as (select start_date from settings where id = 1),
  bm as (select bill_month() m),
  g as (
    select g.* from st, bm, grid(st.start_date, (bm.m + interval '1 month - 1 day')::date) g
    where g.player_id is not null and not g.blocked and (g.cancel is null or g.cancel = 'same')
  ),
  per as (
    select g.player_id, date_trunc('month', g.day)::date m, count(*)::int n,
      sum(case when p.monday_flat is not null and extract(dow from g.day) = 1 then 0 else p.price end)::int amt,
      bool_or(p.monday_flat is not null and extract(dow from g.day) = 1) hasmon,
      max(p.monday_flat) mf
    from g join players p on p.id = g.player_id
    group by 1, 2
  ),
  pm as (select player_id, m, n, amt + case when hasmon then mf else 0 end total from per),
  pay as (select player_id, sum(amount)::int s from payments group by 1)
  select p.id,
    coalesce((select n from pm, bm where pm.player_id = p.id and pm.m = bm.m), 0),
    coalesce((select total from pm, bm where pm.player_id = p.id and pm.m = bm.m), 0),
    (p.opening_balance + coalesce((select sum(total) from pm where pm.player_id = p.id), 0))::int,
    coalesce(pay.s, 0),
    (p.opening_balance + coalesce((select sum(total) from pm where pm.player_id = p.id), 0) - coalesce(pay.s, 0))::int,
    (select m from bm)
  from players p left join pay on pay.player_id = p.id
$$;

create or replace function mom_view(tok text) returns json
language plpgsql stable security definer set search_path = public as $$
declare
  p players; ids uuid[]; t date := cairo_today(); nx record; days json; bal int; ms int; md int;
begin
  select * into p from players where token = tok and active;
  if not found then return null; end if;
  select array_agg(id) into ids from players
   where active and (id = p.id or (p.family is not null and family = p.family));

  select json_agg(json_build_object('day', d.day, 'slots', d.slots) order by d.day) into days from (
    select g.day, json_agg(json_build_object('slot', g.slot,
      'state', case
        when g.player_id = any(ids) then case when g.cancel is null then 'mine' else 'off' end
        when g.blocked then 'busy'
        when g.player_id is null or g.cancel = 'early' then 'free'
        else 'busy' end,
      'kid', case when g.player_id = any(ids) then (select split_part(name, ' ', 1) from players where id = g.player_id) end
      ) order by g.slot) slots
    from grid(t, t + 6) g
    where g.day in (select x.day from grid(t, t + 6) x group by x.day order by x.day limit 3)
    group by g.day
  ) d;

  select g.day, g.slot, (select split_part(name, ' ', 1) from players where id = g.player_id) kid into nx
  from grid(t, t + 35) g
  where g.player_id = any(ids) and g.cancel is null and not g.blocked order by g.day, g.slot limit 1;

  select coalesce(sum(balance), 0), coalesce(sum(month_sessions), 0), coalesce(sum(month_due), 0)
    into bal, ms, md from balances() x where x.player_id = any(ids);

  return json_build_object(
    'name', coalesce(p.family, p.name), 'family', p.family is not null, 'days', days,
    'next', case when nx.day is null then null else json_build_object('day', nx.day, 'slot', nx.slot, 'kid', nx.kid) end,
    'month_sessions', ms, 'month_due', md, 'bill_month', bill_month(),
    'balance', bal);
end $$;
revoke execute on function mom_view(text) from public;
grant execute on function mom_view(text) to anon, authenticated;

-- ===== 2026-12-26: mother's account tab (lamps per session + carried sessions + history) =====
-- carry: sessions carried INTO a month. A row here wins; otherwise a month after the start
-- month carries the red sessions (early / coach cancels, coach days off) of the month before.
create table if not exists carry (
  player_id uuid not null references players on delete cascade,
  month date not null,
  n int not null,
  primary key (player_id, month)
);
alter table carry enable row level security;
drop policy if exists coach_all on carry;
create policy coach_all on carry for all to authenticated using (is_coach()) with check (is_coach());

create or replace function mom_account(tok text) returns json
language plpgsql stable security definer set search_path = public as $$
declare
  p players; ids uuid[]; st date; m0 date; bm date;
  nowc timestamp := now() at time zone 'Africa/Cairo';
  res json;
begin
  select * into p from players where token = tok and active;
  if not found then return null; end if;
  select array_agg(id) into ids from players
   where active and (id = p.id or (p.family is not null and family = p.family));
  select start_date into st from settings where id = 1;
  m0 := date_trunc('month', st)::date;
  bm := bill_month();

  with g as (
    select g.day, g.slot, g.cancel, g.blocked,
      coalesce(g.player_id, w.player_id) pid
    from grid(st, (bm + interval '1 month - 1 day')::date) g
    left join lateral (
      select w.player_id from weekly w
      where w.dow = extract(dow from g.day) and w.slot = g.slot and w.from_day <= g.day
      order by w.from_day desc limit 1
    ) w on true
    where (g.player_id = any(ids))
       or (g.blocked and g.player_id is null and w.player_id = any(ids))
  ),
  it as (
    select date_trunc('month', day)::date m, day, slot,
      (select split_part(name, ' ', 1) from players where id = pid) kid,
      case when blocked or cancel in ('early', 'coach') then 'r'
           when day + time '15:45' + (slot + 1) * interval '45 minutes' < nowc then 'g'
           else 'y' end lamp
    from g
  ),
  ms as (select gs::date m from generate_series(m0, bm, interval '1 month') gs),
  ex as (select month m, sum(n)::int n from carry where player_id = any(ids) group by 1)
  select json_agg(json_build_object(
      'm', ms.m,
      'carry', coalesce((select n from ex where ex.m = ms.m),
                 case when ms.m > m0 then (select count(*) from it where it.m = (ms.m - interval '1 month')::date and lamp = 'r')::int end),
      'items', coalesce((select json_agg(json_build_object('day', day, 'slot', slot, 'kid', kid, 'lamp', lamp) order by day, slot)
                         from it where it.m = ms.m), '[]'::json)
    ) order by ms.m desc)
  into res from ms;

  return json_build_object('family', p.family is not null, 'months', coalesce(res, '[]'::json));
end $$;
revoke execute on function mom_account(text) from public;
grant execute on function mom_account(text) to anon, authenticated;
