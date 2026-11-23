-- ============================================================================
-- CONQR · Migration 0034 · Anti-cheat, pass 1: server truth (F11.1)
-- ----------------------------------------------------------------------------
-- Today a check-in is largely something the DEVICE asserts. It picks its own
-- liveness prompt, reports its own blur score, states its own capture time,
-- and can submit for a day the CRON has already closed. This migration moves
-- every one of those decisions to the server.
--
-- Three holes being closed, all verified against the live function first:
--
--   1. The liveness prompt is generated in `src/features/checkins/liveness.ts`
--      and posted as a parameter. A cheat can simply not send one, send one
--      they already satisfied, or re-roll until they get an easy one. The
--      prompt is now ISSUED by the server, persisted per pool/user/day, and
--      the client parameter is gone from the signature entirely.
--
--   2. `check_in_window_start` enforcement existed in 0014 and was LOST when
--      0020 rebuilt `submit_check_in` for the buy-in gate. Restored.
--
--   3. The deadline was never enforced on submit, by any version. Combined
--      with the CRON's exactly-once guard (`last_processed_date`), that means
--      you could be fined for a miss at 18:00 UTC and then post a check-in for
--      that same day at 23:00 — the feed would contradict the ledger. Both the
--      deadline and an explicit `day_already_judged` backstop now refuse it.
--
-- NOT closed here, deliberately: a skewed device clock does NOT refuse a
-- check-in. A wrong phone clock is common and refusing would cost an innocent
-- user a fine. The claim is recorded as `clock_skew_seconds` and surfaced to
-- moderators as evidence — the server never needs it, because `checkin_date`
-- and `server_received_at` are its own.
-- ============================================================================

-- ── Configuration. Holds the liveness secret, so service-role only. ─────────

create table if not exists public.anti_cheat_config (
  id                        boolean primary key default true check (id),
  -- Unguessable per install: without it the prompt schedule is predictable
  -- and a cheat could pre-shoot the right photo for every day of the pool.
  liveness_secret           text    not null default encode(extensions.gen_random_bytes(32), 'hex'),
  liveness_chance           numeric(3,2) not null default 0.33
                              check (liveness_chance >= 0 and liveness_chance <= 1),
  high_stake_chance         numeric(3,2) not null default 0.50
                              check (high_stake_chance >= 0 and high_stake_chance <= 1),
  high_stake_fine           integer not null default 200 check (high_stake_fine > 0),
  max_replacements_per_day  integer not null default 3  check (max_replacements_per_day >= 0),
  max_submissions_per_hour  integer not null default 12 check (max_submissions_per_hour > 0),
  -- Beyond this the clock claim is worth showing a moderator.
  suspicious_skew_seconds   integer not null default 900 check (suspicious_skew_seconds > 0),
  enforce_deadline          boolean not null default true
);

insert into public.anti_cheat_config (id) values (true) on conflict (id) do nothing;

alter table public.anti_cheat_config enable row level security;
revoke all on public.anti_cheat_config from anon, authenticated;

comment on table public.anti_cheat_config is
  'Anti-cheat thresholds and the liveness secret. Service role ONLY — the secret is what makes the prompt schedule unpredictable.';

-- ── The prompt catalogue. Data, not code, so it can grow without a deploy. ──

create table if not exists public.liveness_prompts (
  id        smallint primary key,
  prompt    text    not null check (char_length(prompt) between 3 and 80),
  is_active boolean not null default true
);

insert into public.liveness_prompts (id, prompt) values
  (1, 'Show 2 fingers ✌️'),
  (2, 'Show 3 fingers 🤟'),
  (3, 'Show a thumbs up 👍'),
  (4, 'Touch your left ear'),
  (5, 'Write today''s date on paper'),
  (6, 'Show your palm ✋'),
  (7, 'Make a fist 👊')
on conflict (id) do nothing;

alter table public.liveness_prompts enable row level security;
revoke all on public.liveness_prompts from anon, authenticated;
-- Readable so a moderator's screen can explain a prompt it is judging.
grant select on public.liveness_prompts to authenticated;

create policy "liveness_prompts_read" on public.liveness_prompts
  for select to authenticated using (true);

-- ── The issued challenge. Persisted, so it cannot be re-rolled. ─────────────

create table if not exists public.check_in_challenges (
  pool_id        uuid not null references public.pools(id) on delete cascade,
  user_id        uuid not null references public.users(id) on delete cascade,
  challenge_date date not null,
  -- NULL is a real answer: most days carry no challenge.
  prompt         text,
  issued_at      timestamptz not null default now(),
  primary key (pool_id, user_id, challenge_date)
);

alter table public.check_in_challenges enable row level security;
revoke all on public.check_in_challenges from anon, authenticated;
grant select on public.check_in_challenges to authenticated;

create policy "challenges_read_own" on public.check_in_challenges
  for select to authenticated using (user_id = (select auth.uid()));

comment on table public.check_in_challenges is
  'What the server asked of you, and when. issued_at is evidence: a photo that predates the challenge cannot satisfy it.';

-- ── Submission log. Real rate limiting has to count replacements too. ───────

create table if not exists public.check_in_submissions (
  id            bigserial primary key,
  user_id       uuid not null references public.users(id) on delete cascade,
  pool_id       uuid not null references public.pools(id) on delete cascade,
  check_in_id   uuid,
  was_replacement boolean not null default false,
  submitted_at  timestamptz not null default now()
);

create index if not exists check_in_submissions_rate_idx
  on public.check_in_submissions (user_id, submitted_at desc);

alter table public.check_in_submissions enable row level security;
revoke all on public.check_in_submissions from anon, authenticated;

-- ── Columns that make the server's version of events the record ────────────

alter table public.check_ins
  add column if not exists server_received_at timestamptz not null default now(),
  add column if not exists clock_skew_seconds integer,
  add column if not exists replacement_count  integer not null default 0
    check (replacement_count >= 0);

comment on column public.check_ins.server_received_at is
  'When the SERVER saw it. The only timestamp that is trusted.';
comment on column public.check_ins.client_captured_at is
  'What the device CLAIMED. Evidence only — see clock_skew_seconds.';
comment on column public.check_ins.clock_skew_seconds is
  'client_captured_at minus server_received_at. Positive = device clock ahead.';
comment on column public.check_ins.blur_score is
  'Client-reported in pass 1 of F11.1; recomputed server-side by the watermark worker in pass 2.';

-- ── The day the engine is actually closing ─────────────────────────────────
-- Found while adding the deadline rule below: the submit side and the CRON
-- had no shared, correct notion of "which pool-local day does this deadline
-- close?". Both used the raw UTC hour, which stops naming the same day as
-- soon as the pool-local date rolls. Proof: supabase/tests/anti_cheat_test.sql.

-- The UTC instant at which pool-local day p_date closes.
create or replace function public.pool_deadline_at(p_pool_id uuid, p_date date)
returns timestamptz
language plpgsql
stable
security definer
set search_path = ''
as $BODY$
declare
  v_tz        text;
  v_hour      integer;
  v_local_end timestamptz;
  v_candidate timestamptz;
begin
  select timezone, check_in_deadline_utc into v_tz, v_hour
    from public.pools where id = p_pool_id;
  if v_tz is null then
    return null;
  end if;

  -- When pool-local day p_date ends.
  v_local_end := ((p_date + 1)::timestamp) at time zone v_tz;

  -- The deadline hour is a UTC hour-of-day; take the occurrence of it that
  -- falls INSIDE that local day, not the one sharing its UTC date.
  v_candidate := (date_trunc('day', v_local_end at time zone 'UTC')
                  + make_interval(hours => v_hour)) at time zone 'UTC';
  if v_candidate > v_local_end then
    v_candidate := v_candidate - interval '1 day';
  end if;

  return v_candidate;
end;
$BODY$;

revoke execute on function public.pool_deadline_at(uuid, date) from anon, public;
grant execute on function public.pool_deadline_at(uuid, date) to authenticated, service_role;

-- The most recent pool-local day whose deadline has actually passed.
create or replace function public.pool_closing_day(p_pool_id uuid)
returns date
language plpgsql
stable
security definer
set search_path = ''
as $BODY$
declare
  v_tz    text;
  v_today date;
begin
  select timezone into v_tz from public.pools where id = p_pool_id;
  if v_tz is null then
    return null;
  end if;

  v_today := (now() at time zone v_tz)::date;
  if now() >= public.pool_deadline_at(p_pool_id, v_today) then
    return v_today;
  end if;
  return v_today - 1;
end;
$BODY$;

revoke execute on function public.pool_closing_day(uuid) from anon, public;
grant execute on function public.pool_closing_day(uuid) to authenticated, service_role;

-- ── Deterministic prompt selection ─────────────────────────────────────────

create or replace function public.liveness_prompt_for(
  p_pool_id uuid,
  p_user_id uuid,
  p_date    date
)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_cfg    public.anti_cheat_config%rowtype;
  v_fine   integer;
  v_hash   bytea;
  v_roll   integer;
  v_chance numeric;
  v_count  integer;
  v_prompt text;
begin
  select * into v_cfg from public.anti_cheat_config where id;
  select fine_amount into v_fine from public.pools where id = p_pool_id;

  -- Same inputs always give the same answer, so retrying cannot re-roll it,
  -- and the secret means it cannot be predicted from the client.
  v_hash := extensions.digest(
    v_cfg.liveness_secret || ':' || p_pool_id::text || ':' ||
    p_user_id::text || ':' || p_date::text,
    'sha256'
  );

  v_roll := (get_byte(v_hash, 0) * 256 + get_byte(v_hash, 1)) % 1000;
  v_chance := case
    when coalesce(v_fine, 0) >= v_cfg.high_stake_fine then v_cfg.high_stake_chance
    else v_cfg.liveness_chance
  end;

  if v_roll >= round(v_chance * 1000) then
    return null;  -- no challenge today
  end if;

  select count(*) into v_count from public.liveness_prompts where is_active;
  if coalesce(v_count, 0) = 0 then
    return null;
  end if;

  select p.prompt into v_prompt
  from public.liveness_prompts p
  where p.is_active
  order by p.id
  offset ((get_byte(v_hash, 2) * 256 + get_byte(v_hash, 3)) % v_count)
  limit 1;

  return v_prompt;
end;
$$;

revoke execute on function public.liveness_prompt_for(uuid, uuid, date)
  from anon, authenticated, public;

-- Issue once, then always return the same row. The persistence is the point:
-- the catalogue could change under us, and the challenge must not.
create or replace function public.issue_check_in_challenge(
  p_pool_id uuid,
  p_user_id uuid,
  p_date    date
)
returns public.check_in_challenges
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row public.check_in_challenges%rowtype;
begin
  select * into v_row from public.check_in_challenges
    where pool_id = p_pool_id and user_id = p_user_id and challenge_date = p_date;
  if found then
    return v_row;
  end if;

  insert into public.check_in_challenges (pool_id, user_id, challenge_date, prompt)
  values (p_pool_id, p_user_id, p_date,
          public.liveness_prompt_for(p_pool_id, p_user_id, p_date))
  on conflict (pool_id, user_id, challenge_date) do nothing
  returning * into v_row;

  if v_row.pool_id is null then
    -- Lost a race; the other caller's row is the truth.
    select * into v_row from public.check_in_challenges
      where pool_id = p_pool_id and user_id = p_user_id and challenge_date = p_date;
  end if;

  return v_row;
end;
$$;

revoke execute on function public.issue_check_in_challenge(uuid, uuid, date)
  from anon, authenticated, public;

-- ── What the client asks BEFORE opening the camera ─────────────────────────

create or replace function public.check_in_challenge(p_pool_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid        uuid := (select auth.uid());
  v_pool     public.pools%rowtype;
  v_member   public.pool_members%rowtype;
  v_cfg      public.anti_cheat_config%rowtype;
  v_today    date;
  v_hour     integer;
  v_ch       public.check_in_challenges%rowtype;
  v_existing public.check_ins%rowtype;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;

  select * into v_pool from public.pools where id = p_pool_id;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'pool_not_found');
  end if;

  select * into v_member from public.pool_members
    where pool_id = p_pool_id and user_id = uid;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_a_member');
  end if;

  select * into v_cfg from public.anti_cheat_config where id;

  v_today := (now() at time zone v_pool.timezone)::date;
  v_hour  := extract(hour from (now() at time zone 'UTC'))::integer;

  v_ch := public.issue_check_in_challenge(p_pool_id, uid, v_today);

  select * into v_existing from public.check_ins
    where pool_id = p_pool_id and user_id = uid and checkin_date = v_today;

  return jsonb_build_object(
    'ok', true,
    'prompt', v_ch.prompt,
    'issued_at', v_ch.issued_at,
    'checkin_date', v_today,
    'window_open', (v_pool.check_in_window_start is null
                    or v_hour >= v_pool.check_in_window_start),
    'window_start_utc', v_pool.check_in_window_start,
    'deadline_utc', v_pool.check_in_deadline_utc,
    'deadline_at', public.pool_deadline_at(p_pool_id, v_today),
    'deadline_passed', (v_cfg.enforce_deadline
                        and now() >= public.pool_deadline_at(p_pool_id, v_today)),
    'day_already_judged', (v_member.last_processed_date is not null
                           and v_member.last_processed_date >= v_today),
    'already_checked_in', found,
    'replacements_left', greatest(
      0, v_cfg.max_replacements_per_day - coalesce(v_existing.replacement_count, 0))
  );
end;
$$;

revoke execute on function public.check_in_challenge(uuid) from anon, public;
grant execute on function public.check_in_challenge(uuid) to authenticated;

-- ── submit_check_in, rebuilt ───────────────────────────────────────────────
-- The old 6-argument version took the liveness prompt from the client. It is
-- dropped rather than overloaded: leaving both would let a caller pick the
-- permissive one, and PostgREST would not know which to route to.

drop function if exists public.submit_check_in(uuid, text, text, text, numeric, timestamptz);

create or replace function public.submit_check_in(
  p_pool_id            uuid,
  p_image_path         text,
  p_caption            text default null,
  p_blur_score         numeric default null,
  p_client_captured_at timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid        uuid := (select auth.uid());
  v_pool     public.pools%rowtype;
  v_member   public.pool_members%rowtype;
  v_cfg      public.anti_cheat_config%rowtype;
  v_today    date;
  v_hour     integer;
  v_existing public.check_ins%rowtype;
  v_ch       public.check_in_challenges%rowtype;
  v_recent   integer;
  v_skew     integer;
  v_id       uuid;
  v_replaced boolean := false;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;

  select * into v_cfg from public.anti_cheat_config where id;

  select * into v_pool from public.pools where id = p_pool_id;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'pool_not_found');
  end if;
  if v_pool.status <> 'active' then
    return jsonb_build_object('ok', false, 'error', 'pool_not_active');
  end if;

  select * into v_member from public.pool_members
    where pool_id = p_pool_id and user_id = uid
    for update;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_a_member');
  end if;
  if v_member.status = 'delinquent' then
    return jsonb_build_object('ok', false, 'error', 'membership_delinquent');
  end if;
  if v_member.status <> 'active' then
    return jsonb_build_object('ok', false, 'error', 'membership_' || v_member.status::text);
  end if;

  -- THE GATE. Free pools pass straight through.
  if not public.has_settled_buy_in(p_pool_id, uid) then
    return jsonb_build_object(
      'ok', false, 'error', 'buy_in_unpaid',
      'amount', v_pool.buy_in_amount
    );
  end if;

  -- The pool's own day and hour, decided here. Device clocks are not trusted.
  v_today := (now() at time zone v_pool.timezone)::date;
  v_hour  := extract(hour from (now() at time zone 'UTC'))::integer;

  if v_today < (v_pool.start_date at time zone v_pool.timezone)::date then
    return jsonb_build_object('ok', false, 'error', 'not_started');
  end if;
  if v_today > (v_pool.end_date at time zone v_pool.timezone)::date then
    return jsonb_build_object('ok', false, 'error', 'pool_ended');
  end if;

  -- Restored from 0014; both bounds are UTC hours (see pools.check_in_*).
  if v_pool.check_in_window_start is not null
     and v_hour < v_pool.check_in_window_start then
    return jsonb_build_object(
      'ok', false, 'error', 'window_not_open',
      'window_start_utc', v_pool.check_in_window_start
    );
  end if;

  -- New. Measured against the deadline INSTANT for this pool-local day, not
  -- the raw UTC hour: the naive version locks every IST pool out from 00:00
  -- to 05:30 local, because 18:00 UTC has "passed" for a day that just began.
  if v_cfg.enforce_deadline and now() >= public.pool_deadline_at(p_pool_id, v_today) then
    return jsonb_build_object(
      'ok', false, 'error', 'deadline_passed',
      'deadline_at', public.pool_deadline_at(p_pool_id, v_today)
    );
  end if;

  -- The backstop. A forced CRON run, or a pool whose deadline moved, can close
  -- a day while the window still looks open. Once you have been judged for a
  -- day, nothing may add a check-in to it — that is how the feed ends up
  -- contradicting the ledger.
  if v_member.last_processed_date is not null
     and v_member.last_processed_date >= v_today then
    return jsonb_build_object('ok', false, 'error', 'day_already_judged');
  end if;

  -- Rate limit across every pool, counting replacements, because the unique
  -- constraint only ever limited ROWS and not submissions.
  select count(*) into v_recent from public.check_in_submissions s
    where s.user_id = uid and s.submitted_at > now() - interval '1 hour';
  if v_recent >= v_cfg.max_submissions_per_hour then
    return jsonb_build_object(
      'ok', false, 'error', 'rate_limited',
      'retry_after_seconds', 3600
    );
  end if;

  -- The server's challenge. Issued on first ask, and the client does not get
  -- a say: there is no prompt parameter any more.
  v_ch := public.issue_check_in_challenge(p_pool_id, uid, v_today);

  -- A claim, not a fact. Recorded so a moderator can see a device whose clock
  -- is wrong — never a reason to refuse, because a wrong clock is not cheating
  -- and refusing would cost an innocent user the day.
  v_skew := case
    when p_client_captured_at is null then null
    else extract(epoch from (p_client_captured_at - now()))::integer
  end;

  select * into v_existing from public.check_ins
    where pool_id = p_pool_id and user_id = uid and checkin_date = v_today
    for update;

  if found then
    if v_existing.replacement_count >= v_cfg.max_replacements_per_day then
      return jsonb_build_object(
        'ok', false, 'error', 'too_many_replacements',
        'limit', v_cfg.max_replacements_per_day
      );
    end if;

    update public.check_ins
      set image_path = p_image_path,
          caption = p_caption,
          liveness_prompt = v_ch.prompt,
          blur_score = p_blur_score,
          client_captured_at = coalesce(p_client_captured_at, now()),
          server_received_at = now(),
          clock_skew_seconds = v_skew,
          replacement_count = v_existing.replacement_count + 1,
          is_verified = true,
          reported_count = 0,
          updated_at = now()
      where id = v_existing.id
      returning id into v_id;
    v_replaced := true;
  else
    insert into public.check_ins (
      user_id, pool_id, image_path, caption, liveness_prompt, blur_score,
      client_captured_at, server_received_at, clock_skew_seconds, checkin_date
    ) values (
      uid, p_pool_id, p_image_path, p_caption, v_ch.prompt, p_blur_score,
      coalesce(p_client_captured_at, now()), now(), v_skew, v_today
    ) returning id into v_id;
  end if;

  insert into public.check_in_submissions (user_id, pool_id, check_in_id, was_replacement)
  values (uid, p_pool_id, v_id, v_replaced);

  return jsonb_build_object(
    'ok', true,
    'check_in_id', v_id,
    'replaced', v_replaced,
    'checkin_date', v_today,
    'liveness_prompt', v_ch.prompt,
    'clock_skew_seconds', v_skew,
    'replacements_left', greatest(
      0, v_cfg.max_replacements_per_day
         - (case when v_replaced then v_existing.replacement_count + 1 else 0 end)),
    'current_streak', v_member.current_streak,
    'pool_name', v_pool.name
  );
end;
$$;

revoke execute on function public.submit_check_in(uuid, text, text, numeric, timestamptz)
  from anon, public;
grant execute on function public.submit_check_in(uuid, text, text, numeric, timestamptz)
  to authenticated;

-- ── Give the moderator the new evidence ────────────────────────────────────

-- Adding columns to a TABLE-returning function needs a drop, not a replace.
drop function if exists public.moderation_queue(text);

create or replace function public.moderation_queue(p_kind text default 'all')
returns table (
  kind text,
  id uuid,
  pool_id uuid,
  pool_name text,
  author_id uuid,
  author_name text,
  author_username text,
  content text,
  image_path text,
  liveness_prompt text,
  blur_score numeric,
  report_count integer,
  reasons text[],
  flagged_at timestamptz,
  has_dispute boolean,
  dispute_body text,
  dispute_deadline timestamptz,
  review_deadline timestamptz,
  clock_skew_seconds integer,
  challenge_issued_at timestamptz,
  server_received_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  with cfg as (select * from public.moderation_config where id)
  select * from (
    select
      'check_in'::text,
      ci.id, ci.pool_id, p.name, ci.user_id, u.display_name, u.username,
      ci.caption, ci.image_path, ci.liveness_prompt, ci.blur_score,
      ci.reported_count,
      array(select distinct r.reason::text from public.reports r
             where r.check_in_id = ci.id and r.status = 'open'),
      ci.updated_at as flagged_at,
      exists (select 1 from public.check_in_disputes d where d.check_in_id = ci.id),
      (select d.body from public.check_in_disputes d where d.check_in_id = ci.id and d.status = 'open'),
      ci.updated_at + make_interval(hours => (select dispute_window_hours from cfg)),
      ci.updated_at + make_interval(hours => (select review_window_hours from cfg)),
      ci.clock_skew_seconds,
      (select c.issued_at from public.check_in_challenges c
        where c.pool_id = ci.pool_id and c.user_id = ci.user_id
          and c.challenge_date = ci.checkin_date),
      ci.server_received_at
    from public.check_ins ci
    join public.pools p on p.id = ci.pool_id
    join public.users u on u.id = ci.user_id
    where ci.is_verified = false
      and exists (select 1 from public.reports r where r.check_in_id = ci.id and r.status = 'open')
      and (p_kind in ('all','check_in'))

    union all

    select
      'comment'::text,
      c.id, ci.pool_id, p.name, c.user_id, u.display_name, u.username,
      c.body, null, null, null,
      (select count(*)::integer from public.reports r where r.comment_id = c.id and r.status = 'open'),
      array(select distinct r.reason::text from public.reports r
             where r.comment_id = c.id and r.status = 'open'),
      c.updated_at as flagged_at,
      false, null, null,
      c.updated_at + make_interval(hours => (select review_window_hours from cfg)),
      null, null, null
    from public.comments c
    join public.check_ins ci on ci.id = c.check_in_id
    join public.pools p on p.id = ci.pool_id
    join public.users u on u.id = c.user_id
    where c.is_hidden = true
      and exists (select 1 from public.reports r where r.comment_id = c.id and r.status = 'open')
      and (p_kind in ('all','comment'))
  ) q
  where authz.has_capability('moderation.queue.view', (select auth.uid()))
  order by flagged_at asc;
$$;

revoke execute on function public.moderation_queue(text) from anon, public;
grant execute on function public.moderation_queue(text) to authenticated;

-- ── The CRON, closing the right day ────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.process_check_ins(p_force_date date DEFAULT NULL::date, p_force_pool uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_run_id uuid;
  v_pool record;
  v_result jsonb;
  v_pools integer := 0;
  v_members integer := 0;
  v_fines integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_target date;
  v_started timestamptz := clock_timestamp();
begin
  insert into public.cron_runs (job_name, status)
  values ('process-checkins', 'running'::public.cron_run_status)
  returning id into v_run_id;

  for v_pool in
    select p.id, p.timezone, p.check_in_deadline_utc
    from public.pools p
    where p.status = 'active'
      and (p_force_pool is null or p.id = p_force_pool)
      and (
        p_force_date is not null
        or p_force_pool is not null
        or extract(hour from (now() at time zone 'UTC'))::integer >= p.check_in_deadline_utc
      )
    order by p.id
  loop
    begin
      -- THE FIX. This used to be (now() at pool tz)::date, which is the day
      -- that has just BEGUN once the pool-local date rolls past the deadline
      -- instant. For an IST pool with an 18:00 UTC deadline that is every
      -- night from 18:30 UTC (00:00 IST): the job runs every minute, so at
      -- midnight IST it closed the brand-new day, burned everyone's grace and
      -- then fined them nightly once graces ran out — and because
      -- last_processed_date was set to the new day, the real day was skipped,
      -- so genuine check-ins went uncredited.
      v_target := coalesce(p_force_date, public.pool_closing_day(v_pool.id));
      if v_target is null then
        continue;
      end if;
      v_result := public.process_pool_day(v_pool.id, v_target);

      if (v_result->>'ok')::boolean then
        v_pools := v_pools + 1;
        v_members := v_members + coalesce((v_result->>'processed')::integer, 0);
        v_fines := v_fines + coalesce((v_result->>'fines')::integer, 0);
      end if;
    exception when others then
      v_errors := v_errors || jsonb_build_object(
        'pool_id', v_pool.id, 'sqlstate', sqlstate, 'message', sqlerrm
      );
    end;
  end loop;

  -- Notice first, debit later. Issuing here means the 24h clock starts the
  -- instant the fine exists, rather than up to a sweep interval afterwards.
  if v_fines > 0 then
    begin
      perform public.issue_pre_debit_notices();
    exception when others then
      v_errors := v_errors || jsonb_build_object(
        'stage', 'pre_debit_notices', 'sqlstate', sqlstate, 'message', sqlerrm
      );
    end;
  end if;

  update public.cron_runs
    set status = (case when jsonb_array_length(v_errors) > 0 then 'failed' else 'succeeded' end)::public.cron_run_status,
        finished_at = clock_timestamp(),
        pools_processed = v_pools,
        members_processed = v_members,
        fines_issued = v_fines,
        errors = v_errors
    where id = v_run_id;

  perform public.cron_heartbeat('process-checkins', jsonb_array_length(v_errors) = 0);

  return jsonb_build_object(
    'run_id', v_run_id,
    'pools_processed', v_pools,
    'members_processed', v_members,
    'fines_issued', v_fines,
    'errors', v_errors,
    'duration_ms', round(extract(milliseconds from (clock_timestamp() - v_started)))
  );
end;
$function$;
