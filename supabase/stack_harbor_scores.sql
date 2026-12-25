-- Stack Harbor scoreboard.
-- Run once in the Supabase SQL editor of the game's project. Safe to run again.
--
-- Clients never touch the table directly: RLS is on with no policies, and the
-- browser only calls the two functions below with the publishable key.
-- stack_harbor_submit checks that a score is possible for the number of
-- containers stacked, limits each device to one submission every 5 seconds,
-- and refuses a name another device already uses ("name taken").
-- The daily challenge (bottom of the file) keeps a separate board per UTC day.

create table if not exists public.stack_harbor_scores (
  device_id   uuid primary key,
  name        text not null check (char_length(name) between 1 and 16),
  score       integer not null default 0 check (score between 0 and 1000000),
  best_streak integer not null default 0 check (best_streak >= 0),
  ships       integer not null default 0 check (ships >= 0),
  achieved_at timestamptz not null default now(),   -- when the best score was set (tie-break)
  updated_at  timestamptz not null default now()    -- last submission (rate limit)
);

alter table public.stack_harbor_scores enable row level security;
revoke all on table public.stack_harbor_scores from anon, authenticated;

-- Names are unique, ignoring upper/lower case. Existing duplicates are fixed first:
-- the earliest holder keeps the name, later ones get a short suffix from their device id.
with d as (
  select device_id, name,
         row_number() over (partition by lower(name) order by achieved_at, device_id) as n
  from public.stack_harbor_scores
)
update public.stack_harbor_scores s
set name = left(d.name, 11) || '-' || substr(replace(s.device_id::text, '-', ''), 1, 4)
from d
where d.device_id = s.device_id and d.n > 1;

create unique index if not exists stack_harbor_scores_name_unique on public.stack_harbor_scores (lower(name));

-- Save a finished run. Keeps the best score per device; the name always updates.
create or replace function public.stack_harbor_submit(
  p_device uuid, p_name text, p_score integer, p_streak integer, p_ships integer, p_blocks integer
)
returns table (rank bigint, best integer)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text := left(regexp_replace(btrim(coalesce(p_name, '')), '\s+', ' ', 'g'), 16);
  v_last timestamptz;
begin
  if p_device is null or v_name = '' then
    raise exception 'name required';
  end if;
  -- Each container scores at most 9 points (1 + a streak bonus capped at 8),
  -- or 18 when Fever doubles a perfect drop.
  if p_blocks is null or p_score is null or p_streak is null or p_ships is null
     or p_blocks < 0 or p_blocks > 5000 or p_score < 0 or p_streak < 0 or p_ships < 0
     or p_score > p_blocks * 18 or p_streak > p_blocks or p_ships > p_blocks / 10 then
    raise exception 'score not possible';
  end if;

  if exists (select 1 from public.stack_harbor_scores x
             where lower(x.name) = lower(v_name) and x.device_id <> p_device) then
    raise exception 'name taken';
  end if;

  select s.updated_at into v_last from public.stack_harbor_scores s where s.device_id = p_device;
  if v_last is not null and v_last > now() - interval '5 seconds' then
    raise exception 'too many submissions';
  end if;

  begin
    insert into public.stack_harbor_scores as s (device_id, name, score, best_streak, ships, achieved_at, updated_at)
    values (p_device, v_name, p_score, p_streak, p_ships, now(), now())
    on conflict (device_id) do update set
      name        = excluded.name,
      best_streak = case when excluded.score > s.score then excluded.best_streak else s.best_streak end,
      ships       = case when excluded.score > s.score then excluded.ships else s.ships end,
      achieved_at = case when excluded.score > s.score then now() else s.achieved_at end,
      score       = greatest(s.score, excluded.score),
      updated_at  = now();
  exception when unique_violation then
    raise exception 'name taken';            -- two devices claimed the same name at the same moment
  end;

  return query
    select r.rank, r.score
    from (
      select x.device_id, x.score, rank() over (order by x.score desc, x.achieved_at asc) as rank
      from public.stack_harbor_scores x
      where x.score > 0
    ) r
    where r.device_id = p_device;
end;
$$;

-- Top players, plus the caller's own row when it is outside the top.
create or replace function public.stack_harbor_top(p_device uuid default null, p_limit integer default 50)
returns table (rank bigint, name text, score integer, best_streak integer, ships integer, is_you boolean)
language sql
stable
security definer
set search_path = public
as $$
  with ranked as (
    select s.device_id, s.name, s.score, s.best_streak, s.ships,
           rank() over (order by s.score desc, s.achieved_at asc) as rank
    from public.stack_harbor_scores s
    where s.score > 0
  )
  select r.rank, r.name, r.score, r.best_streak, r.ships, coalesce(r.device_id = p_device, false)
  from ranked r
  where r.rank <= least(greatest(coalesce(p_limit, 50), 1), 100) or r.device_id = p_device
  order by r.rank, r.name;
$$;

revoke all on function public.stack_harbor_submit(uuid, text, integer, integer, integer, integer) from public;
revoke all on function public.stack_harbor_top(uuid, integer) from public;
grant execute on function public.stack_harbor_submit(uuid, text, integer, integer, integer, integer) to anon, authenticated;
grant execute on function public.stack_harbor_top(uuid, integer) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Daily challenge: one shared run per UTC day, its own "Today" board.
-- A daily run also counts toward the all-time board (it goes through stack_harbor_submit,
-- so the same checks, name rules and rate limit apply).

create table if not exists public.stack_harbor_daily (
  day         date not null,
  device_id   uuid not null references public.stack_harbor_scores (device_id) on delete cascade,
  score       integer not null default 0 check (score between 0 and 1000000),
  best_streak integer not null default 0 check (best_streak >= 0),
  ships       integer not null default 0 check (ships >= 0),
  achieved_at timestamptz not null default now(),
  primary key (day, device_id)
);
alter table public.stack_harbor_daily enable row level security;
revoke all on table public.stack_harbor_daily from anon, authenticated;
create index if not exists stack_harbor_daily_board on public.stack_harbor_daily (day, score desc, achieved_at);

create or replace function public.stack_harbor_submit_daily(
  p_device uuid, p_name text, p_day date, p_score integer, p_streak integer, p_ships integer, p_blocks integer
)
returns table (daily_rank bigint, daily_best integer, rank bigint, best integer)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date := (now() at time zone 'utc')::date;
  v_rank bigint;
  v_best integer;
begin
  -- today's challenge, or yesterday's for a run that ended just after midnight
  if p_day is null or p_day < v_today - 1 or p_day > v_today then
    raise exception 'challenge expired';
  end if;

  select s.rank, s.best into v_rank, v_best
  from public.stack_harbor_submit(p_device, p_name, p_score, p_streak, p_ships, p_blocks) s;

  insert into public.stack_harbor_daily as d (day, device_id, score, best_streak, ships, achieved_at)
  values (p_day, p_device, p_score, p_streak, p_ships, now())
  on conflict (day, device_id) do update set
    best_streak = case when excluded.score > d.score then excluded.best_streak else d.best_streak end,
    ships       = case when excluded.score > d.score then excluded.ships else d.ships end,
    achieved_at = case when excluded.score > d.score then now() else d.achieved_at end,
    score       = greatest(d.score, excluded.score);

  return query
    select r.rk, r.score, v_rank, v_best
    from (
      select x.device_id, x.score, rank() over (order by x.score desc, x.achieved_at asc) as rk
      from public.stack_harbor_daily x
      where x.day = p_day and x.score > 0
    ) r
    where r.device_id = p_device;
end;
$$;

create or replace function public.stack_harbor_daily_top(p_device uuid default null, p_day date default null, p_limit integer default 50)
returns table (rank bigint, name text, score integer, best_streak integer, ships integer, is_you boolean)
language sql
stable
security definer
set search_path = public
as $$
  with ranked as (
    select d.device_id, s.name, d.score, d.best_streak, d.ships,
           rank() over (order by d.score desc, d.achieved_at asc) as rank
    from public.stack_harbor_daily d
    join public.stack_harbor_scores s on s.device_id = d.device_id
    where d.day = coalesce(p_day, (now() at time zone 'utc')::date) and d.score > 0
  )
  select r.rank, r.name, r.score, r.best_streak, r.ships, coalesce(r.device_id = p_device, false)
  from ranked r
  where r.rank <= least(greatest(coalesce(p_limit, 50), 1), 100) or r.device_id = p_device
  order by r.rank, r.name;
$$;

revoke all on function public.stack_harbor_submit_daily(uuid, text, date, integer, integer, integer, integer) from public;
revoke all on function public.stack_harbor_daily_top(uuid, date, integer) from public;
grant execute on function public.stack_harbor_submit_daily(uuid, text, date, integer, integer, integer, integer) to anon, authenticated;
grant execute on function public.stack_harbor_daily_top(uuid, date, integer) to anon, authenticated;
