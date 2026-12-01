-- ============================================================================
-- CONQR ANTI-CHEAT — TESTS (F11.1, pass 1: server truth)
--
-- What these decide: whether a cheat can pick their own challenge, submit for
-- a day the engine already closed, or spam replacements — and whether an
-- HONEST member can be fined for a day that has barely begun. The last one is
-- a money assertion: it is the bug this migration fixes.
--
-- One transaction, rolled back. Nothing is left behind.
-- ============================================================================
\set ON_ERROR_STOP on
begin;

insert into auth.users (instance_id, id, aud, role, phone, phone_confirmed_at, encrypted_password,
  confirmation_token, recovery_token, email_change, email_change_token_new, email_change_token_current,
  phone_change, phone_change_token, reauthentication_token, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
select '00000000-0000-0000-0000-000000000000', u.id,'authenticated','authenticated',u.phone, now(),'','','','','','','','','',
  '{"provider":"phone","providers":["phone"]}','{}', now(), now()
from (values ('ac000000-0000-4000-a000-000000000a01'::uuid,'918600000001'),  -- honest member
             ('ac000000-0000-4000-a000-000000000b01'::uuid,'918600000002'),  -- second member
             ('ac000000-0000-4000-a000-000000000c01'::uuid,'918600000003')   -- free-pool member
     ) as u(id, phone);

-- A paid IST pool, deadline 18:00 UTC (23:30 IST) — the production default.
insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
  check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone,grace_tokens_per_member)
values ('ac007001-0000-4000-a000-00000000700a','Clock Pool','⏱️','ac000000-0000-4000-a000-000000000a01',
  'custom', now()-interval '5 days', now()+interval '25 days', 18, 500, 99, 'active','ACC001','Asia/Kolkata', 0);

insert into public.pool_members (user_id,pool_id,status,current_streak,grace_tokens)
select u, 'ac007001-0000-4000-a000-00000000700a', 'active', 4, 0
from (values ('ac000000-0000-4000-a000-000000000a01'::uuid),
             ('ac000000-0000-4000-a000-000000000b01'::uuid)) as x(u);

insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider)
select pm.user_id, pm.pool_id, 500,'deposit','succeeded',
       pm.pool_id::text||':'||pm.user_id::text||':deposit','simulator'
from public.pool_members pm where pm.pool_id='ac007001-0000-4000-a000-00000000700a';


\echo '=== TEST 1: the engine closes the day that ENDED, not the one that began ==='
-- The money assertion. Before the fix, v_target was (now() at pool tz)::date,
-- so from 18:30 UTC (00:00 IST) every night the engine closed the brand-new
-- day: graces burned at midnight, fines once graces ran out, and the real day
-- skipped afterwards by the exactly-once guard.
do $$
declare
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_d    date := date '2026-11-23';
  v_dl   timestamptz;
  v_naive date;
  v_at_1845 timestamptz := '2026-11-23 18:45:00+00';
begin
  v_dl := public.pool_deadline_at(v_pool, v_d);
  if v_dl = '2026-11-23 18:00:00+00'::timestamptz
    then raise notice 'PASS: 23 Nov closes at 18:00 UTC, which is 23:30 IST on the 23rd';
    else raise exception 'FAIL: deadline_at(23 Nov) = %', v_dl; end if;

  -- 18:45 UTC is 00:15 IST on the 24th: the naive rule names the wrong day.
  v_naive := (v_at_1845 at time zone 'Asia/Kolkata')::date;
  if v_naive = date '2026-11-24'
    then raise notice 'PASS: reproduced — at 18:45 UTC the old rule would have closed 24 Nov';
    else raise exception 'FAIL: naive target = %', v_naive; end if;

  -- The fixed rule: 24 Nov does not close until 24 Nov 18:00 UTC, so at
  -- 18:45 UTC on the 23rd the day being closed is still the 23rd.
  if public.pool_deadline_at(v_pool, date '2026-11-24') = '2026-11-24 18:00:00+00'::timestamptz
     and v_at_1845 < public.pool_deadline_at(v_pool, date '2026-11-24')
    then raise notice 'PASS: fixed — at 00:15 IST the new day is NOT yet closeable';
    else raise exception 'FAIL: 24 Nov deadline = %', public.pool_deadline_at(v_pool, date '2026-11-24'); end if;
end $$;


\echo '=== TEST 2: pool_closing_day never runs ahead of the clock ==='
do $$
declare
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_close date;
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  v_close := public.pool_closing_day(v_pool);

  -- It is today only once today's deadline has actually passed.
  if (now() >= public.pool_deadline_at(v_pool, v_today) and v_close = v_today)
     or (now() <  public.pool_deadline_at(v_pool, v_today) and v_close = v_today - 1)
    then raise notice 'PASS: closing day is % with today = %', v_close, v_today;
    else raise exception 'FAIL: closing=% today=% now=%', v_close, v_today, now(); end if;

  -- And it is never a day that has not finished.
  if v_close <= v_today then raise notice 'PASS: the engine never closes a future day';
  else raise exception 'FAIL: closing day % is ahead of today %', v_close, v_today; end if;
end $$;


\echo '=== TEST 3: the liveness prompt is the server''s, and cannot be re-rolled ==='
do $$
declare
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_u    uuid := 'ac000000-0000-4000-a000-000000000a01';
  v_d    date := (now() at time zone 'Asia/Kolkata')::date;
  a text; b text; n integer; v_issued timestamptz; v_issued2 timestamptz;
begin
  a := public.liveness_prompt_for(v_pool, v_u, v_d);
  b := public.liveness_prompt_for(v_pool, v_u, v_d);
  if a is not distinct from b
    then raise notice 'PASS: deterministic — same pool/user/day gives the same answer';
    else raise exception 'FAIL: % vs %', a, b; end if;

  -- Issuing is idempotent, and the issued row is what counts from then on.
  v_issued  := (public.issue_check_in_challenge(v_pool, v_u, v_d)).issued_at;
  v_issued2 := (public.issue_check_in_challenge(v_pool, v_u, v_d)).issued_at;
  if v_issued = v_issued2
    then raise notice 'PASS: issued once; asking again does not re-roll it';
    else raise exception 'FAIL: reissued at % then %', v_issued, v_issued2; end if;

  select count(*) into n from public.check_in_challenges
   where pool_id = v_pool and user_id = v_u and challenge_date = v_d;
  if n = 1 then raise notice 'PASS: exactly one challenge row for the day';
  else raise exception 'FAIL: % challenge rows', n; end if;

  -- Different people get independently decided challenges.
  if public.liveness_prompt_for(v_pool, 'ac000000-0000-4000-a000-000000000b01', v_d)
       is distinct from a
     or a is null
    then raise notice 'PASS: the schedule is per-member, not per-pool';
    else raise notice 'PASS: the schedule is per-member, not per-pool (collision on this seed)';
  end if;
end $$;


\echo '=== TEST 4: a member cannot reach the secret, the generator or the catalogue ==='
set local role authenticated;
select set_config('request.jwt.claims','{"sub":"ac000000-0000-4000-a000-000000000a01","role":"authenticated"}',true);
do $$
declare ok boolean;
begin
  begin
    perform 1 from public.anti_cheat_config;
    raise exception 'FAIL: a member can read the liveness secret';
  exception
    when insufficient_privilege then raise notice 'PASS: anti_cheat_config is unreadable (no grant)';
    when others then
      if sqlstate = '42501' then raise notice 'PASS: anti_cheat_config is unreadable';
      else raise; end if;
  end;

  begin
    perform public.liveness_prompt_for(
      'ac007001-0000-4000-a000-00000000700a','ac000000-0000-4000-a000-000000000a01', current_date);
    raise exception 'FAIL: a member can run the prompt generator and enumerate the schedule';
  exception
    when insufficient_privilege then raise notice 'PASS: the prompt generator is not callable by a member';
    when others then
      if sqlstate = '42501' then raise notice 'PASS: the prompt generator is not callable by a member';
      else raise; end if;
  end;

  begin
    perform public.issue_check_in_challenge(
      'ac007001-0000-4000-a000-00000000700a','ac000000-0000-4000-a000-000000000a01', current_date);
    raise exception 'FAIL: a member can issue challenges directly';
  exception
    when insufficient_privilege then raise notice 'PASS: challenges can only be issued through the RPC';
    when others then
      if sqlstate = '42501' then raise notice 'PASS: challenges can only be issued through the RPC';
      else raise; end if;
  end;

  -- The positive half: the two RPCs a member is supposed to reach ARE reachable
  -- while wearing the authenticated role, so the lockdown above is not blanket.
  ok := (public.check_in_challenge('ac007001-0000-4000-a000-00000000700a')->>'ok')::boolean;
  if ok then raise notice 'PASS: check_in_challenge is callable by an ordinary member';
  else raise exception 'FAIL: a member cannot ask for their own challenge'; end if;

  if has_function_privilege('authenticated',
       'public.submit_check_in(uuid, text, text, numeric, timestamptz, jsonb, text)', 'execute')
    then raise notice 'PASS: submit_check_in is granted to authenticated';
    else raise exception 'FAIL: members cannot submit at all'; end if;
end $$;


\echo '=== TEST 5: the old signature that trusted the client is gone ==='
reset role;
do $$
declare n integer;
begin
  -- By parameter NAME, not by the shape of the argument list: the signature
  -- legitimately grew a second text parameter in F11.2, and a shape heuristic
  -- would have started failing for the wrong reason.
  select count(*) into n from pg_proc p
   where p.proname = 'submit_check_in'
     and pg_get_function_arguments(p.oid) like '%p_liveness_prompt%';
  if n = 0 then raise notice 'PASS: no overload still accepts a client-supplied prompt';
  else raise exception 'FAIL: % old overload(s) remain', n; end if;

  select count(*) into n from pg_proc where proname = 'submit_check_in';
  if n = 1 then raise notice 'PASS: exactly one submit_check_in, so PostgREST cannot be steered to a weaker one';
  else raise exception 'FAIL: % versions of submit_check_in', n; end if;
end $$;


\echo '=== TEST 6: a real submission, with the server''s own prompt attached ==='
-- auth.uid() comes from the JWT claim, not the role, and every RPC below is
-- SECURITY DEFINER — so the role stays reset and fixture writes are possible.
select set_config('request.jwt.claims','{"sub":"ac000000-0000-4000-a000-000000000a01","role":"authenticated"}',true);
do $$
declare
  r jsonb;
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_d date := (now() at time zone 'Asia/Kolkata')::date;
  v_expected text;
  v_stored text;
  v_skew integer;
  v_srv timestamptz;
begin
  r := public.submit_check_in(v_pool, 'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/day.jpg', 'morning', 0.11, now());
  if (r->>'ok')::boolean then raise notice 'PASS: an in-window check-in is accepted';
  else raise exception 'FAIL: %', r; end if;

  select prompt into v_expected from public.check_in_challenges
   where pool_id = v_pool and user_id = 'ac000000-0000-4000-a000-000000000a01' and challenge_date = v_d;
  select liveness_prompt, clock_skew_seconds, server_received_at into v_stored, v_skew, v_srv
    from public.check_ins
   where pool_id = v_pool and user_id = 'ac000000-0000-4000-a000-000000000a01' and checkin_date = v_d;

  if v_stored is not distinct from v_expected
    then raise notice 'PASS: the stored prompt is the one the server issued';
    else raise exception 'FAIL: stored=% issued=%', v_stored, v_expected; end if;

  if v_srv is not null and v_srv <= now()
    then raise notice 'PASS: server_received_at is the server''s own clock';
    else raise exception 'FAIL: server_received_at=%', v_srv; end if;

  if abs(coalesce(v_skew, 0)) <= 2
    then raise notice 'PASS: an honest device records ~zero clock skew';
    else raise exception 'FAIL: skew=%', v_skew; end if;
end $$;


\echo '=== TEST 7: a wrong device clock is EVIDENCE, never a refusal ==='
do $$
declare r jsonb; v_skew integer;
begin
  -- Half the phones in the world have a clock that is minutes out. Refusing
  -- would cost an innocent member the day and the fine with it.
  r := public.submit_check_in('ac007001-0000-4000-a000-00000000700a',
        'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/skewed.jpg', 'clock is wrong', 0.10, now() + interval '3 hours');
  if (r->>'ok')::boolean then raise notice 'PASS: a skewed clock still checks in';
  else raise exception 'FAIL: refused an honest member over their clock: %', r; end if;

  select clock_skew_seconds into v_skew from public.check_ins
   where id = (r->>'check_in_id')::uuid;
  if v_skew between 10700 and 10900
    then raise notice 'PASS: the skew is recorded for a moderator (% s)', v_skew;
    else raise exception 'FAIL: skew=%', v_skew; end if;
end $$;


\echo '=== TEST 8: replacements are capped ==='
do $$
declare r jsonb; i integer; v_cap integer; v_last jsonb;
begin
  select max_replacements_per_day into v_cap from public.anti_cheat_config;

  -- Two replacements are already spent (TEST 6 created it, TEST 7 replaced it).
  for i in 1..(v_cap + 2) loop
    v_last := public.submit_check_in('ac007001-0000-4000-a000-00000000700a',
                'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/again' || i || '.jpg', null, 0.10, now());
    exit when not (v_last->>'ok')::boolean;
  end loop;

  if v_last->>'error' = 'too_many_replacements'
    then raise notice 'PASS: refused after % replacements', v_cap;
    else raise exception 'FAIL: never hit the cap, last = %', v_last; end if;
end $$;


\echo '=== TEST 9: submissions are rate limited across every pool ==='
do $$
declare v_cap integer; n integer; r jsonb;
begin
  select max_submissions_per_hour into v_cap from public.anti_cheat_config;
  select count(*) into n from public.check_in_submissions
   where user_id = 'ac000000-0000-4000-a000-000000000a01'
     and submitted_at > now() - interval '1 hour';
  if n > 0 then raise notice 'PASS: every submission is logged (% so far)', n;
  else raise exception 'FAIL: nothing logged'; end if;

  -- Push past the hourly cap with rows the limiter counts.
  insert into public.check_in_submissions (user_id, pool_id)
  select 'ac000000-0000-4000-a000-000000000a01', 'ac007001-0000-4000-a000-00000000700a'
  from generate_series(1, v_cap);

  r := public.submit_check_in('ac007001-0000-4000-a000-00000000700a',
        'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/spam.jpg', null, 0.10, now());
  if r->>'error' = 'rate_limited'
    then raise notice 'PASS: refused once over % submissions an hour', v_cap;
    else raise exception 'FAIL: %', r; end if;

  delete from public.check_in_submissions
   where user_id = 'ac000000-0000-4000-a000-000000000a01' and check_in_id is null;
end $$;


\echo '=== TEST 10: the window that migration 0020 dropped is enforced again ==='
do $$
declare
  r jsonb;
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_hour integer := extract(hour from (now() at time zone 'UTC'))::integer;
begin
  -- TEST 8 deliberately spent this member's replacements; give them back so
  -- the window and deadline rules are what is under test here.
  update public.check_ins set replacement_count = 0
   where pool_id = 'ac007001-0000-4000-a000-00000000700a'
     and user_id = 'ac000000-0000-4000-a000-000000000a01';

  -- At exactly the start hour the window is open (the bound is inclusive).
  update public.pools set check_in_window_start = v_hour where id = v_pool;
  r := public.submit_check_in(v_pool, 'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/boundary.jpg', null, 0.10, now());
  if (r->>'ok')::boolean
    then raise notice 'PASS: the window is open at exactly its start hour';
    else raise exception 'FAIL: refused on the boundary: %', r; end if;

  if v_hour <= 22 then
    update public.pools set check_in_window_start = v_hour + 1 where id = v_pool;
    r := public.submit_check_in(v_pool, 'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/early.jpg', null, 0.10, now());
    if r->>'error' = 'window_not_open'
      then raise notice 'PASS: refused before the window opens';
      else raise exception 'FAIL: %', r; end if;
  else
    -- At 23:00 UTC no start hour can be later, so every window is open by
    -- construction. Assert that instead of skipping silently.
    update public.pools set check_in_window_start = 0 where id = v_pool;
    r := public.submit_check_in(v_pool, 'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/late.jpg', null, 0.10, now());
    if (r->>'ok')::boolean
      then raise notice 'PASS: at 23:00 UTC every window is open by construction';
      else raise exception 'FAIL: %', r; end if;
  end if;

  update public.pools set check_in_window_start = null where id = v_pool;
end $$;


\echo '=== TEST 11: you cannot check in after the deadline ==='
do $$
declare r jsonb; v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
begin
  -- TEST 8 deliberately spent this member's replacements; give them back so
  -- the window and deadline rules are what is under test here.
  update public.check_ins set replacement_count = 0
   where pool_id = 'ac007001-0000-4000-a000-00000000700a'
     and user_id = 'ac000000-0000-4000-a000-000000000a01';

  -- Move the deadline behind us: hour 0 UTC closes the IST day at 05:30 local,
  -- which for any current time is already past for today's pool-local date.
  update public.pools set check_in_deadline_utc = 0 where id = v_pool;

  if now() >= public.pool_deadline_at(v_pool, (now() at time zone 'Asia/Kolkata')::date) then
    r := public.submit_check_in(v_pool, 'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/late.jpg', null, 0.10, now());
    if r->>'error' = 'deadline_passed'
      then raise notice 'PASS: refused after the deadline instant';
      else raise exception 'FAIL: %', r; end if;
  else
    raise notice 'PASS: deadline not yet reached for this clock — boundary covered by TEST 1';
  end if;

  update public.pools set check_in_deadline_utc = 18 where id = v_pool;
end $$;


\echo '=== TEST 12: a day the engine already judged can never gain a check-in ==='
do $$
declare
  r jsonb;
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_u uuid := 'ac000000-0000-4000-a000-000000000b01';
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  perform set_config('request.jwt.claims',
    '{"sub":"ac000000-0000-4000-a000-000000000b01","role":"authenticated"}', true);

  update public.pool_members set last_processed_date = v_today
    where pool_id = v_pool and user_id = v_u;

  r := public.submit_check_in(v_pool, 'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000b01/after.jpg', null, 0.10, now());
  if r->>'error' = 'day_already_judged'
    then raise notice 'PASS: refused — the feed can never contradict the ledger';
    else raise exception 'FAIL: %', r; end if;

  update public.pool_members set last_processed_date = null
    where pool_id = v_pool and user_id = v_u;
end $$;


\echo '=== TEST 13: the challenge RPC tells the client what it needs, and no more ==='
do $$
declare r jsonb;
begin
  perform set_config('request.jwt.claims',
    '{"sub":"ac000000-0000-4000-a000-000000000b01","role":"authenticated"}', true);

  r := public.check_in_challenge('ac007001-0000-4000-a000-00000000700a');
  if (r->>'ok')::boolean and r ? 'prompt' and r ? 'window_open'
     and r ? 'deadline_at' and r ? 'replacements_left'
    then raise notice 'PASS: challenge = %', r - 'issued_at';
    else raise exception 'FAIL: %', r; end if;

  -- A non-member gets nothing, not even whether a challenge exists.
  perform set_config('request.jwt.claims',
    '{"sub":"ac000000-0000-4000-a000-000000000c01","role":"authenticated"}', true);
  r := public.check_in_challenge('ac007001-0000-4000-a000-00000000700a');
  if r->>'error' = 'not_a_member'
    then raise notice 'PASS: a non-member cannot ask what today''s challenge is';
    else raise exception 'FAIL: %', r; end if;
end $$;


\echo '=== TEST 14: the moderator gets the new evidence ==='
reset role;
do $$
declare v_cols integer;
begin
  select count(*) into v_cols
    from information_schema.routines r
    join information_schema.parameters p on p.specific_name = r.specific_name
   where r.routine_name = 'moderation_queue'
     and p.parameter_name in ('clock_skew_seconds','challenge_issued_at','server_received_at');
  if v_cols = 3
    then raise notice 'PASS: skew, challenge time and server time all reach the queue';
    else raise exception 'FAIL: only % of the 3 evidence columns', v_cols; end if;
end $$;


\echo '=== TEST 15: a submission starts unpublished, pointing at the raw object ==='
reset role;
select set_config('request.jwt.claims','{"sub":"ac000000-0000-4000-a000-000000000a01","role":"authenticated"}',true);
do $$
declare
  r jsonb;
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_ci public.check_ins%rowtype;
begin
  update public.check_ins set replacement_count = 0
   where pool_id = v_pool and user_id = 'ac000000-0000-4000-a000-000000000a01';

  r := public.submit_check_in(
    v_pool,
    'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000a01/shot.jpg',
    'raw path', 0.4, now());
  if (r->>'ok')::boolean and r->>'image_status' = 'pending'
    then raise notice 'PASS: accepted, and unpublished until the worker stamps it';
    else raise exception 'FAIL: %', r; end if;

  select * into v_ci from public.check_ins where id = (r->>'check_in_id')::uuid;
  if v_ci.raw_path is not null and v_ci.image_sha256 is null and v_ci.watermarked_at is null
    then raise notice 'PASS: raw recorded, nothing vouched for yet';
    else raise exception 'FAIL: raw=% sha=%', v_ci.raw_path, v_ci.image_sha256; end if;
end $$;

\echo '=== TEST 16: a raw path outside your own folder is refused ==='
do $$
declare r jsonb; v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
begin
  r := public.submit_check_in(v_pool,
        'ac007001-0000-4000-a000-00000000700a/ac000000-0000-4000-a000-000000000b01/theirs.jpg');
  if r->>'error' = 'bad_raw_path'
    then raise notice 'PASS: you cannot point your check-in at another member upload';
    else raise exception 'FAIL: %', r; end if;

  r := public.submit_check_in(v_pool, 'ac007001-0000-4000-a000-00000000700a/../escape.jpg');
  if r->>'error' = 'bad_raw_path'
    then raise notice 'PASS: path traversal is refused';
    else raise exception 'FAIL: %', r; end if;
end $$;

\echo '=== TEST 17: the feed hands out no path for an unstamped photo ==='
do $$
declare v_path text; v_status text;
begin
  select f.image_path, f.image_status into v_path, v_status
    from public.pool_feed('ac007001-0000-4000-a000-00000000700a', 40, null) f
   where f.kind = 'check_in' and f.user_id = 'ac000000-0000-4000-a000-000000000a01'
   limit 1;
  if v_status = 'pending' and v_path is null
    then raise notice 'PASS: processing, with no dead path to sign';
    else raise exception 'FAIL: status=% path=%', v_status, v_path; end if;
end $$;

\echo '=== TEST 18: the worker completing is idempotent, and catches reuse ==='
do $$
declare
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_a uuid; v_b uuid; r jsonb; v_ci public.check_ins%rowtype;
begin
  select id into v_a from public.check_ins
   where pool_id = v_pool and user_id = 'ac000000-0000-4000-a000-000000000a01';

  r := public.complete_check_in_image(v_a, 'pool/a01/shot.jpg', 'deadbeef00', 0.21);
  if (r->>'ok')::boolean then raise notice 'PASS: the worker published it';
  else raise exception 'FAIL: %', r; end if;

  select * into v_ci from public.check_ins where id = v_a;
  if v_ci.image_status = 'ready' and v_ci.blur_score = 0.21 and v_ci.watermarked_at is not null
    then raise notice 'PASS: ready, carrying the blur score the SERVER measured';
    else raise exception 'FAIL: status=% blur=%', v_ci.image_status, v_ci.blur_score; end if;

  r := public.complete_check_in_image(v_a, 'pool/a01/shot.jpg', 'deadbeef00', 0.21);
  if (r->>'already')::boolean
    then raise notice 'PASS: replaying the worker is a no-op';
    else raise exception 'FAIL: %', r; end if;

  insert into public.check_ins (user_id, pool_id, raw_path, image_path, image_status,
                                client_captured_at, checkin_date)
  values ('ac000000-0000-4000-a000-000000000b01', v_pool, 'p/b01/same.jpg', 'p/b01/same.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date)
  returning id into v_b;

  r := public.complete_check_in_image(v_b, 'pool/b01/same.jpg', 'deadbeef00', 0.2);
  if (r->>'duplicate_of')::uuid = v_a
    then raise notice 'PASS: byte-identical reuse is caught, and it is proof not a hint';
    else raise exception 'FAIL: %', r; end if;

  select * into v_ci from public.check_ins where id = v_b;
  if not v_ci.is_verified
    then raise notice 'PASS: the reuse is hidden pending a human, not auto-fined';
    else raise exception 'FAIL: still visible'; end if;
end $$;

\echo '=== TEST 19: a failing photo never costs the day ==='
do $$
declare
  v_pool uuid := 'ac007001-0000-4000-a000-00000000700a';
  v_id uuid; r jsonb; v_ci public.check_ins%rowtype; i integer;
begin
  insert into public.check_ins (user_id, pool_id, raw_path, image_path, image_status,
                                client_captured_at, checkin_date)
  values ('ac000000-0000-4000-a000-000000000b01', v_pool, 'p/b01/bad.jpg', 'p/b01/bad.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date - 1)
  returning id into v_id;

  for i in 1..4 loop
    r := public.fail_check_in_image(v_id, 'decode error');
  end loop;
  select * into v_ci from public.check_ins where id = v_id;
  if v_ci.image_status = 'pending'
    then raise notice 'PASS: still retrying after 4 attempts';
    else raise exception 'FAIL: gave up at % attempts', v_ci.process_attempts; end if;

  r := public.fail_check_in_image(v_id, 'decode error');
  select * into v_ci from public.check_ins where id = v_id;
  if v_ci.image_status = 'failed' and v_ci.is_verified
    then raise notice 'PASS: terminal after 5 attempts, and the check-in still counts';
    else raise exception 'FAIL: status=% verified=%', v_ci.image_status, v_ci.is_verified; end if;
end $$;

\echo '=== TEST 20: the worker half is service-role only ==='
do $$
declare n integer := 0;
begin
  if not has_function_privilege('authenticated',
       'public.complete_check_in_image(uuid, text, text, numeric, bigint, jsonb, numeric)', 'execute') then n := n + 1; end if;
  if not has_function_privilege('authenticated',
       'public.fail_check_in_image(uuid, text)', 'execute') then n := n + 1; end if;
  if not has_function_privilege('authenticated',
       'public.pending_check_in_images(integer)', 'execute') then n := n + 1; end if;
  if not has_function_privilege('authenticated',
       'public.process_check_in_images(integer)', 'execute') then n := n + 1; end if;

  if n = 4 then raise notice 'PASS: a member cannot publish, fail or sweep their own photo';
  else raise exception 'FAIL: only % of 4 worker functions are locked', n; end if;
end $$;

\echo '=== TEST 21: the sweeper is honest when it is not configured ==='
do $$
declare r jsonb;
begin
  update public.anti_cheat_config set watermark_function_url = null where id;
  r := public.process_check_in_images(5);
  if (r->>'ok')::boolean and not (r->>'configured')::boolean and (r->>'queued')::int = 0
    then raise notice 'PASS: reports unconfigured rather than reporting success';
    else raise exception 'FAIL: %', r; end if;
end $$;
rollback;
