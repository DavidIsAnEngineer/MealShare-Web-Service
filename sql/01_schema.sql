-- =====================================================================
-- Meal Swipe Share  -  01_schema.sql
-- =====================================================================
-- Run this ONCE in the Supabase SQL Editor (Dashboard > SQL Editor > New query).
-- It is safe to run again later; it will not delete your data.
--
-- HOW THE DATABASE IS ORGANISED
--   * Everything private lives in a schema called  mealswipe  that Supabase does
--     NOT expose to the internet (tables, internal helper functions).
--   * The website talks only to a small set of functions in the  public  schema
--     (the "API" at the bottom of this file). Friends can read a sanitised
--     state, submit/cancel requests. Anything admin-only needs a login token.
--   * Nothing is stored on the website itself, so a leaked link cannot hand
--     out admin powers or real names of people who chose to stay anonymous.
--
-- HOW TIME WORKS
--   Everything is stored in UTC. "Today" and "this week" are computed in the
--   timezone / reset time / week-start day set in the  mealswipe.config  table.
--   Availability of a category = not on cooldown AND under its daily limit AND
--   under its weekly limit. Availability of a location also needs it to be open.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 0. Extensions and schema
-- ---------------------------------------------------------------------
create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- pg_net lets the database send push notifications (ntfy). Optional: if it
-- can't be enabled here, turn it on in Dashboard > Database > Extensions.
do $$
begin
  create extension if not exists pg_net with schema extensions;
exception when others then
  raise notice 'pg_net could not be enabled (%). Enable it in Dashboard > Database > Extensions to get push notifications.', sqlerrm;
end $$;

create schema if not exists mealswipe;
revoke all on schema mealswipe from public, anon, authenticated;


-- ---------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------

-- One row of settings. Change values in Table Editor (schema: mealswipe) or
-- from the admin screen later.
create table if not exists mealswipe.config (
  id                      boolean primary key default true check (id),
  app_name                text    not null default 'MealShare',
  host_label              text    not null default 'Host',            -- how YOUR own swipes appear in the public log
  timezone                text    not null default 'America/New_York',
  week_start_dow          int     not null default 0 check (week_start_dow between 0 and 6),  -- 0=Sunday ... 6=Saturday
  reset_offset_minutes    int     not null default 1 check (reset_offset_minutes between 0 and 719), -- 1 = resets at 12:01 AM
  cooldown_seconds        int     not null default 900  check (cooldown_seconds >= 0),   -- 15 minutes
  cooldown_buffer_seconds int     not null default 30   check (cooldown_buffer_seconds >= 0), -- time to place the order
  request_expiry_minutes  int     not null default 45   check (request_expiry_minutes between 1 and 720),
  max_pending_per_person  int     not null default 2    check (max_pending_per_person >= 1),
  max_pending_total       int     not null default 25   check (max_pending_total >= 1),
  guest_swipes_total      int     not null default 7    check (guest_swipes_total >= 0),
  guest_period_start      timestamptz not null default now(),   -- guest swipes are counted from this moment (e.g. semester start)
  ntfy_topic              text,                                   -- private topic name for push notifications
  ntfy_server             text    not null default 'https://ntfy.sh',
  notify_include_details  boolean not null default true,          -- false = notifications say only "new request"
  app_url                 text,                                   -- opened when you tap a notification
  last_push_error         text                                    -- filled in if a notification could not be sent (for troubleshooting)
);
insert into mealswipe.config default values on conflict do nothing;

-- Admin password (stored as a bcrypt hash) + brute-force lockout state.
create table if not exists mealswipe.admin_auth (
  id            boolean primary key default true check (id),
  password_hash text,
  fail_count    int not null default 0,
  locked_until  timestamptz
);
insert into mealswipe.admin_auth default values on conflict do nothing;

-- Logged-in admin devices (only a hash of the token is kept).
create table if not exists mealswipe.admin_sessions (
  token_hash text primary key,
  created_at timestamptz not null,
  expires_at timestamptz not null
);

-- Swipe categories (a daily and weekly limit each). NULL limit = no limit.
create table if not exists mealswipe.categories (
  id           int generated always as identity primary key,
  slug         text not null unique,
  name         text not null,
  daily_limit  int check (daily_limit  is null or daily_limit  >= 0),
  weekly_limit int check (weekly_limit is null or weekly_limit >= 0),
  sort_order   int not null default 0,
  active       boolean not null default true
);

-- Venues. Friends request a specific location; limits come from its category.
create table if not exists mealswipe.locations (
  id             int generated always as identity primary key,
  category_id    int not null references mealswipe.categories(id) on delete cascade,
  name           text not null,
  sort_order     int not null default 0,
  active         boolean not null default true,
  accepts_mobile boolean not null default true,   -- false = hidden from friends' request form
  closed_until   timestamptz,                     -- manual "closed" override (holiday, broken fryer...)
  notes          text,
  unique (category_id, name)
);

-- Menu (JSON, see tools/menus_to_sql.py). NULL = no menu, friends type a note instead.
alter table mealswipe.locations add column if not exists menu jsonb;

-- Opening hours. dow: 0=Sunday ... 6=Saturday, times in the LOCAL timezone.
-- Several rows per day are fine (split hours). If closes <= opens the window
-- runs past midnight into the next day. Use '24:00' for "until midnight".
-- A location with NO rows here is treated as always open.
create table if not exists mealswipe.location_hours (
  id          int generated always as identity primary key,
  location_id int not null references mealswipe.locations(id) on delete cascade,
  dow         int not null check (dow between 0 and 6),
  opens       time not null,
  closes      time not null,
  check (opens <> closes)
);

-- Friends. Matched case-insensitively by name; first spelling is kept.
create table if not exists mealswipe.people (
  id           bigint generated always as identity primary key,
  name_key     text not null unique,
  display_name text not null,
  anonymous    boolean not null default false,   -- true = public sees "Someone"
  created_at   timestamptz not null default now(),
  last_seen_at timestamptz not null default now()
);

-- One row per consumed swipe. "Undo" marks a row voided instead of deleting it.
create table if not exists mealswipe.swipes (
  id                  bigint generated always as identity primary key,
  category_id         int not null references mealswipe.categories(id),
  location_id         int references mealswipe.locations(id) on delete set null,
  person_id           bigint references mealswipe.people(id),
  kind                text not null check (kind in ('request','friend_manual','host')),
  request_id          bigint,
  created_at          timestamptz not null default now(),
  counts_for_cooldown boolean not null default true,
  note                text,
  voided_at           timestamptz,
  void_reason         text
);

create table if not exists mealswipe.requests (
  id            bigint generated always as identity primary key,
  person_id     bigint not null references mealswipe.people(id),
  category_id   int not null references mealswipe.categories(id),
  location_id   int not null references mealswipe.locations(id),
  note          text,
  status        text not null default 'pending'
                check (status in ('pending','approved','denied','expired','cancelled')),
  status_reason text,
  cancel_secret uuid not null default gen_random_uuid(),   -- lets the requester cancel / check their own request
  created_at    timestamptz not null default now(),
  expires_at    timestamptz not null,
  resolved_at   timestamptz,
  swipe_id      bigint references mealswipe.swipes(id)
);

-- In-person guest swipes (separate counter, not tied to category limits).
create table if not exists mealswipe.guest_swipes (
  id         bigint generated always as identity primary key,
  guest_name text,            -- visible to admin only
  note       text,
  created_at timestamptz not null default now(),
  voided_at  timestamptz
);

alter table mealswipe.config add column if not exists site_closed boolean not null default false;   -- host's "closed" switch
alter table mealswipe.config add column if not exists closed_message text;
alter table mealswipe.config add column if not exists guest_request_hours int not null default 4
  check (guest_request_hours between 1 and 48);

-- Items or options the host marked sold out. Keyed by name, so re-importing
-- menus keeps them. An option mark applies everywhere it appears at that location.
create table if not exists mealswipe.sold_out (
  location_id int  not null references mealswipe.locations(id) on delete cascade,
  kind        text not null check (kind in ('item','option')),
  label       text not null,
  created_at  timestamptz not null default now(),
  primary key (location_id, kind, label)
);

-- One receipt screenshot per approved request, as a small data: URL.
-- Only the requester's browser (via its secret) and the host can read it.
-- Deleted automatically after 24 hours.
create table if not exists mealswipe.receipts (
  request_id bigint primary key references mealswipe.requests(id) on delete cascade,
  image      text not null check (image ~ '^data:image/(jpeg|png|webp);base64,' and length(image) <= 1500000),
  created_at timestamptz not null default now()
);

-- A friend asking to be brought along on one of the host's in-person guest swipes.
create table if not exists mealswipe.guest_requests (
  id             bigint generated always as identity primary key,
  person_id      bigint not null references mealswipe.people(id),
  note           text,
  status         text not null default 'pending'
                 check (status in ('pending','accepted','declined','expired','cancelled')),
  status_reason  text,
  cancel_secret  uuid not null default gen_random_uuid(),
  created_at     timestamptz not null default now(),
  expires_at     timestamptz not null,
  resolved_at    timestamptz,
  guest_swipe_id bigint references mealswipe.guest_swipes(id)
);

alter table mealswipe.sold_out       enable row level security;
alter table mealswipe.receipts       enable row level security;
alter table mealswipe.guest_requests enable row level security;
revoke all on mealswipe.sold_out, mealswipe.receipts, mealswipe.guest_requests from public, anon, authenticated;
revoke all on all sequences in schema mealswipe from public, anon, authenticated;

create index if not exists swipes_created_idx     on mealswipe.swipes (created_at) where voided_at is null;
create index if not exists swipes_cat_created_idx on mealswipe.swipes (category_id, created_at) where voided_at is null;
create index if not exists requests_status_idx    on mealswipe.requests (status, expires_at);
create index if not exists hours_location_idx     on mealswipe.location_hours (location_id, dow);
create index if not exists guest_created_idx      on mealswipe.guest_swipes (created_at) where voided_at is null;

-- Lock every table down: row level security on, no policies, no grants.
alter table mealswipe.config         enable row level security;
alter table mealswipe.admin_auth     enable row level security;
alter table mealswipe.admin_sessions enable row level security;
alter table mealswipe.categories     enable row level security;
alter table mealswipe.locations      enable row level security;
alter table mealswipe.location_hours enable row level security;
alter table mealswipe.people         enable row level security;
alter table mealswipe.swipes         enable row level security;
alter table mealswipe.requests       enable row level security;
alter table mealswipe.guest_swipes   enable row level security;
revoke all on all tables    in schema mealswipe from public, anon, authenticated;
revoke all on all sequences in schema mealswipe from public, anon, authenticated;


-- ---------------------------------------------------------------------
-- 2. Internal helpers (schema mealswipe - never reachable from the website)
-- ---------------------------------------------------------------------

do $$
begin
  create type mealswipe.cat_snapshot as (
    daily_used   int,
    weekly_used  int,
    daily_limit  int,
    weekly_limit int,
    cooldown_end timestamptz,
    lower_bound  timestamptz   -- earliest moment a swipe is allowed by cooldown + limits (ignores opening hours)
  );
exception when duplicate_object then null;
end $$;

-- "Now". Tests can fake the clock with: select set_config('mealswipe.fake_now', '2026-12-16 12:00-05', true);
create or replace function mealswipe.app_now()
returns timestamptz language sql volatile as $$
  select coalesce(nullif(current_setting('mealswipe.fake_now', true), '')::timestamptz, clock_timestamp())
$$;

create or replace function mealswipe.get_cfg()
returns mealswipe.config language sql stable as $$
  select * from mealswipe.config limit 1
$$;

create or replace function mealswipe.err(p_reason text, p_message text default null, p_extra jsonb default '{}'::jsonb)
returns jsonb language sql immutable as $$
  select jsonb_build_object('ok', false, 'reason', p_reason, 'message', coalesce(p_message, p_reason))
         || coalesce(p_extra, '{}'::jsonb)
$$;

create or replace function mealswipe.clean_name(p text)
returns text language sql immutable as $$
  select nullif(btrim(regexp_replace(regexp_replace(coalesce(p, ''), '[[:cntrl:]]', '', 'g'), '\s+', ' ', 'g')), '')
$$;

create or replace function mealswipe.name_key(p text)
returns text language sql immutable as $$
  select lower(mealswipe.clean_name(p))
$$;

create or replace function mealswipe.fmt_time(p_at timestamptz, cfg mealswipe.config)
returns text language sql stable as $$
  select to_char(p_at at time zone cfg.timezone, 'FMHH12:MI AM')
$$;

-- "11:00 AM" if it is today, otherwise "Mon 11:00 AM".
create or replace function mealswipe.fmt_when(p_at timestamptz, p_now timestamptz, cfg mealswipe.config)
returns text language sql stable as $$
  select case when (p_at  at time zone cfg.timezone)::date = (p_now at time zone cfg.timezone)::date
              then to_char(p_at at time zone cfg.timezone, 'FMHH12:MI AM')
              else to_char(p_at at time zone cfg.timezone, 'FMDy FMHH12:MI AM') end
$$;

-- ---- day / week boundaries (local time, shifted by reset_offset_minutes) ----
create or replace function mealswipe.logical_date(p_at timestamptz, cfg mealswipe.config)
returns date language sql stable as $$
  select ((p_at at time zone cfg.timezone) - make_interval(mins => cfg.reset_offset_minutes))::date
$$;

create or replace function mealswipe.period_start(p_date date, cfg mealswipe.config)
returns timestamptz language sql stable as $$
  select (p_date::timestamp + make_interval(mins => cfg.reset_offset_minutes)) at time zone cfg.timezone
$$;

create or replace function mealswipe.week_start_date(p_at timestamptz, cfg mealswipe.config)
returns date language sql stable as $$
  select d - ((extract(dow from d)::int - cfg.week_start_dow + 7) % 7)
  from (select mealswipe.logical_date(p_at, cfg) as d) x
$$;

create or replace function mealswipe.day_start(p_at timestamptz, cfg mealswipe.config)
returns timestamptz language sql stable as $$
  select mealswipe.period_start(mealswipe.logical_date(p_at, cfg), cfg)
$$;

create or replace function mealswipe.next_day_start(p_at timestamptz, cfg mealswipe.config)
returns timestamptz language sql stable as $$
  select mealswipe.period_start(mealswipe.logical_date(p_at, cfg) + 1, cfg)
$$;

create or replace function mealswipe.week_start(p_at timestamptz, cfg mealswipe.config)
returns timestamptz language sql stable as $$
  select mealswipe.period_start(mealswipe.week_start_date(p_at, cfg), cfg)
$$;

create or replace function mealswipe.next_week_start(p_at timestamptz, cfg mealswipe.config)
returns timestamptz language sql stable as $$
  select mealswipe.period_start(mealswipe.week_start_date(p_at, cfg) + 7, cfg)
$$;

-- ---- cooldown + limits ----
-- When the global cooldown ends (NULL = never had a swipe).
create or replace function mealswipe.cooldown_end(cfg mealswipe.config)
returns timestamptz language sql stable as $$
  select max(s.created_at) + make_interval(secs => cfg.cooldown_seconds + cfg.cooldown_buffer_seconds)
  from mealswipe.swipes s
  where s.voided_at is null and s.counts_for_cooldown
$$;

create or replace function mealswipe.category_snapshot(p_category_id int, p_now timestamptz, cfg mealswipe.config)
returns mealswipe.cat_snapshot
language plpgsql stable set search_path = mealswipe, extensions, pg_temp as $$
declare
  r      mealswipe.cat_snapshot;
  v_cat  mealswipe.categories%rowtype;
  v_ds   timestamptz := mealswipe.day_start(p_now, cfg);
  v_nds  timestamptz := mealswipe.next_day_start(p_now, cfg);
  v_ws   timestamptz := mealswipe.week_start(p_now, cfg);
  v_nws  timestamptz := mealswipe.next_week_start(p_now, cfg);
  v_daily  bigint;
  v_weekly bigint;
begin
  select * into v_cat from mealswipe.categories where id = p_category_id;
  if not found then return null; end if;

  select count(*) filter (where s.created_at >= v_ds and s.created_at < v_nds), count(*)
    into v_daily, v_weekly
  from mealswipe.swipes s
  where s.category_id = p_category_id and s.voided_at is null
    and s.created_at >= v_ws and s.created_at < v_nws;

  r.daily_used   := v_daily;
  r.weekly_used  := v_weekly;
  r.daily_limit  := v_cat.daily_limit;
  r.weekly_limit := v_cat.weekly_limit;
  r.cooldown_end := mealswipe.cooldown_end(cfg);

  -- Cooldown and exhausted limits are all "not before X" rules, so the earliest
  -- allowed moment is simply the latest of those X's.
  r.lower_bound := p_now;
  if r.cooldown_end is not null then
    r.lower_bound := greatest(r.lower_bound, r.cooldown_end);
  end if;
  if r.daily_limit is not null and r.daily_used >= r.daily_limit then
    r.lower_bound := greatest(r.lower_bound, v_nds);
  end if;
  if r.weekly_limit is not null and r.weekly_used >= r.weekly_limit then
    r.lower_bound := greatest(r.lower_bound, v_nws);
  end if;
  return r;
end $$;

-- ---- opening hours ----
create or replace function mealswipe.loc_open_at(p_location_id int, p_at timestamptz, cfg mealswipe.config)
returns boolean
language plpgsql stable set search_path = mealswipe, extensions, pg_temp as $$
declare
  v_loc   mealswipe.locations%rowtype;
  v_local timestamp;
  v_time  time;
  v_dow   int;
begin
  select * into v_loc from mealswipe.locations where id = p_location_id;
  if not found or not v_loc.active then return false; end if;
  if v_loc.closed_until is not null and p_at < v_loc.closed_until then return false; end if;
  if not exists (select 1 from mealswipe.location_hours where location_id = p_location_id) then
    return true;   -- no hours entered yet = always open
  end if;

  v_local := p_at at time zone cfg.timezone;
  v_time  := v_local::time;
  v_dow   := extract(dow from v_local)::int;

  return exists (
    select 1 from mealswipe.location_hours h
    where h.location_id = p_location_id
      and (
        -- a window that starts today
        (h.dow = v_dow and (
            (h.closes > h.opens and v_time >= h.opens and v_time < h.closes)
         or (h.closes <= h.opens and v_time >= h.opens)))
        -- an overnight window that started yesterday and is still running
        or (h.dow = (v_dow + 6) % 7 and h.closes <= h.opens and v_time < h.closes)
      )
  );
end $$;

-- First moment >= p_from when the location is open (NULL if none within 8 days).
create or replace function mealswipe.loc_next_open_at(p_location_id int, p_from timestamptz, cfg mealswipe.config)
returns timestamptz
language plpgsql stable set search_path = mealswipe, extensions, pg_temp as $$
declare
  v_t            timestamptz;
  v_closed_until timestamptz;
  v_d0           date;
begin
  if mealswipe.loc_open_at(p_location_id, p_from, cfg) then return p_from; end if;

  select closed_until into v_closed_until from mealswipe.locations where id = p_location_id;
  v_d0 := (p_from at time zone cfg.timezone)::date;

  for v_t in
    select q.t from (
      select v_closed_until as t where v_closed_until is not null
      union
      select (d::date + h.opens) at time zone cfg.timezone as t
      from generate_series(v_d0::timestamp - interval '1 day', v_d0::timestamp + interval '8 days', interval '1 day') d
      join mealswipe.location_hours h
        on h.location_id = p_location_id and h.dow = extract(dow from d)::int
    ) q
    where q.t > p_from and isfinite(q.t)
    order by q.t
  loop
    if mealswipe.loc_open_at(p_location_id, v_t, cfg) then return v_t; end if;
  end loop;
  return null;
end $$;

-- Earliest moment a swipe can actually be used at this location.
create or replace function mealswipe.loc_next_available(p_location_id int, p_now timestamptz, cfg mealswipe.config)
returns timestamptz
language plpgsql stable set search_path = mealswipe, extensions, pg_temp as $$
declare
  v_cat  int;
  v_snap mealswipe.cat_snapshot;
begin
  select l.category_id into v_cat
  from mealswipe.locations l join mealswipe.categories c on c.id = l.category_id
  where l.id = p_location_id and l.active and c.active;
  if not found then return null; end if;

  v_snap := mealswipe.category_snapshot(v_cat, p_now, cfg);
  return mealswipe.loc_next_open_at(p_location_id, v_snap.lower_bound, cfg);
end $$;

-- ---- people ----
create or replace function mealswipe.upsert_person(p_name text, p_anonymous boolean, p_now timestamptz)
returns bigint
language plpgsql set search_path = mealswipe, extensions, pg_temp as $$
declare v_id bigint;
begin
  insert into mealswipe.people (name_key, display_name, anonymous, created_at, last_seen_at)
  values (mealswipe.name_key(p_name), mealswipe.clean_name(p_name), coalesce(p_anonymous, false), p_now, p_now)
  on conflict (name_key) do update
    set last_seen_at = p_now,
        anonymous    = coalesce(p_anonymous, mealswipe.people.anonymous)
  returning id into v_id;
  return v_id;
end $$;

-- ---- request housekeeping ----
-- Expires timed-out requests AND any pending request that can no longer be
-- fulfilled inside its own expiry window. Called before every read/write.
create or replace function mealswipe.refresh_requests(p_now timestamptz)
returns void
language plpgsql set search_path = mealswipe, extensions, pg_temp as $$
declare
  cfg    mealswipe.config := mealswipe.get_cfg();
  r      record;
  v_next timestamptz;
begin
  update mealswipe.requests
     set status = 'expired', status_reason = 'timed_out', resolved_at = p_now
   where status = 'pending' and expires_at <= p_now;

  delete from mealswipe.receipts where created_at < p_now - interval '24 hours';
  update mealswipe.guest_requests
     set status = 'expired', status_reason = 'timed_out', resolved_at = p_now
   where status = 'pending' and expires_at <= p_now;

  for r in select id, location_id, expires_at from mealswipe.requests where status = 'pending' order by id loop
    v_next := mealswipe.loc_next_available(r.location_id, p_now, cfg);
    if v_next is null or v_next > r.expires_at then
      update mealswipe.requests
         set status = 'expired', status_reason = 'no_longer_possible', resolved_at = p_now
       where id = r.id and status = 'pending';
    end if;
  end loop;
end $$;

-- ---- admin login / sessions ----
create or replace function mealswipe.is_admin(p_token text)
returns boolean language sql volatile as $$
  select exists (
    select 1 from mealswipe.admin_sessions
    where token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex')
      and expires_at > mealswipe.app_now()
  )
$$;

-- Run once from the SQL Editor (see 03_set_admin_password.sql). Not reachable from the website.
create or replace function mealswipe.set_admin_password(p_new text)
returns void
language plpgsql set search_path = mealswipe, extensions, pg_temp as $$
begin
  if p_new is null or char_length(p_new) < 8 then
    raise exception 'Admin password must be at least 8 characters.';
  end if;
  update mealswipe.admin_auth
     set password_hash = extensions.crypt(p_new, extensions.gen_salt('bf', 10)),
         fail_count = 0, locked_until = null
   where id;
  delete from mealswipe.admin_sessions where true;   -- log out every device
end $$;

-- ---- push notifications (ntfy.sh via pg_net). Never blocks a request if it fails. ----
create or replace function mealswipe.send_push(p_title text, p_message text, p_priority int default 4)
returns void
language plpgsql set search_path = mealswipe, extensions, pg_temp as $$
declare
  cfg    mealswipe.config := mealswipe.get_cfg();
  v_body jsonb;
begin
  if cfg.ntfy_topic is null or cfg.ntfy_topic = '' then return; end if;
  v_body := jsonb_build_object(
    'topic', cfg.ntfy_topic, 'title', p_title, 'message', p_message,
    'priority', p_priority, 'tags', jsonb_build_array('fork_and_knife'));
  if cfg.app_url is not null and cfg.app_url <> '' then
    v_body := v_body || jsonb_build_object('click', cfg.app_url);
  end if;
  begin
    perform net.http_post(url := rtrim(cfg.ntfy_server, '/'), body := v_body);
    update mealswipe.config set last_push_error = null where last_push_error is not null;
  exception when others then
    update mealswipe.config set last_push_error = left(sqlerrm, 300) where id;
  end;
end $$;


-- ---------------------------------------------------------------------
-- 3. The state builder: everything the website displays, as one JSON blob
-- ---------------------------------------------------------------------
-- p_admin = false -> what friends see (anonymous people masked, no notes/ids).
-- p_admin = true  -> real names, notes, ids, voided rows.
create or replace function mealswipe.build_state(p_now timestamptz, p_admin boolean)
returns jsonb
language plpgsql stable set search_path = mealswipe, extensions, pg_temp as $$
declare
  cfg          mealswipe.config := mealswipe.get_cfg();
  v_day_start  timestamptz := mealswipe.day_start(p_now, cfg);
  v_next_day   timestamptz := mealswipe.next_day_start(p_now, cfg);
  v_week_start timestamptz := mealswipe.week_start(p_now, cfg);
  v_next_week  timestamptz := mealswipe.next_week_start(p_now, cfg);
  v_cd_end     timestamptz := mealswipe.cooldown_end(cfg);
  v_window     timestamptz := p_now + make_interval(mins => cfg.request_expiry_minutes);
  v_cats       jsonb := '[]'::jsonb;
  v_locs       jsonb;
  v_pending    jsonb;
  v_log        jsonb;
  v_guest_used int;
  v_cat        mealswipe.categories%rowtype;
  v_loc        mealswipe.locations%rowtype;
  v_snap       mealswipe.cat_snapshot;
  v_open       boolean;
  v_any_open   boolean;
  v_loc_next   timestamptz;
  v_cat_next   timestamptz;
  v_loc_status text;
  v_cat_status text;
  v_cooling    boolean := v_cd_end is not null and v_cd_end > p_now;
begin
  for v_cat in select * from mealswipe.categories where active order by sort_order, id loop
    v_snap     := mealswipe.category_snapshot(v_cat.id, p_now, cfg);
    v_locs     := '[]'::jsonb;
    v_cat_next := null;
    v_any_open := false;

    for v_loc in
      select * from mealswipe.locations l
      where l.category_id = v_cat.id and l.active and (p_admin or l.accepts_mobile)
      order by l.sort_order, l.name
    loop
      v_open     := mealswipe.loc_open_at(v_loc.id, p_now, cfg);
      v_loc_next := mealswipe.loc_next_open_at(v_loc.id, v_snap.lower_bound, cfg);
      v_any_open := v_any_open or v_open;
      v_loc_status := case
        when not v_open then 'closed'
        when v_snap.weekly_limit is not null and v_snap.weekly_used >= v_snap.weekly_limit then 'weekly_limit'
        when v_snap.daily_limit  is not null and v_snap.daily_used  >= v_snap.daily_limit  then 'daily_limit'
        when v_cooling then 'cooldown'
        else 'available' end;
      if v_loc.accepts_mobile and v_loc_next is not null and (v_cat_next is null or v_loc_next < v_cat_next) then
        v_cat_next := v_loc_next;
      end if;
      v_locs := v_locs || jsonb_build_object(
        'id', v_loc.id, 'name', v_loc.name, 'status', v_loc_status, 'open_now', v_open,
        'next_available_at', v_loc_next,
        'requestable', v_loc.accepts_mobile and v_loc_next is not null and v_loc_next <= v_window,
        'accepts_mobile', v_loc.accepts_mobile);
    end loop;

    v_cat_status := case
      when v_snap.weekly_limit is not null and v_snap.weekly_used >= v_snap.weekly_limit then 'weekly_limit'
      when v_snap.daily_limit  is not null and v_snap.daily_used  >= v_snap.daily_limit  then 'daily_limit'
      when v_cooling then 'cooldown'
      when not v_any_open then 'closed'
      else 'available' end;

    v_cats := v_cats || jsonb_build_object(
      'id', v_cat.id, 'name', v_cat.name, 'status', v_cat_status,
      'daily_limit', v_snap.daily_limit, 'weekly_limit', v_snap.weekly_limit,
      'daily_used', v_snap.daily_used, 'weekly_used', v_snap.weekly_used,
      'daily_remaining',  case when v_snap.daily_limit  is null then null else greatest(v_snap.daily_limit  - v_snap.daily_used, 0) end,
      'weekly_remaining', case when v_snap.weekly_limit is null then null else greatest(v_snap.weekly_limit - v_snap.weekly_used, 0) end,
      'next_available_at', case when v_cat_status = 'available' then p_now else v_cat_next end,
      'locations', v_locs);
  end loop;

  -- pending queue (friends see it too, with anonymous people masked)
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
           'id', r.id, 'category', ca.name, 'location', l.name,
           'person', case when p_admin or not p.anonymous then p.display_name else 'Someone' end,
           'created_at', r.created_at, 'expires_at', r.expires_at,
           'can_approve_at', mealswipe.loc_next_available(r.location_id, p_now, cfg),
           'note', case when p_admin then r.note end,
           'anonymous', case when p_admin then p.anonymous end
         )) order by r.created_at), '[]'::jsonb)
    into v_pending
  from mealswipe.requests r
  join mealswipe.people p      on p.id  = r.person_id
  join mealswipe.categories ca on ca.id = r.category_id
  join mealswipe.locations l   on l.id  = r.location_id
  where r.status = 'pending' and r.expires_at > p_now;

  -- activity log for the current week, newest first (swipes + guest swipes)
  select coalesce(jsonb_agg(jsonb_strip_nulls(e.entry) order by e.at desc), '[]'::jsonb)
    into v_log
  from (
    select s.created_at as at, jsonb_build_object(
             'at', s.created_at, 'type', 'swipe', 'kind', s.kind,
             'category', ca.name, 'location', l.name,
             'person', case when s.kind = 'host' then cfg.host_label
                            when p.id is null then 'Someone'
                            when p.anonymous and not p_admin then 'Someone'
                            else p.display_name end,
             'id',     case when p_admin then s.id end,
             'voided', case when p_admin and s.voided_at is not null then true end,
             'note',   case when p_admin then s.note end) as entry
    from mealswipe.swipes s
    join mealswipe.categories ca on ca.id = s.category_id
    left join mealswipe.locations l on l.id = s.location_id
    left join mealswipe.people p    on p.id = s.person_id
    where s.created_at >= v_week_start and (p_admin or s.voided_at is null)
    union all
    select g.created_at, jsonb_build_object(
             'at', g.created_at, 'type', 'guest', 'kind', 'guest',
             'category', 'Guest swipe', 'location', 'Dining commons', 'person', cfg.host_label,
             'id',         case when p_admin then g.id end,
             'guest_name', case when p_admin then g.guest_name end,
             'voided',     case when p_admin and g.voided_at is not null then true end,
             'note',       case when p_admin then g.note end)
    from mealswipe.guest_swipes g
    where g.created_at >= v_week_start and (p_admin or g.voided_at is null)
    order by 1 desc
    limit 300
  ) e;

  select count(*) into v_guest_used
  from mealswipe.guest_swipes where voided_at is null and created_at >= cfg.guest_period_start;

  return jsonb_build_object(
    'ok', true,
    'server_time', p_now,
    'app_name', cfg.app_name,
    'host_label', cfg.host_label,
    'timezone', cfg.timezone,
    'request_window_minutes', cfg.request_expiry_minutes,
    'site_closed', cfg.site_closed,
    'closed_message', coalesce(cfg.closed_message, 'Sorry, not taking orders right now. Check back later!'),
    'cooldown', jsonb_build_object(
        'active', v_cooling,
        'ends_at', case when v_cooling then v_cd_end end),
    'periods', jsonb_build_object(
        'day_start', v_day_start, 'day_end', v_next_day,
        'week_start', v_week_start, 'week_end', v_next_week),
    'categories', v_cats,
    'pending', v_pending,
    'log', v_log,
    'guest', jsonb_build_object(
        'total', cfg.guest_swipes_total, 'used', v_guest_used,
        'remaining', greatest(cfg.guest_swipes_total - v_guest_used, 0))
  );
end $$;


-- ---------------------------------------------------------------------
-- 4. PUBLIC API  (functions in schema public; callable from the website)
-- ---------------------------------------------------------------------
-- Lock number used to serialise anything that writes, so two simultaneous
-- approvals can never both squeeze through one cooldown.

-- 4a. Friend-facing ----------------------------------------------------

-- Everything the public page displays. Poll this every 5-10 seconds.
create or replace function public.get_public_state()
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_now timestamptz := mealswipe.app_now();
begin
  if pg_try_advisory_xact_lock(7461001) then
    perform mealswipe.refresh_requests(v_now);
  end if;
  return mealswipe.build_state(v_now, false);
end $$;

-- All menus, keyed by location id. The website loads this once (it is large, so it is
-- not part of the 5-second refresh).
create or replace function public.get_menus()
returns jsonb
language sql stable security definer set search_path = mealswipe, extensions, pg_temp as $$
  select coalesce(jsonb_object_agg(l.id::text, l.menu || jsonb_build_object('sold_out', jsonb_build_object(
           'items',   coalesce((select jsonb_agg(s.label) from mealswipe.sold_out s where s.location_id = l.id and s.kind = 'item'), '[]'::jsonb),
           'options', coalesce((select jsonb_agg(s.label) from mealswipe.sold_out s where s.location_id = l.id and s.kind = 'option'), '[]'::jsonb)))),
         '{}'::jsonb)
  from mealswipe.locations l where l.menu is not null and l.active and l.accepts_mobile
$$;

-- Submit a request. Accepted if the location can be used at some point inside
-- the request window (e.g. cooldown ends in 10 min, or midnight reset in 20 min).
create or replace function public.submit_request(
  p_name text, p_location_id int, p_anonymous boolean default null, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare
  cfg      mealswipe.config := mealswipe.get_cfg();
  v_now    timestamptz;
  v_name   text := mealswipe.clean_name(p_name);
  v_note   text := left(mealswipe.clean_name(p_note), 600);
  v_loc    mealswipe.locations%rowtype;
  v_cat    mealswipe.categories%rowtype;
  v_snap   mealswipe.cat_snapshot;
  v_next   timestamptz;
  v_expires timestamptz;
  v_person bigint;
  v_req    mealswipe.requests%rowtype;
  v_pending_person int;
  v_msg    text;
begin
  perform pg_advisory_xact_lock(7461001);
  v_now := mealswipe.app_now();
  perform mealswipe.refresh_requests(v_now);

  if cfg.site_closed then
    return mealswipe.err('site_closed', coalesce(cfg.closed_message, 'Sorry, not taking orders right now. Check back later!'));
  end if;
  if v_name is null or char_length(v_name) > 30 then
    return mealswipe.err('bad_name', 'Please enter a name (up to 30 characters).');
  end if;

  select * into v_loc from mealswipe.locations where id = p_location_id and active and accepts_mobile;
  if not found then
    return mealswipe.err('location_unavailable', 'That location can''t be requested right now.');
  end if;
  select * into v_cat from mealswipe.categories where id = v_loc.category_id and active;
  if not found then
    return mealswipe.err('location_unavailable', 'That location can''t be requested right now.');
  end if;

  if (select count(*) from mealswipe.requests where status = 'pending') >= cfg.max_pending_total then
    return mealswipe.err('queue_full', 'Too many requests are waiting right now. Try again in a bit.');
  end if;
  select count(*) into v_pending_person
  from mealswipe.requests r join mealswipe.people p on p.id = r.person_id
  where r.status = 'pending' and p.name_key = mealswipe.name_key(v_name);
  if v_pending_person >= cfg.max_pending_per_person then
    return mealswipe.err('too_many_pending',
      'You already have ' || v_pending_person || ' pending request(s). Wait for those or cancel one.');
  end if;

  v_snap    := mealswipe.category_snapshot(v_cat.id, v_now, cfg);
  v_expires := v_now + make_interval(mins => cfg.request_expiry_minutes);
  v_next    := mealswipe.loc_next_open_at(v_loc.id, v_snap.lower_bound, cfg);

  if v_next is null or v_next > v_expires then
    if v_snap.weekly_limit is not null and v_snap.weekly_used >= v_snap.weekly_limit
       and mealswipe.next_week_start(v_now, cfg) > v_expires then
      return mealswipe.err('weekly_limit', 'No ' || v_cat.name || ' swipes left this week.',
                           jsonb_build_object('next_available_at', v_next));
    elsif v_snap.daily_limit is not null and v_snap.daily_used >= v_snap.daily_limit
       and mealswipe.next_day_start(v_now, cfg) > v_expires then
      return mealswipe.err('daily_limit', 'No ' || v_cat.name || ' swipes left today.',
                           jsonb_build_object('next_available_at', v_next));
    elsif v_snap.cooldown_end is not null and v_snap.cooldown_end > v_expires then
      return mealswipe.err('cooldown', 'Cooldown is too long to queue this right now.',
                           jsonb_build_object('next_available_at', v_next));
    else
      v_msg := v_loc.name || ' is closed'
               || case when v_next is not null then ' (next open ' || mealswipe.fmt_when(v_next, v_now, cfg) || ')' else '' end || '.';
      return mealswipe.err('closed', v_msg, jsonb_build_object('next_available_at', v_next));
    end if;
  end if;

  v_person := mealswipe.upsert_person(v_name, p_anonymous, v_now);
  insert into mealswipe.requests (person_id, category_id, location_id, note, created_at, expires_at)
  values (v_person, v_cat.id, v_loc.id, v_note, v_now, v_expires)
  returning * into v_req;

  if cfg.notify_include_details then
    perform mealswipe.send_push('Swipe request',
      v_name || ' wants ' || v_loc.name || ' (' || v_cat.name || ')'
      || case when v_next > v_now + interval '10 seconds'
              then ' - can approve at ' || mealswipe.fmt_when(v_next, v_now, cfg) else '' end
      || coalesce(E'\n' || v_note, ''));
  else
    perform mealswipe.send_push('Swipe request', 'You have a new request.');
  end if;

  return jsonb_build_object('ok', true, 'request_id', v_req.id, 'cancel_secret', v_req.cancel_secret,
                            'status', 'pending', 'expires_at', v_expires, 'can_approve_at', v_next);
end $$;

-- Lets a requester check on their own request (id + secret come from submit_request).
create or replace function public.request_status(p_request_id bigint, p_secret uuid)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare
  cfg      mealswipe.config := mealswipe.get_cfg();
  v_now    timestamptz := mealswipe.app_now();
  v_req    mealswipe.requests%rowtype;
  v_status text;
  v_reason text;
begin
  select * into v_req from mealswipe.requests where id = p_request_id and cancel_secret = p_secret;
  if not found then return mealswipe.err('not_found', 'Request not found.'); end if;
  v_status := v_req.status;
  v_reason := v_req.status_reason;
  if v_status = 'pending' and v_req.expires_at <= v_now then
    v_status := 'expired'; v_reason := 'timed_out';
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'ok', true, 'status', v_status, 'status_reason', v_reason, 'expires_at', v_req.expires_at,
    'has_receipt', exists (select 1 from mealswipe.receipts where request_id = v_req.id),
    'can_approve_at', case when v_status = 'pending'
                           then mealswipe.loc_next_available(v_req.location_id, v_now, cfg) end));
end $$;

create or replace function public.cancel_request(p_request_id bigint, p_secret uuid)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_updated int;
begin
  perform pg_advisory_xact_lock(7461001);
  update mealswipe.requests
     set status = 'cancelled', status_reason = 'cancelled_by_requester', resolved_at = mealswipe.app_now()
   where id = p_request_id and cancel_secret = p_secret and status = 'pending';
  get diagnostics v_updated = row_count;
  if v_updated = 0 then return mealswipe.err('not_pending', 'That request is no longer pending.'); end if;
  return jsonb_build_object('ok', true);
end $$;


-- 4b. Admin login ------------------------------------------------------

-- Returns a token to keep in the browser. 5 wrong passwords in a row lock
-- logins for 10 minutes.
create or replace function public.admin_login(p_password text)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare
  v_now   timestamptz := mealswipe.app_now();
  v_auth  mealswipe.admin_auth%rowtype;
  v_token text;
begin
  select * into v_auth from mealswipe.admin_auth for update;
  if v_auth.password_hash is null then
    return mealswipe.err('not_configured', 'No admin password has been set yet (run 03_set_admin_password.sql).');
  end if;
  if v_auth.locked_until is not null and v_auth.locked_until > v_now then
    return mealswipe.err('locked', 'Too many wrong passwords. Try again in a few minutes.',
                         jsonb_build_object('retry_after_seconds', ceil(extract(epoch from v_auth.locked_until - v_now))::int));
  end if;

  if p_password is not null and extensions.crypt(p_password, v_auth.password_hash) = v_auth.password_hash then
    v_token := encode(extensions.gen_random_bytes(32), 'hex');
    delete from mealswipe.admin_sessions where expires_at <= v_now;
    insert into mealswipe.admin_sessions (token_hash, created_at, expires_at)
    values (encode(extensions.digest(v_token, 'sha256'), 'hex'), v_now, v_now + interval '60 days');
    update mealswipe.admin_auth set fail_count = 0, locked_until = null where id;
    return jsonb_build_object('ok', true, 'token', v_token, 'expires_at', v_now + interval '60 days');
  end if;

  if v_auth.fail_count + 1 >= 5 then
    update mealswipe.admin_auth set fail_count = 0, locked_until = v_now + interval '10 minutes' where id;
  else
    update mealswipe.admin_auth set fail_count = fail_count + 1 where id;
  end if;
  return mealswipe.err('bad_password', 'Wrong password.');
end $$;

create or replace function public.admin_logout(p_token text)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
begin
  delete from mealswipe.admin_sessions
  where token_hash = encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex');
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_change_password(p_token text, p_old text, p_new text)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_hash text;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  select password_hash into v_hash from mealswipe.admin_auth;
  if p_old is null or extensions.crypt(p_old, v_hash) <> v_hash then
    return mealswipe.err('bad_password', 'Current password is wrong.');
  end if;
  if p_new is null or char_length(p_new) < 8 then
    return mealswipe.err('weak_password', 'New password must be at least 8 characters.');
  end if;
  update mealswipe.admin_auth set password_hash = extensions.crypt(p_new, extensions.gen_salt('bf', 10)) where id;
  delete from mealswipe.admin_sessions
  where token_hash <> encode(extensions.digest(p_token, 'sha256'), 'hex');   -- log out other devices
  return jsonb_build_object('ok', true);
end $$;


-- 4c. Admin actions ----------------------------------------------------

-- Public state + real names, notes, ids, voided rows, config, people, locations.
create or replace function public.admin_get_state(p_token text)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare
  v_now timestamptz := mealswipe.app_now();
  v_state jsonb;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  if pg_try_advisory_xact_lock(7461001) then
    perform mealswipe.refresh_requests(v_now);
  end if;
  v_state := mealswipe.build_state(v_now, true);
  return v_state || jsonb_build_object('admin', jsonb_build_object(
    'config', to_jsonb(mealswipe.get_cfg()),
    'people', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', display_name, 'anonymous', anonymous)
                                         order by display_name) from mealswipe.people), '[]'::jsonb),
    'locations', coalesce((select jsonb_agg(jsonb_build_object(
                    'id', l.id, 'name', l.name, 'category_id', l.category_id, 'active', l.active,
                    'accepts_mobile', l.accepts_mobile, 'closed_until', l.closed_until)
                    order by l.category_id, l.sort_order, l.name) from mealswipe.locations l), '[]'::jsonb),
    'recent_orders', coalesce((select jsonb_agg(jsonb_build_object(
                    'id', r.id, 'person', p.display_name, 'location', l.name, 'approved_at', r.resolved_at,
                    'has_receipt', exists (select 1 from mealswipe.receipts x where x.request_id = r.id))
                    order by r.resolved_at desc)
                  from mealswipe.requests r join mealswipe.people p on p.id = r.person_id join mealswipe.locations l on l.id = r.location_id
                  where r.status = 'approved' and r.resolved_at > v_now - interval '3 hours'), '[]'::jsonb),
    'guest_requests', coalesce((select jsonb_agg(jsonb_build_object(
                    'id', g.id, 'person', p.display_name, 'note', g.note, 'created_at', g.created_at, 'expires_at', g.expires_at)
                    order by g.created_at)
                  from mealswipe.guest_requests g join mealswipe.people p on p.id = g.person_id
                  where g.status = 'pending'), '[]'::jsonb),
    'sold_out', coalesce((select jsonb_agg(jsonb_build_object('location_id', location_id, 'kind', kind, 'label', label))
                  from mealswipe.sold_out), '[]'::jsonb)));
end $$;

-- Approve = the swipe happens now. Starts the cooldown, then cuts any other
-- pending request that can no longer be fulfilled.
-- p_force = true approves even if limits/cooldown/hours say no (reality wins).
create or replace function public.admin_approve_request(p_token text, p_request_id bigint, p_force boolean default false)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare
  cfg     mealswipe.config := mealswipe.get_cfg();
  v_now   timestamptz;
  v_req   mealswipe.requests%rowtype;
  v_next  timestamptz;
  v_swipe bigint;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  perform pg_advisory_xact_lock(7461001);
  v_now := mealswipe.app_now();

  select * into v_req from mealswipe.requests where id = p_request_id for update;
  if not found then return mealswipe.err('not_found', 'Request not found.'); end if;
  if v_req.status <> 'pending' then
    return mealswipe.err('not_pending', 'That request is already ' || v_req.status || '.');
  end if;
  if v_req.expires_at <= v_now and not coalesce(p_force, false) then
    update mealswipe.requests set status = 'expired', status_reason = 'timed_out', resolved_at = v_now where id = v_req.id;
    return mealswipe.err('expired', 'That request has expired.');
  end if;

  v_next := mealswipe.loc_next_available(v_req.location_id, v_now, cfg);
  if not coalesce(p_force, false) and (v_next is null or v_next > v_now) then
    return mealswipe.err('not_available_yet', 'Not available yet.', jsonb_build_object('can_approve_at', v_next));
  end if;

  insert into mealswipe.swipes (category_id, location_id, person_id, kind, request_id, created_at)
  values (v_req.category_id, v_req.location_id, v_req.person_id, 'request', v_req.id, v_now)
  returning id into v_swipe;

  update mealswipe.requests
     set status = 'approved', resolved_at = v_now, swipe_id = v_swipe
   where id = v_req.id;

  perform mealswipe.refresh_requests(v_now);

  return jsonb_build_object('ok', true, 'swipe_id', v_swipe,
                            'cooldown_ends_at', mealswipe.cooldown_end(cfg));
end $$;

create or replace function public.admin_deny_request(p_token text, p_request_id bigint, p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_updated int;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  perform pg_advisory_xact_lock(7461001);
  update mealswipe.requests
     set status = 'denied', status_reason = left(p_reason, 200), resolved_at = mealswipe.app_now()
   where id = p_request_id and status = 'pending';
  get diagnostics v_updated = row_count;
  if v_updated = 0 then return mealswipe.err('not_pending', 'That request is no longer pending.'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- Log a swipe by hand: your own (leave p_person_name empty) or a friend's.
-- No limit checks: this records what really happened. Backdating is allowed;
-- p_affects_cooldown = false keeps a correction from restarting the cooldown.
create or replace function public.admin_log_swipe(
  p_token text, p_category_id int default null, p_location_id int default null,
  p_person_name text default null, p_when timestamptz default null,
  p_note text default null, p_affects_cooldown boolean default true)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare
  v_now    timestamptz;
  v_cat    int := p_category_id;
  v_person bigint;
  v_kind   text;
  v_id     bigint;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  perform pg_advisory_xact_lock(7461001);
  v_now := mealswipe.app_now();

  if p_location_id is not null then
    select category_id into v_cat from mealswipe.locations where id = p_location_id;
    if not found then return mealswipe.err('location_unavailable', 'Unknown location.'); end if;
  end if;
  if v_cat is null or not exists (select 1 from mealswipe.categories where id = v_cat) then
    return mealswipe.err('bad_category', 'Pick a category or a location.');
  end if;

  if mealswipe.clean_name(p_person_name) is null then
    v_kind := 'host';
  else
    v_kind := 'friend_manual';
    v_person := mealswipe.upsert_person(p_person_name, null, v_now);
  end if;

  insert into mealswipe.swipes (category_id, location_id, person_id, kind, created_at, counts_for_cooldown, note)
  values (v_cat, p_location_id, v_person, v_kind, least(coalesce(p_when, v_now), v_now),
          coalesce(p_affects_cooldown, true), left(p_note, 200))
  returning id into v_id;

  perform mealswipe.refresh_requests(v_now);
  return jsonb_build_object('ok', true, 'swipe_id', v_id);
end $$;

-- Undo a swipe (or restore one you undid by mistake).
create or replace function public.admin_void_swipe(p_token text, p_swipe_id bigint, p_reason text default null, p_restore boolean default false)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_updated int; v_now timestamptz;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  perform pg_advisory_xact_lock(7461001);
  v_now := mealswipe.app_now();
  update mealswipe.swipes
     set voided_at   = case when coalesce(p_restore, false) then null else v_now end,
         void_reason = case when coalesce(p_restore, false) then null else left(p_reason, 200) end
   where id = p_swipe_id;
  get diagnostics v_updated = row_count;
  if v_updated = 0 then return mealswipe.err('not_found', 'Swipe not found.'); end if;
  perform mealswipe.refresh_requests(v_now);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_log_guest_swipe(p_token text, p_guest_name text default null, p_note text default null, p_when timestamptz default null)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_now timestamptz; v_id bigint;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  v_now := mealswipe.app_now();
  insert into mealswipe.guest_swipes (guest_name, note, created_at)
  values (left(mealswipe.clean_name(p_guest_name), 60), left(p_note, 200), least(coalesce(p_when, v_now), v_now))
  returning id into v_id;
  return jsonb_build_object('ok', true, 'guest_swipe_id', v_id);
end $$;

create or replace function public.admin_void_guest_swipe(p_token text, p_id bigint, p_restore boolean default false)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_updated int;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  update mealswipe.guest_swipes
     set voided_at = case when coalesce(p_restore, false) then null else mealswipe.app_now() end
   where id = p_id;
  get diagnostics v_updated = row_count;
  if v_updated = 0 then return mealswipe.err('not_found', 'Guest swipe not found.'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- Mark a location closed until a time (NULL = clear the override).
create or replace function public.admin_set_location_closed(p_token text, p_location_id int, p_until timestamptz default null)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_updated int; v_now timestamptz;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  perform pg_advisory_xact_lock(7461001);
  v_now := mealswipe.app_now();
  update mealswipe.locations set closed_until = p_until where id = p_location_id;
  get diagnostics v_updated = row_count;
  if v_updated = 0 then return mealswipe.err('not_found', 'Location not found.'); end if;
  perform mealswipe.refresh_requests(v_now);
  return jsonb_build_object('ok', true);
end $$;

-- Change settings. Pass only the keys you want to change, e.g.
--   {"cooldown_seconds": 600, "request_expiry_minutes": 30}
create or replace function public.admin_update_config(p_token text, p_changes jsonb)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  perform pg_advisory_xact_lock(7461001);
  begin
    if p_changes ? 'timezone' then
      perform now() at time zone (p_changes->>'timezone');   -- raises if the timezone name is invalid
    end if;
    update mealswipe.config set
      app_name                = coalesce(nullif(p_changes->>'app_name', ''), app_name),
      host_label              = coalesce(nullif(p_changes->>'host_label', ''), host_label),
      timezone                = coalesce(p_changes->>'timezone', timezone),
      week_start_dow          = coalesce((p_changes->>'week_start_dow')::int, week_start_dow),
      reset_offset_minutes    = coalesce((p_changes->>'reset_offset_minutes')::int, reset_offset_minutes),
      cooldown_seconds        = coalesce((p_changes->>'cooldown_seconds')::int, cooldown_seconds),
      cooldown_buffer_seconds = coalesce((p_changes->>'cooldown_buffer_seconds')::int, cooldown_buffer_seconds),
      request_expiry_minutes  = coalesce((p_changes->>'request_expiry_minutes')::int, request_expiry_minutes),
      max_pending_per_person  = coalesce((p_changes->>'max_pending_per_person')::int, max_pending_per_person),
      max_pending_total       = coalesce((p_changes->>'max_pending_total')::int, max_pending_total),
      guest_swipes_total      = coalesce((p_changes->>'guest_swipes_total')::int, guest_swipes_total),
      guest_period_start      = coalesce((p_changes->>'guest_period_start')::timestamptz, guest_period_start),
      notify_include_details  = coalesce((p_changes->>'notify_include_details')::boolean, notify_include_details),
      site_closed             = coalesce((p_changes->>'site_closed')::boolean, site_closed),
      closed_message = case when p_changes ? 'closed_message' then nullif(btrim(p_changes->>'closed_message'), '') else closed_message end,
      ntfy_server             = coalesce(nullif(p_changes->>'ntfy_server', ''), ntfy_server),
      ntfy_topic = case when p_changes ? 'ntfy_topic' then nullif(p_changes->>'ntfy_topic', '') else ntfy_topic end,
      app_url    = case when p_changes ? 'app_url'    then nullif(p_changes->>'app_url', '')    else app_url end
    where id;
  exception when others then
    return mealswipe.err('invalid', 'Could not save settings: ' || sqlerrm);
  end;
  perform mealswipe.refresh_requests(mealswipe.app_now());
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_test_notification(p_token text)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  perform mealswipe.send_push('Test notification', 'Push notifications are working.');
  return jsonb_build_object('ok', true,
    'topic_configured', (select ntfy_topic is not null and ntfy_topic <> '' from mealswipe.config),
    'last_error',       (select last_push_error from mealswipe.config));
end $$;



-- ---------------------------------------------------------------------
-- 4d. Sold-out marks, order receipts, guest swipe requests
-- ---------------------------------------------------------------------
create or replace function mealswipe.guest_remaining(cfg mealswipe.config)
returns int language sql stable as $$
  select greatest(cfg.guest_swipes_total - count(*)::int, 0)
  from mealswipe.guest_swipes where voided_at is null and created_at >= cfg.guest_period_start
$$;

-- ---- friend-facing ----
create or replace function public.get_receipt(p_request_id bigint, p_secret uuid)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_img text;
begin
  select x.image into v_img
  from mealswipe.requests r join mealswipe.receipts x on x.request_id = r.id
  where r.id = p_request_id and r.cancel_secret = p_secret;
  if v_img is null then return mealswipe.err('not_found', 'No receipt yet.'); end if;
  return jsonb_build_object('ok', true, 'image', v_img);
end $$;

create or replace function public.submit_guest_request(p_name text, p_anonymous boolean default null, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare
  cfg     mealswipe.config := mealswipe.get_cfg();
  v_now   timestamptz;
  v_name  text := mealswipe.clean_name(p_name);
  v_note  text := left(mealswipe.clean_name(p_note), 140);
  v_person bigint;
  v_g     mealswipe.guest_requests%rowtype;
begin
  perform pg_advisory_xact_lock(7461001);
  v_now := mealswipe.app_now();
  perform mealswipe.refresh_requests(v_now);
  if cfg.site_closed then
    return mealswipe.err('site_closed', coalesce(cfg.closed_message, 'Sorry, not taking orders right now. Check back later!'));
  end if;
  if v_name is null or char_length(v_name) > 30 then
    return mealswipe.err('bad_name', 'Please enter a name (up to 30 characters).');
  end if;
  if mealswipe.guest_remaining(cfg) <= 0 then
    return mealswipe.err('no_guest_swipes', 'No guest swipes left this semester.');
  end if;
  if exists (select 1 from mealswipe.guest_requests g join mealswipe.people p on p.id = g.person_id
             where g.status = 'pending' and p.name_key = mealswipe.name_key(v_name)) then
    return mealswipe.err('too_many_pending', 'You already have a guest swipe request waiting.');
  end if;
  if (select count(*) from mealswipe.guest_requests where status = 'pending') >= cfg.max_pending_total then
    return mealswipe.err('queue_full', 'Too many requests are waiting right now. Try again in a bit.');
  end if;

  v_person := mealswipe.upsert_person(v_name, p_anonymous, v_now);
  insert into mealswipe.guest_requests (person_id, note, created_at, expires_at)
  values (v_person, v_note, v_now, v_now + make_interval(hours => cfg.guest_request_hours))
  returning * into v_g;

  perform mealswipe.send_push('Guest swipe request',
    case when cfg.notify_include_details
         then v_name || ' wants to join you at the dining commons' || coalesce(E'\n' || v_note, '')
         else 'You have a new guest swipe request.' end);
  return jsonb_build_object('ok', true, 'request_id', v_g.id, 'cancel_secret', v_g.cancel_secret,
                            'status', 'pending', 'expires_at', v_g.expires_at);
end $$;

create or replace function public.guest_request_status(p_request_id bigint, p_secret uuid)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_g mealswipe.guest_requests%rowtype; v_status text;
begin
  select * into v_g from mealswipe.guest_requests where id = p_request_id and cancel_secret = p_secret;
  if not found then return mealswipe.err('not_found', 'Request not found.'); end if;
  v_status := case when v_g.status = 'pending' and v_g.expires_at <= mealswipe.app_now() then 'expired' else v_g.status end;
  return jsonb_strip_nulls(jsonb_build_object('ok', true, 'status', v_status, 'status_reason', v_g.status_reason,
                                              'expires_at', v_g.expires_at));
end $$;

create or replace function public.cancel_guest_request(p_request_id bigint, p_secret uuid)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_updated int;
begin
  update mealswipe.guest_requests
     set status = 'cancelled', status_reason = 'cancelled_by_requester', resolved_at = mealswipe.app_now()
   where id = p_request_id and cancel_secret = p_secret and status = 'pending';
  get diagnostics v_updated = row_count;
  if v_updated = 0 then return mealswipe.err('not_pending', 'That request is no longer pending.'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---- host-facing ----
create or replace function public.admin_attach_receipt(p_token text, p_request_id bigint, p_image text)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_status text;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  select status into v_status from mealswipe.requests where id = p_request_id;
  if v_status is null then return mealswipe.err('not_found', 'Request not found.'); end if;
  if v_status <> 'approved' then return mealswipe.err('not_approved', 'Approve the request before attaching a receipt.'); end if;
  if p_image is null or p_image !~ '^data:image/(jpeg|png|webp);base64,' then
    return mealswipe.err('bad_image', 'That file is not a supported image.');
  end if;
  if length(p_image) > 1500000 then return mealswipe.err('too_big', 'That image is too large.'); end if;
  insert into mealswipe.receipts (request_id, image, created_at) values (p_request_id, p_image, mealswipe.app_now())
  on conflict (request_id) do update set image = excluded.image, created_at = excluded.created_at;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_get_receipt(p_token text, p_request_id bigint)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare v_img text;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  select image into v_img from mealswipe.receipts where request_id = p_request_id;
  if v_img is null then return mealswipe.err('not_found', 'No receipt attached.'); end if;
  return jsonb_build_object('ok', true, 'image', v_img);
end $$;

create or replace function public.admin_delete_receipt(p_token text, p_request_id bigint)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  delete from mealswipe.receipts where request_id = p_request_id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_set_sold_out(p_token text, p_location_id int, p_kind text, p_label text, p_sold_out boolean)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  if p_kind not in ('item','option') or coalesce(p_label, '') = '' then return mealswipe.err('invalid', 'Bad sold-out mark.'); end if;
  if coalesce(p_sold_out, false) then
    insert into mealswipe.sold_out (location_id, kind, label) values (p_location_id, p_kind, p_label)
    on conflict do nothing;
  else
    delete from mealswipe.sold_out where location_id = p_location_id and kind = p_kind and label = p_label;
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_clear_sold_out(p_token text, p_location_id int default null)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  delete from mealswipe.sold_out where p_location_id is null or location_id = p_location_id;
  return jsonb_build_object('ok', true);
end $$;

-- Accepting logs one guest swipe (undo it from the activity log if plans fall through).
create or replace function public.admin_resolve_guest_request(p_token text, p_id bigint, p_accept boolean, p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = mealswipe, extensions, pg_temp as $$
declare
  cfg  mealswipe.config := mealswipe.get_cfg();
  v_now timestamptz;
  v_g  mealswipe.guest_requests%rowtype;
  v_name text;
  v_gs bigint;
begin
  if not mealswipe.is_admin(p_token) then return mealswipe.err('unauthorized', 'Please unlock admin mode again.'); end if;
  perform pg_advisory_xact_lock(7461001);
  v_now := mealswipe.app_now();
  select * into v_g from mealswipe.guest_requests where id = p_id for update;
  if not found or v_g.status <> 'pending' then return mealswipe.err('not_pending', 'That request is no longer pending.'); end if;
  if coalesce(p_accept, false) then
    if mealswipe.guest_remaining(cfg) <= 0 then return mealswipe.err('no_guest_swipes', 'No guest swipes left this semester.'); end if;
    select display_name into v_name from mealswipe.people where id = v_g.person_id;
    insert into mealswipe.guest_swipes (guest_name, note, created_at)
    values (v_name, left(v_g.note, 200), v_now) returning id into v_gs;
    update mealswipe.guest_requests set status = 'accepted', resolved_at = v_now, guest_swipe_id = v_gs,
           status_reason = left(p_reason, 200) where id = p_id;
  else
    update mealswipe.guest_requests set status = 'declined', resolved_at = v_now, status_reason = left(p_reason, 200)
     where id = p_id;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 5. Permissions: expose ONLY the API functions to the website
-- ---------------------------------------------------------------------
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig
    from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and p.proname = any (array[
        'get_public_state','get_menus','submit_request','request_status','cancel_request',
        'admin_login','admin_logout','admin_change_password','admin_get_state',
        'admin_approve_request','admin_deny_request','admin_log_swipe','admin_void_swipe',
        'admin_log_guest_swipe','admin_void_guest_swipe','admin_set_location_closed',
        'admin_update_config','admin_test_notification',
        'get_receipt','submit_guest_request','guest_request_status','cancel_guest_request',
        'admin_attach_receipt','admin_get_receipt','admin_delete_receipt','admin_set_sold_out',
        'admin_clear_sold_out','admin_resolve_guest_request'])
  loop
    execute format('revoke all on function %s from public', r.sig);
    execute format('grant execute on function %s to anon, authenticated', r.sig);
  end loop;
end $$;


-- ---------------------------------------------------------------------
-- 6. First-run defaults
-- ---------------------------------------------------------------------
-- A private, hard-to-guess ntfy topic. Find it later with:
--   select ntfy_topic from mealswipe.config;
update mealswipe.config
   set ntfy_topic = 'mealswipe-' || encode(extensions.gen_random_bytes(10), 'hex')
 where ntfy_topic is null;
