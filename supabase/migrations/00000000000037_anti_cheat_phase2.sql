-- ============================================================================
-- CONQR · Migration 0037 · Anti-cheat Phase 2 (F11.2)
-- ----------------------------------------------------------------------------
-- F11.1 catches a photo reused byte-for-byte. That is the lazy cheat. This
-- catches the ones who re-save, re-crop or re-encode before posting, the ones
-- running two accounts off one phone, and it adds the strike ledger that turns
-- repeat offences into a suspension.
--
-- What each signal is actually worth, stated here so nobody later mistakes a
-- hint for proof:
--
--   phash       STRONG. Computed server-side on the raw bytes. A re-encode or
--               a light crop barely moves it, so a small Hamming distance is
--               real evidence of the same photograph.
--   exif        WEAK, and client-asserted: the upload pipeline compresses
--               before sending, which strips EXIF, so what we store is a dict
--               the device handed us. Forgeable. Useful only to catch the
--               careless — a screenshot carries no camera Make/Model.
--   device_id   WEAK. An install-scoped id in AsyncStorage. A reinstall resets
--               it. It catches casual multi-accounting, nothing more, and it
--               is labelled that way wherever a moderator sees it.
--   nsfw_score  NOT IMPLEMENTED. The enforcement path below is real and
--               tested; the classifier is not wired to anything. Unconfigured
--               means no-op, the same contract cron_heartbeat has.
--
-- Nothing here fines anyone or resets a streak on its own. Every signal ends
-- up in front of a human, because all four can be wrong.
-- ============================================================================

alter table public.check_ins
  add column if not exists phash             bigint,
  add column if not exists near_duplicate_of uuid references public.check_ins(id) on delete set null,
  add column if not exists hamming_distance  integer,
  add column if not exists exif              jsonb,
  add column if not exists exif_verdict      text,
  add column if not exists device_id         text,
  add column if not exists nsfw_score        numeric(4,3)
    check (nsfw_score is null or (nsfw_score >= 0 and nsfw_score <= 1)),
  add column if not exists nsfw_checked_at   timestamptz;

comment on column public.check_ins.phash is
  'Perceptual dHash of the RAW bytes, computed by the worker. Survives re-encoding and light crops, which the SHA-256 does not.';
comment on column public.check_ins.exif is
  'What the DEVICE said about the capture. Client-asserted and forgeable — evidence for a moderator, never a gate.';
comment on column public.check_ins.device_id is
  'Install-scoped id from AsyncStorage. A reinstall resets it; this catches casual multi-accounting, not a determined cheat.';

create index if not exists check_ins_phash_idx
  on public.check_ins (phash) where phash is not null;
create index if not exists check_ins_device_idx
  on public.check_ins (device_id) where device_id is not null;

alter table public.anti_cheat_config
  add column if not exists phash_distance_threshold integer not null default 10
    check (phash_distance_threshold between 0 and 64),
  add column if not exists strikes_to_suspend integer not null default 3
    check (strikes_to_suspend > 0),
  add column if not exists strike_suspension_days integer not null default 7
    check (strike_suspension_days > 0),
  add column if not exists strike_ttl_days integer not null default 90
    check (strike_ttl_days > 0),
  add column if not exists nsfw_provider_url text,
  add column if not exists nsfw_provider_key text,
  add column if not exists nsfw_threshold numeric(4,3) not null default 0.850
    check (nsfw_threshold > 0 and nsfw_threshold <= 1);

-- ── Strikes. A ledger, because every other count in this system is one. ────

create table if not exists public.user_strikes (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.users(id) on delete cascade,
  reason      text not null check (char_length(reason) between 3 and 200),
  check_in_id uuid references public.check_ins(id) on delete set null,
  issued_by   uuid references public.users(id) on delete set null,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null,
  -- One strike per check-in per reason: re-reviewing the same offence, or a
  -- replayed worker, must not stack punishment.
  unique (user_id, check_in_id, reason)
);

create index if not exists user_strikes_live_idx
  on public.user_strikes (user_id, expires_at desc);

alter table public.user_strikes enable row level security;
revoke all on public.user_strikes from anon, authenticated;
grant select on public.user_strikes to authenticated;

-- You can see your own record, and a moderator can see anyone's. Nobody can
-- write one from a client.
create policy "strikes_read_own_or_moderator" on public.user_strikes
  for select to authenticated
  using (
    user_id = (select auth.uid())
    or authz.has_capability('moderation.queue.view', (select auth.uid()))
  );

comment on table public.user_strikes is
  'Confirmed offences. Strikes expire, so a bad week two years ago does not follow someone forever.';

-- ── Hamming distance, native in PG17 ───────────────────────────────────────

create or replace function public.hamming(a bigint, b bigint)
returns integer
language sql
immutable
parallel safe
as $$
  select bit_count(a::bit(64) # b::bit(64))::integer;
$$;

comment on function public.hamming(bigint, bigint) is
  'Bits that differ between two 64-bit perceptual hashes. 0 = identical framing; under ~10 = the same photograph.';

grant execute on function public.hamming(bigint, bigint) to authenticated, service_role;

-- The nearest earlier check-in that looks like this one. Searched across the
-- same person first — reusing your OWN old photo is the common cheat — then
-- anyone in the same pool, which catches two people posting one photo.
create or replace function public.find_near_duplicate(
  p_check_in_id uuid,
  p_phash       bigint
)
returns table (match_id uuid, distance integer, same_user boolean)
language sql
stable
security definer
set search_path = ''
as $$
  -- Ordered by server_received_at, NOT created_at: replacing a check-in keeps
  -- the original created_at, so a cheat could swap an old row for a reused
  -- photo and slip under an "only earlier rows" filter built on creation time.
  -- server_received_at is rewritten on every submission, including a replacement.
  with me as (
    select ci.user_id, ci.pool_id,
           coalesce(ci.server_received_at, ci.created_at) as seen_at
    from public.check_ins ci where ci.id = p_check_in_id
  ),
  threshold as (select phash_distance_threshold t from public.anti_cheat_config where id)
  select c.id, public.hamming(c.phash, p_phash), c.user_id = (select user_id from me)
  from public.check_ins c, me, threshold
  where c.id <> p_check_in_id
    and c.phash is not null
    and coalesce(c.server_received_at, c.created_at) <= me.seen_at
    and (c.user_id = me.user_id or c.pool_id = me.pool_id)
    and public.hamming(c.phash, p_phash) <= threshold.t
  order by public.hamming(c.phash, p_phash),
           coalesce(c.server_received_at, c.created_at)
  limit 1;
$$;

revoke execute on function public.find_near_duplicate(uuid, bigint)
  from anon, authenticated, public;

-- ── Strikes ────────────────────────────────────────────────────────────────

create or replace function public.live_strike_count(p_user_id uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.user_strikes
   where user_id = p_user_id and expires_at > now();
$$;

revoke execute on function public.live_strike_count(uuid) from anon, public;
grant execute on function public.live_strike_count(uuid) to authenticated, service_role;

create or replace function public.record_strike(
  p_user_id     uuid,
  p_reason      text,
  p_check_in_id uuid default null,
  p_issued_by   uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cfg    public.anti_cheat_config%rowtype;
  v_count  integer;
  v_new    boolean := false;
  v_until  timestamptz;
begin
  select * into v_cfg from public.anti_cheat_config where id;

  insert into public.user_strikes (user_id, reason, check_in_id, issued_by, expires_at)
  values (p_user_id, p_reason, p_check_in_id, p_issued_by,
          now() + make_interval(days => v_cfg.strike_ttl_days))
  on conflict (user_id, check_in_id, reason) do nothing;
  v_new := found;

  v_count := public.live_strike_count(p_user_id);

  if v_count >= v_cfg.strikes_to_suspend then
    v_until := now() + make_interval(days => v_cfg.strike_suspension_days);
    update public.users
      set suspended_until = greatest(coalesce(suspended_until, now()), v_until)
      where id = p_user_id;

    perform public.queue_notification(
      p_user_id, 'moderation_verdict', 'Your account is suspended',
      v_count || ' confirmed offences. You cannot check in for ' ||
      v_cfg.strike_suspension_days || ' days. Pools you are in keep running.',
      jsonb_build_object('route', '/profile'));

    return jsonb_build_object(
      'ok', true, 'new', v_new, 'strikes', v_count,
      'suspended', true, 'suspended_until', v_until);
  end if;

  if v_new then
    perform public.queue_notification(
      p_user_id, 'moderation_verdict', 'That is strike ' || v_count,
      'Another ' || (v_cfg.strikes_to_suspend - v_count) ||
      ' and your account is suspended. Strikes expire after ' ||
      v_cfg.strike_ttl_days || ' days.',
      jsonb_build_object('route', '/profile'));
  end if;

  return jsonb_build_object(
    'ok', true, 'new', v_new, 'strikes', v_count, 'suspended', false);
end;
$$;

revoke execute on function public.record_strike(uuid, text, uuid, uuid)
  from anon, authenticated, public;

create or replace function public.my_strikes()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid   uuid := (select auth.uid());
  v_cfg public.anti_cheat_config%rowtype;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;
  select * into v_cfg from public.anti_cheat_config where id;

  return jsonb_build_object(
    'ok', true,
    'strikes', public.live_strike_count(uid),
    'limit', v_cfg.strikes_to_suspend,
    'suspended_until', (select suspended_until from public.users where id = uid),
    'history', coalesce((
      select jsonb_agg(jsonb_build_object(
               'reason', s.reason, 'at', s.created_at, 'expires_at', s.expires_at)
             order by s.created_at desc)
      from public.user_strikes s
      where s.user_id = uid and s.expires_at > now()
    ), '[]'::jsonb)
  );
end;
$$;

revoke execute on function public.my_strikes() from anon, public;
grant execute on function public.my_strikes() to authenticated;

-- ── The worker's completion, extended ──────────────────────────────────────
-- Same contract as before: replaying it is a no-op, and nothing it finds costs
-- money by itself. A near-duplicate goes in front of a human exactly as three
-- human reports would.

create or replace function public.complete_check_in_image(
  p_check_in_id uuid,
  p_image_path  text,
  p_sha256      text,
  p_blur_score  numeric default null,
  p_phash       bigint default null,
  p_exif        jsonb default null,
  p_nsfw_score  numeric default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ci      public.check_ins%rowtype;
  v_cfg     public.anti_cheat_config%rowtype;
  v_dup     uuid;
  v_near    uuid;
  v_dist    integer;
  v_same    boolean;
  v_exif_v  text;
  v_exif    jsonb;
  v_nsfw    boolean := false;
begin
  select * into v_ci from public.check_ins where id = p_check_in_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;
  if v_ci.image_status = 'ready' and v_ci.image_sha256 = p_sha256 then
    return jsonb_build_object('ok', true, 'already', true);
  end if;

  select * into v_cfg from public.anti_cheat_config where id;

  -- Byte-identical: proof, not suspicion.
  select ci.id into v_dup
    from public.check_ins ci
   where ci.image_sha256 = p_sha256 and ci.id <> p_check_in_id
   order by ci.created_at
   limit 1;

  -- Perceptually identical: the same photograph, re-encoded or re-cropped.
  if v_dup is null and p_phash is not null then
    select match_id, distance, same_user into v_near, v_dist, v_same
      from public.find_near_duplicate(p_check_in_id, p_phash);
  end if;

  -- What the device claimed about the capture. Never a gate; this only
  -- produces a line a moderator can read at a glance.
  -- Against the stored claim as well as the argument: submit_check_in already
  -- recorded what the device said, and the worker passes null, so reading only
  -- the argument would relabel every honest check-in as having no EXIF.
  --
  -- This is NOT server-verified and cannot be with the current pipeline: the
  -- client compresses before upload, which strips EXIF, so the raw object we
  -- hash carries none. Verifying it would mean uploading originals, which the
  -- Build Bible rules out for Indian 4G. A label, for a human, nothing more.
  v_exif := coalesce(p_exif, v_ci.exif);
  v_exif_v := case
    when v_exif is null or v_exif = '{}'::jsonb then 'none'
    when v_exif->>'Make' is null and v_exif->>'Model' is null then 'no_camera_tags'
    when v_exif->>'Software' is not null then 'edited'
    else 'camera'
  end;

  v_nsfw := p_nsfw_score is not null and p_nsfw_score >= v_cfg.nsfw_threshold;

  update public.check_ins
    set image_path = p_image_path,
        image_sha256 = p_sha256,
        blur_score = coalesce(p_blur_score, blur_score),
        phash = coalesce(p_phash, phash),
        exif = coalesce(p_exif, exif),
        exif_verdict = v_exif_v,
        near_duplicate_of = v_near,
        hamming_distance = v_dist,
        nsfw_score = coalesce(p_nsfw_score, nsfw_score),
        nsfw_checked_at = case when p_nsfw_score is not null then now() else nsfw_checked_at end,
        image_status = 'ready',
        watermarked_at = now(),
        process_error = null,
        duplicate_of = v_dup,
        -- Anything the machine flagged is hidden pending a human. None of it
        -- is a fine and none of it is a streak reset.
        is_verified = (v_dup is null and v_near is null and not v_nsfw),
        updated_at = now()
    where id = p_check_in_id;

  -- Explicit imagery is the one case that earns a strike without a human,
  -- because leaving it visible while a queue drains is the greater harm.
  if v_nsfw then
    perform public.record_strike(
      v_ci.user_id, 'explicit_image', p_check_in_id, null);
  end if;

  return jsonb_build_object(
    'ok', true,
    'duplicate_of', v_dup,
    'near_duplicate_of', v_near,
    'hamming_distance', v_dist,
    'same_user', v_same,
    'exif_verdict', v_exif_v,
    'nsfw', v_nsfw
  );
end;
$$;

drop function if exists public.complete_check_in_image(uuid, text, text, numeric);

revoke execute on function
  public.complete_check_in_image(uuid, text, text, numeric, bigint, jsonb, numeric)
  from anon, authenticated, public;

-- ── Submit, carrying the two client claims ─────────────────────────────────

drop function if exists public.submit_check_in(uuid, text, text, numeric, timestamptz);

create or replace function public.submit_check_in(
  p_pool_id            uuid,
  p_raw_path           text,
  p_caption            text default null,
  p_blur_score         numeric default null,
  p_client_captured_at timestamptz default null,
  p_exif               jsonb default null,
  p_device_id          text default null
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
  v_user     public.users%rowtype;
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

  -- A suspension has to actually stop something, or it is theatre.
  select * into v_user from public.users where id = uid;
  if v_user.banned_at is not null then
    return jsonb_build_object('ok', false, 'error', 'account_banned');
  end if;
  if v_user.suspended_until is not null and v_user.suspended_until > now() then
    return jsonb_build_object(
      'ok', false, 'error', 'account_suspended',
      'until', v_user.suspended_until);
  end if;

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
          image_path = p_raw_path,
          image_status = 'pending',
          image_sha256 = null,
          phash = null,
          near_duplicate_of = null,
          hamming_distance = null,
          duplicate_of = null,
          watermarked_at = null,
          process_attempts = 0,
          process_error = null,
          caption = p_caption,
          liveness_prompt = v_ch.prompt,
          blur_score = p_blur_score,
          exif = p_exif,
          device_id = coalesce(p_device_id, device_id),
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
      liveness_prompt, blur_score, exif, device_id, client_captured_at,
      server_received_at, clock_skew_seconds, checkin_date
    ) values (
      uid, p_pool_id, p_raw_path, p_raw_path, 'pending', p_caption,
      v_ch.prompt, p_blur_score, p_exif, p_device_id,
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

revoke execute on function
  public.submit_check_in(uuid, text, text, numeric, timestamptz, jsonb, text)
  from anon, public;
grant execute on function
  public.submit_check_in(uuid, text, text, numeric, timestamptz, jsonb, text)
  to authenticated;

-- ── An upheld verdict is a confirmed offence ───────────────────────────────

create or replace function public.review_check_in(
  p_check_in_id uuid,
  p_verdict     text,
  p_note        text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid     uuid := (select auth.uid());
  v_ci    public.check_ins%rowtype;
  v_pool  public.pools%rowtype;
  v_member public.pool_members%rowtype;
  v_cfg   public.moderation_config%rowtype;
  v_key   text;
  v_fined boolean := false;
  v_suspended integer := 0;
  v_strike jsonb := null;
  r record;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;
  if not authz.has_capability('moderation.checkin.review', uid) then
    return jsonb_build_object('ok', false, 'error', 'forbidden');
  end if;
  if p_verdict not in ('upheld', 'cleared') then
    return jsonb_build_object('ok', false, 'error', 'bad_verdict');
  end if;

  select * into v_ci from public.check_ins where id = p_check_in_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  select * into v_cfg from public.moderation_config where id;
  select * into v_pool from public.pools where id = v_ci.pool_id;
  select * into v_member from public.pool_members
    where pool_id = v_ci.pool_id and user_id = v_ci.user_id for update;

  if p_verdict = 'upheld' then
    update public.check_ins
      set is_verified = false, updated_at = now()
      where id = v_ci.id;

    if v_member.user_id is not null then
      update public.pool_members
        set current_streak = 0,
            misses_count = v_member.misses_count + 1,
            updated_at = now()
        where pool_id = v_ci.pool_id and user_id = v_ci.user_id;
    end if;

    if coalesce(v_pool.fine_amount, 0) > 0 then
      v_key := v_ci.pool_id::text || ':' || v_ci.user_id::text || ':' || v_ci.checkin_date::text || ':fine';
      insert into public.transactions (user_id, pool_id, amount, transaction_type, status, idempotency_key)
      values (v_ci.user_id, v_ci.pool_id, v_pool.fine_amount, 'fine', 'pending', v_key)
      on conflict (idempotency_key) do nothing;
      v_fined := found;
    end if;

    update public.reports set status = 'upheld', resolved_by = uid, resolved_at = now()
      where check_in_id = v_ci.id and status = 'open';

    insert into public.pool_events (pool_id, user_id, event_type, event_date, metadata)
    values (v_ci.pool_id, v_ci.user_id, 'missed_day', v_ci.checkin_date,
            jsonb_build_object('reason', 'check_in_rejected'))
    on conflict do nothing;

    -- F11.2: a human has now confirmed it. Unique on (user, check_in, reason),
    -- so reviewing the same check-in twice cannot stack strikes.
    v_strike := public.record_strike(
      v_ci.user_id, 'faked_check_in', v_ci.id, uid);

    perform public.queue_notification(
      v_ci.user_id, 'moderation_verdict', 'Your check-in was rejected',
      'A moderator reviewed your ' || to_char(v_ci.checkin_date, 'DD Mon') ||
      ' check-in in ' || v_pool.name || ' and upheld the reports. It counts as a miss.',
      jsonb_build_object('route', '/pool/' || v_ci.pool_id::text));

  else
    update public.check_ins
      set is_verified = true, reported_count = 0,
          -- A human says it is fine, so the machine's flags stop hiding it.
          near_duplicate_of = null, duplicate_of = null,
          updated_at = now()
      where id = v_ci.id;

    for r in
      select reporter_id from public.reports
      where check_in_id = v_ci.id and status = 'open'
    loop
      update public.reports set status = 'cleared', resolved_by = uid, resolved_at = now()
        where check_in_id = v_ci.id and reporter_id = r.reporter_id and status = 'open';

      if (select count(*) from public.reports
            where reporter_id = r.reporter_id and status = 'cleared')
         >= v_cfg.false_reports_to_suspend
      then
        update public.users
          set reporting_suspended_until = now() + make_interval(days => v_cfg.reporter_suspension_days)
          where id = r.reporter_id
            and (reporting_suspended_until is null or reporting_suspended_until < now());
        if found then v_suspended := v_suspended + 1; end if;
      end if;
    end loop;

    perform public.queue_notification(
      v_ci.user_id, 'moderation_verdict', 'Your check-in was cleared',
      'The reports on your ' || to_char(v_ci.checkin_date, 'DD Mon') ||
      ' check-in were reviewed and dismissed. Nothing changes.',
      jsonb_build_object('route', '/pool/' || v_ci.pool_id::text));
  end if;

  update public.check_in_disputes
    set status = case when p_verdict = 'cleared' then 'accepted'::public.dispute_status
                      else 'rejected'::public.dispute_status end,
        resolved_by = uid, resolved_at = now(), resolver_note = p_note
    where check_in_id = v_ci.id and status = 'open';

  insert into public.moderation_actions (moderator_id, action, target_type, target_id, verdict, note)
  values (uid, 'review_check_in', 'check_in', v_ci.id, p_verdict, p_note);

  return jsonb_build_object(
    'ok', true, 'verdict', p_verdict, 'fined', v_fined,
    'reporters_suspended', v_suspended,
    'strike', v_strike
  );
end;
$$;

revoke execute on function public.review_check_in(uuid, text, text) from anon, public;
grant execute on function public.review_check_in(uuid, text, text) to authenticated;

-- ── Everything the machine noticed, in front of the human ──────────────────

drop function if exists public.moderation_queue(text);

create or replace function public.moderation_queue(p_kind text default 'all')
returns table (
  kind text, id uuid, pool_id uuid, pool_name text, author_id uuid,
  author_name text, author_username text, content text, image_path text,
  liveness_prompt text, blur_score numeric, report_count integer, reasons text[],
  flagged_at timestamptz, has_dispute boolean, dispute_body text,
  dispute_deadline timestamptz, review_deadline timestamptz,
  clock_skew_seconds integer, challenge_issued_at timestamptz,
  server_received_at timestamptz, duplicate_of uuid,
  near_duplicate_of uuid, hamming_distance integer, exif_verdict text,
  nsfw_score numeric, shared_device_with integer, author_strikes integer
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
                 then array['duplicate_image'] else array[]::text[] end)
        || (case when ci.near_duplicate_of is not null
                 then array['near_duplicate_image'] else array[]::text[] end)
        || (case when ci.nsfw_score is not null
                      and ci.nsfw_score >= (select nsfw_threshold from public.anti_cheat_config where id)
                 then array['explicit_image'] else array[]::text[] end),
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
      ci.duplicate_of,
      ci.near_duplicate_of,
      ci.hamming_distance,
      ci.exif_verdict,
      ci.nsfw_score,
      -- Other members of THIS pool who have checked in from the same install.
      (select count(distinct o.user_id)::integer
         from public.check_ins o
        where ci.device_id is not null
          and o.device_id = ci.device_id
          and o.pool_id = ci.pool_id
          and o.user_id <> ci.user_id),
      public.live_strike_count(ci.user_id)
    from public.check_ins ci
    join public.pools p on p.id = ci.pool_id
    join public.users u on u.id = ci.user_id
    where ci.is_verified = false
      and (exists (select 1 from public.reports r
                    where r.check_in_id = ci.id and r.status = 'open')
           or ci.duplicate_of is not null
           or ci.near_duplicate_of is not null)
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
      null, null, null, null, null, null, null, null, null,
      public.live_strike_count(c.user_id)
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
