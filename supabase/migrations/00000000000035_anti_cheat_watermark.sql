-- ============================================================================
-- CONQR · Migration 0035 · Anti-cheat, pass 2: the watermark pipeline (F11.1)
-- ----------------------------------------------------------------------------
-- Pass 1 made the server decide WHEN a check-in happened. This makes it decide
-- what the photo IS.
--
-- The shape, and why it is this shape:
--
--   client → check-ins-raw/{pool}/{user}/{file}   (private; no member can read it)
--          → submit_check_in(p_raw_path)          (the day counts from here on)
--          → watermark-check-in Edge Function     (stamp, hash, measure, publish)
--          → check-ins/{pool}/{user}/{file}       (the only object members see)
--
-- The Edge Function is NOT on the critical path. The check-in counts the moment
-- the RPC returns; if the worker is down the photo shows as processing, the
-- retry job picks it up, and nobody is fined for an outage. This mirrors the
-- CRON/charger split: the engine never waits on a worker.
--
-- Members lose write access to the published bucket entirely. Before this, a
-- member could PUT any bytes into check-ins/{pool}/{user}/… — so "the photo
-- everyone sees" was never something the server had vouched for.
--
-- The hash is of the RAW bytes, deliberately. Hashing the watermarked output
-- would be useless for duplicate detection, because the stamp embeds a
-- timestamp and so every output differs.
-- ============================================================================

-- ── State ──────────────────────────────────────────────────────────────────

do $$
begin
  if not exists (select 1 from pg_type where typname = 'check_in_image_status') then
    create type public.check_in_image_status as enum ('pending', 'ready', 'failed');
  end if;
end $$;

alter table public.check_ins
  add column if not exists raw_path        text,
  add column if not exists image_sha256    text,
  -- Existing rows (and the seed) are already published images.
  add column if not exists image_status    public.check_in_image_status not null default 'ready',
  add column if not exists watermarked_at  timestamptz,
  add column if not exists process_attempts integer not null default 0
    check (process_attempts >= 0),
  add column if not exists process_error   text,
  add column if not exists duplicate_of    uuid references public.check_ins(id) on delete set null;

comment on column public.check_ins.raw_path is
  'The unstamped original in check-ins-raw. Service role only — no member can read another member''s raw photo, or their own unstamped one.';
comment on column public.check_ins.image_sha256 is
  'SHA-256 of the RAW bytes. Hashing the stamped output would be useless: the stamp embeds a timestamp, so every output differs.';
comment on column public.check_ins.duplicate_of is
  'Set when the raw bytes are identical to an earlier check-in. Byte-identical is proof of reuse, not a hint.';

create index if not exists check_ins_pending_image_idx
  on public.check_ins (image_status, created_at)
  where image_status = 'pending';

create index if not exists check_ins_sha_idx
  on public.check_ins (image_sha256)
  where image_sha256 is not null;

-- ── The raw bucket. Nobody reads it but the worker. ────────────────────────

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('check-ins-raw', 'check-ins-raw', false, 1048576,
        array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "checkins_raw_insert_own_active_member" on storage.objects;
create policy "checkins_raw_insert_own_active_member" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'check-ins-raw'
    and (storage.foldername(name))[2] = (select auth.uid())::text
    and authz.is_active_pool_member(((storage.foldername(name))[1])::uuid)
    and authz.is_pool_active(((storage.foldername(name))[1])::uuid)
  );

-- You may read your own original and nobody else's. A blanket "no select"
-- does not work: the storage API inserts with RETURNING, so without a SELECT
-- policy the upload itself fails — the same INSERT...RETURNING snapshot trap
-- that create_pool and join_pool are written around. Reading back your own
-- photo leaks nothing (you took it, it is on your phone); what matters is
-- that NOBODY ELSE can reach an unstamped image.
drop policy if exists "checkins_raw_read_own" on storage.objects;
create policy "checkins_raw_read_own" on storage.objects
  for select to authenticated
  using (
    bucket_id = 'check-ins-raw'
    and (storage.foldername(name))[2] = (select auth.uid())::text
  );

-- ── Members may no longer write the published object ───────────────────────
-- This is the hole the watermark would otherwise leave wide open: stamping is
-- pointless if a member can PUT unstamped bytes at the path the feed reads.

drop policy if exists "checkins_insert_own_active_member" on storage.objects;
drop policy if exists "checkins_update_own" on storage.objects;

-- ── submit_check_in: takes the RAW path, derives the published one ─────────

drop function if exists public.submit_check_in(uuid, text, text, numeric, timestamptz);

create or replace function public.submit_check_in(
  p_pool_id            uuid,
  p_raw_path           text,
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
  v_prefix   text;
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

  if not public.has_settled_buy_in(p_pool_id, uid) then
    return jsonb_build_object(
      'ok', false, 'error', 'buy_in_unpaid',
      'amount', v_pool.buy_in_amount
    );
  end if;

  -- The path must be inside YOUR folder in THIS pool. Without this a member
  -- could point their row at someone else's raw upload.
  v_prefix := p_pool_id::text || '/' || uid::text || '/';
  if p_raw_path is null or position(v_prefix in p_raw_path) <> 1
     or p_raw_path like '%..%' then
    return jsonb_build_object('ok', false, 'error', 'bad_raw_path');
  end if;

  v_today := (now() at time zone v_pool.timezone)::date;
  v_hour  := extract(hour from (now() at time zone 'UTC'))::integer;

  if v_today < (v_pool.start_date at time zone v_pool.timezone)::date then
    return jsonb_build_object('ok', false, 'error', 'not_started');
  end if;
  if v_today > (v_pool.end_date at time zone v_pool.timezone)::date then
    return jsonb_build_object('ok', false, 'error', 'pool_ended');
  end if;

  if v_pool.check_in_window_start is not null
     and v_hour < v_pool.check_in_window_start then
    return jsonb_build_object(
      'ok', false, 'error', 'window_not_open',
      'window_start_utc', v_pool.check_in_window_start
    );
  end if;

  if v_cfg.enforce_deadline and now() >= public.pool_deadline_at(p_pool_id, v_today) then
    return jsonb_build_object(
      'ok', false, 'error', 'deadline_passed',
      'deadline_at', public.pool_deadline_at(p_pool_id, v_today)
    );
  end if;

  if v_member.last_processed_date is not null
     and v_member.last_processed_date >= v_today then
    return jsonb_build_object('ok', false, 'error', 'day_already_judged');
  end if;

  select count(*) into v_recent from public.check_in_submissions s
    where s.user_id = uid and s.submitted_at > now() - interval '1 hour';
  if v_recent >= v_cfg.max_submissions_per_hour then
    return jsonb_build_object(
      'ok', false, 'error', 'rate_limited',
      'retry_after_seconds', 3600
    );
  end if;

  v_ch := public.issue_check_in_challenge(p_pool_id, uid, v_today);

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
      set raw_path = p_raw_path,
          -- The published object lives at the same relative path in the
          -- member-visible bucket, written by the worker and nobody else.
          image_path = p_raw_path,
          image_status = 'pending',
          image_sha256 = null,
          duplicate_of = null,
          watermarked_at = null,
          process_attempts = 0,
          process_error = null,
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
      user_id, pool_id, raw_path, image_path, image_status, caption,
      liveness_prompt, blur_score, client_captured_at, server_received_at,
      clock_skew_seconds, checkin_date
    ) values (
      uid, p_pool_id, p_raw_path, p_raw_path, 'pending', p_caption,
      v_ch.prompt, p_blur_score, coalesce(p_client_captured_at, now()), now(),
      v_skew, v_today
    ) returning id into v_id;
  end if;

  insert into public.check_in_submissions (user_id, pool_id, check_in_id, was_replacement)
  values (uid, p_pool_id, v_id, v_replaced);

  return jsonb_build_object(
    'ok', true,
    'check_in_id', v_id,
    'replaced', v_replaced,
    'checkin_date', v_today,
    'image_status', 'pending',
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

-- ── The worker's half. Service role only, all of it. ───────────────────────

create or replace function public.pending_check_in_images(p_limit integer default 20)
returns table (
  check_in_id uuid,
  pool_id uuid,
  user_id uuid,
  raw_path text,
  pool_name text,
  username text,
  checkin_date date,
  timezone text,
  liveness_prompt text,
  attempts integer
)
language sql
stable
security definer
set search_path = ''
as $$
  select ci.id, ci.pool_id, ci.user_id, ci.raw_path, p.name, u.username,
         ci.checkin_date, p.timezone, ci.liveness_prompt, ci.process_attempts
  from public.check_ins ci
  join public.pools p on p.id = ci.pool_id
  join public.users u on u.id = ci.user_id
  where ci.image_status = 'pending'
    and ci.raw_path is not null
    -- Give the fast path (the client calling the function straight after
    -- submitting) a moment before the sweeper duplicates the work.
    and ci.server_received_at < now() - interval '45 seconds'
    and ci.process_attempts < 5
  order by ci.server_received_at
  limit least(coalesce(p_limit, 20), 100);
$$;

revoke execute on function public.pending_check_in_images(integer)
  from anon, authenticated, public;

create or replace function public.complete_check_in_image(
  p_check_in_id uuid,
  p_image_path  text,
  p_sha256      text,
  p_blur_score  numeric default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ci  public.check_ins%rowtype;
  v_dup uuid;
begin
  select * into v_ci from public.check_ins where id = p_check_in_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;
  if v_ci.image_status = 'ready' and v_ci.image_sha256 = p_sha256 then
    -- Replaying the worker is a no-op, the same contract the payment events
    -- use. Two workers racing must not produce two different outcomes.
    return jsonb_build_object('ok', true, 'already', true);
  end if;

  -- Byte-identical to an earlier check-in is reuse, and it is proof rather
  -- than suspicion: a re-encoded photo never hashes the same.
  select ci.id into v_dup
    from public.check_ins ci
   where ci.image_sha256 = p_sha256
     and ci.id <> p_check_in_id
   order by ci.created_at
   limit 1;

  update public.check_ins
    set image_path = p_image_path,
        image_sha256 = p_sha256,
        blur_score = coalesce(p_blur_score, blur_score),
        image_status = 'ready',
        watermarked_at = now(),
        process_error = null,
        duplicate_of = v_dup,
        -- A duplicate goes in front of a human, by the same mechanism three
        -- reports use. It is not an automatic fine.
        is_verified = (v_dup is null),
        updated_at = now()
    where id = p_check_in_id;

  return jsonb_build_object('ok', true, 'duplicate_of', v_dup);
end;
$$;

revoke execute on function public.complete_check_in_image(uuid, text, text, numeric)
  from anon, authenticated, public;

create or replace function public.fail_check_in_image(
  p_check_in_id uuid,
  p_reason      text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare v_attempts integer;
begin
  update public.check_ins
    set process_attempts = process_attempts + 1,
        process_error = left(coalesce(p_reason, 'unknown'), 500),
        -- Terminal only after five goes. The check-in itself still counts —
        -- the day was never contingent on the picture being stamped.
        image_status = case when process_attempts + 1 >= 5 then 'failed'::public.check_in_image_status
                            else 'pending'::public.check_in_image_status end,
        updated_at = now()
    where id = p_check_in_id
    returning process_attempts into v_attempts;

  if v_attempts is null then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;
  return jsonb_build_object('ok', true, 'attempts', v_attempts);
end;
$$;

revoke execute on function public.fail_check_in_image(uuid, text)
  from anon, authenticated, public;

-- ── Surfacing the processing state ─────────────────────────────────────────

create or replace function public.my_check_in_today(p_pool_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'checked_in', ci.id is not null,
    'check_in_id', ci.id,
    'image_path', ci.image_path,
    'image_status', ci.image_status,
    'caption', ci.caption,
    'created_at', ci.created_at
  )
  from public.pools p
  left join public.check_ins ci
    on ci.pool_id = p.id
   and ci.user_id = (select auth.uid())
   and ci.checkin_date = (now() at time zone p.timezone)::date
  where p.id = p_pool_id
    and authz.can_view_pool(p.id, (select auth.uid()));
$$;

drop function if exists public.pool_feed(uuid, integer, timestamptz);

create or replace function public.pool_feed(
  p_pool_id uuid,
  p_limit integer default 30,
  p_before timestamptz default null
)
returns table (
  kind text, id uuid, created_at timestamptz, user_id uuid, username text,
  display_name text, avatar_url text, image_path text, image_status text,
  caption text, liveness_prompt text, is_verified boolean, reported_count integer,
  reaction_count integer, comment_count integer, my_reaction public.reaction_type,
  current_streak integer, event_type public.event_type, metadata jsonb
)
language sql
stable
security definer
set search_path = ''
as $$
  with allowed as (
    select authz.can_view_pool(p_pool_id, (select auth.uid())) as ok
  )
  select * from (
    select
      'check_in'::text as kind,
      ci.id,
      ci.created_at,
      ci.user_id,
      u.username,
      u.display_name,
      u.avatar_url,
      -- A pending photo has no published object yet; handing out the path
      -- would only produce a signed URL that 404s.
      case when ci.image_status = 'ready' then ci.image_path else null end,
      ci.image_status::text,
      ci.caption,
      ci.liveness_prompt,
      ci.is_verified,
      ci.reported_count,
      (select count(*)::integer from public.reactions r where r.check_in_id = ci.id),
      (select count(*)::integer from public.comments c where c.check_in_id = ci.id and c.deleted_at is null),
      (select r.reaction_type from public.reactions r where r.check_in_id = ci.id and r.user_id = (select auth.uid())),
      pm.current_streak,
      null::public.event_type,
      null::jsonb
    from public.check_ins ci
    join public.users u on u.id = ci.user_id
    left join public.pool_members pm on pm.pool_id = ci.pool_id and pm.user_id = ci.user_id
    where ci.pool_id = p_pool_id
      and (select ok from allowed)
      and (p_before is null or ci.created_at < p_before)

    union all

    select
      'event'::text,
      pe.id,
      pe.created_at,
      pe.user_id,
      u.username,
      u.display_name,
      u.avatar_url,
      null, null, null, null, null, null,
      0, 0, null::public.reaction_type,
      null::integer,
      pe.event_type,
      pe.metadata
    from public.pool_events pe
    left join public.users u on u.id = pe.user_id
    where pe.pool_id = p_pool_id
      and (select ok from allowed)
      and (p_before is null or pe.created_at < p_before)
  ) feed
  order by created_at desc
  limit least(coalesce(p_limit, 30), 100);
$$;

revoke execute on function public.pool_feed(uuid, integer, timestamptz) from anon, public;
grant execute on function public.pool_feed(uuid, integer, timestamptz) to authenticated;

-- ── A byte-identical reuse reaches the moderator without being reported ────

drop function if exists public.moderation_queue(text);

create or replace function public.moderation_queue(p_kind text default 'all')
returns table (
  kind text, id uuid, pool_id uuid, pool_name text, author_id uuid,
  author_name text, author_username text, content text, image_path text,
  liveness_prompt text, blur_score numeric, report_count integer, reasons text[],
  flagged_at timestamptz, has_dispute boolean, dispute_body text,
  dispute_deadline timestamptz, review_deadline timestamptz,
  clock_skew_seconds integer, challenge_issued_at timestamptz,
  server_received_at timestamptz, duplicate_of uuid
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
             where r.check_in_id = ci.id and r.status = 'open')
        || (case when ci.duplicate_of is not null
                 then array['duplicate_image'] else array[]::text[] end),
      ci.updated_at as flagged_at,
      exists (select 1 from public.check_in_disputes d where d.check_in_id = ci.id),
      (select d.body from public.check_in_disputes d where d.check_in_id = ci.id and d.status = 'open'),
      ci.updated_at + make_interval(hours => (select dispute_window_hours from cfg)),
      ci.updated_at + make_interval(hours => (select review_window_hours from cfg)),
      ci.clock_skew_seconds,
      (select c.issued_at from public.check_in_challenges c
        where c.pool_id = ci.pool_id and c.user_id = ci.user_id
          and c.challenge_date = ci.checkin_date),
      ci.server_received_at,
      ci.duplicate_of
    from public.check_ins ci
    join public.pools p on p.id = ci.pool_id
    join public.users u on u.id = ci.user_id
    where ci.is_verified = false
      -- Either humans reported it, or the hash caught it reusing old bytes.
      and (exists (select 1 from public.reports r
                    where r.check_in_id = ci.id and r.status = 'open')
           or ci.duplicate_of is not null)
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
      null, null, null, null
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
