-- ============================================================================
-- CONQR ANTI-CHEAT PHASE 2 — TESTS (F11.2)
--
-- What these decide: whether someone can re-save the same photo and keep a
-- streak, whether two accounts on one phone are visible to a moderator, and
-- whether a suspension actually stops anything. The strike assertions matter
-- most: a strike is the thing that eventually costs someone their account.
--
-- One transaction, rolled back.
-- ============================================================================
\set ON_ERROR_STOP on
begin;

insert into auth.users (instance_id, id, aud, role, phone, phone_confirmed_at, encrypted_password,
  confirmation_token, recovery_token, email_change, email_change_token_new, email_change_token_current,
  phone_change, phone_change_token, reauthentication_token, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
select '00000000-0000-0000-0000-000000000000', u.id,'authenticated','authenticated',u.phone, now(),'','','','','','','','','',
  '{"provider":"phone","providers":["phone"]}','{}', now(), now()
from (values ('b2000000-0000-4000-a000-000000000a01'::uuid,'918500000001'),  -- the reuser
             ('b2000000-0000-4000-a000-000000000b01'::uuid,'918500000002'),  -- shares a phone
             ('b2000000-0000-4000-a000-000000000c01'::uuid,'918500000003')   -- the moderator
     ) as u(id, phone);

update public.users set username = 'p2_reuser'  where id = 'b2000000-0000-4000-a000-000000000a01';
update public.users set username = 'p2_sharer'  where id = 'b2000000-0000-4000-a000-000000000b01';
update public.users set username = 'p2_mod'     where id = 'b2000000-0000-4000-a000-000000000c01';

insert into authz.user_roles (user_id, role_key) values
  ('b2000000-0000-4000-a000-000000000c01', 'admin')
on conflict do nothing;

insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
  check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone,grace_tokens_per_member)
values ('b2007001-0000-4000-a000-00000000700a','Phase 2 Pool','🧪','b2000000-0000-4000-a000-000000000a01',
  -- Free pool: the stakes constraint is all-or-nothing, and a free pool skips
  -- the buy-in gate, so none of these assertions need a deposit fixture.
  'custom', now()-interval '5 days', now()+interval '25 days', 18, 0, 0, 'active','P2T001','Asia/Kolkata', 0);

insert into public.pool_members (user_id,pool_id,status,current_streak,grace_tokens)
select u, 'b2007001-0000-4000-a000-00000000700a', 'active', 3, 0
from (values ('b2000000-0000-4000-a000-000000000a01'::uuid),
             ('b2000000-0000-4000-a000-000000000b01'::uuid)) as x(u);


\echo '=== TEST 1: Hamming distance is actually Hamming distance ==='
do $$
declare d integer;
begin
  if public.hamming(0::bigint, 0::bigint) = 0
    then raise notice 'PASS: identical hashes are distance 0';
    else raise exception 'FAIL: %', public.hamming(0::bigint, 0::bigint); end if;

  -- 1 differs from 0 in exactly one bit; 3 in two; -1 is all 64 bits set.
  if public.hamming(0::bigint, 1::bigint) = 1
     and public.hamming(0::bigint, 3::bigint) = 2
     and public.hamming(0::bigint, (-1)::bigint) = 64
    then raise notice 'PASS: counts differing bits, including the sign bit';
    else raise exception 'FAIL: 1=%, 3=%, -1=%',
      public.hamming(0::bigint,1::bigint), public.hamming(0::bigint,3::bigint),
      public.hamming(0::bigint,(-1)::bigint); end if;

  -- Symmetric, which a bug in the cast would break.
  d := public.hamming(123456789::bigint, 987654321::bigint);
  if d = public.hamming(987654321::bigint, 123456789::bigint)
    then raise notice 'PASS: symmetric (d=%)', d;
    else raise exception 'FAIL: asymmetric'; end if;
end $$;


\echo '=== TEST 2: a re-encoded photo is caught where the byte hash cannot ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_old uuid; v_new uuid; r jsonb;
begin
  -- Yesterday: the original.
  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date, created_at)
  values ('b2000000-0000-4000-a000-000000000a01', v_pool, 'p/a01/day1.jpg', 'p/a01/day1.jpg',
          'ready', now() - interval '1 day', (now() at time zone 'Asia/Kolkata')::date - 1,
          now() - interval '1 day')
  returning id into v_old;
  update public.check_ins set image_sha256 = 'aaaa1111', phash = 1234567890123::bigint
    where id = v_old;

  -- Today: the same photograph, re-saved. Different bytes, so a different
  -- SHA-256 entirely — but the perceptual hash barely moves.
  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values ('b2000000-0000-4000-a000-000000000a01', v_pool, 'p/a01/day2.jpg', 'p/a01/day2.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date)
  returning id into v_new;

  -- Three bits different: a re-encode, not a different photo.
  r := public.complete_check_in_image(v_new, 'p/a01/day2.jpg', 'bbbb2222', 0.2,
        (1234567890123::bigint # 7::bigint), null, null);

  if r->>'duplicate_of' is null
    then raise notice 'PASS: the byte hash does NOT catch it, as expected';
    else raise exception 'FAIL: sha matched, so this proves nothing'; end if;

  if (r->>'near_duplicate_of')::uuid = v_old and (r->>'hamming_distance')::int = 3
    then raise notice 'PASS: the perceptual hash catches it at distance 3';
    else raise exception 'FAIL: %', r; end if;

  if (r->>'same_user')::boolean
    then raise notice 'PASS: flagged as reusing their OWN earlier photo';
    else raise exception 'FAIL: same_user=%', r->>'same_user'; end if;

  if not (select is_verified from public.check_ins where id = v_new)
    then raise notice 'PASS: hidden pending a human — not fined, not streak-reset';
    else raise exception 'FAIL: still visible'; end if;
end $$;


\echo '=== TEST 3: a genuinely different photo is left alone ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_id uuid; r jsonb; v_thresh integer;
begin
  select phash_distance_threshold into v_thresh from public.anti_cheat_config;

  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values ('b2000000-0000-4000-a000-000000000b01', v_pool, 'p/b01/other.jpg', 'p/b01/other.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date)
  returning id into v_id;

  -- A hash far outside the threshold: a different picture.
  r := public.complete_check_in_image(v_id, 'p/b01/other.jpg', 'cccc3333', 0.2,
        (1234567890123::bigint # (-1)::bigint), null, null);

  if r->>'near_duplicate_of' is null
    then raise notice 'PASS: 64 bits apart is not a match (threshold %)', v_thresh;
    else raise exception 'FAIL: false positive at distance %', r->>'hamming_distance'; end if;

  if (select is_verified from public.check_ins where id = v_id)
    then raise notice 'PASS: an honest check-in is published untouched';
    else raise exception 'FAIL: wrongly hidden'; end if;
end $$;


\echo '=== TEST 4: the EXIF verdict is a label, and nothing more ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_id uuid; r jsonb;
  v_cases jsonb[] := array[
    '{}'::jsonb,
    '{"ImageWidth": 1080}'::jsonb,
    '{"Make": "Xiaomi", "Model": "Redmi Note 12", "Software": "Snapseed"}'::jsonb,
    '{"Make": "Xiaomi", "Model": "Redmi Note 12"}'::jsonb
  ];
  v_want text[] := array['none', 'no_camera_tags', 'edited', 'camera'];
  i integer;
  v_got text;
begin
  for i in 1..4 loop
    insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                  client_captured_at, checkin_date)
    values ('b2000000-0000-4000-a000-000000000a01', v_pool, 'p/a01/e.jpg', 'p/a01/e.jpg',
            'pending', now(), (now() at time zone 'Asia/Kolkata')::date - (10 + i))
    returning id into v_id;

    r := public.complete_check_in_image(v_id, 'p/a01/e.jpg', 'exif' || i, 0.2, null, v_cases[i], null);
    select exif_verdict into v_got from public.check_ins where id = v_id;
    if v_got is distinct from v_want[i] then
      raise exception 'FAIL: case % gave % want %', i, v_got, v_want[i];
    end if;

    -- The point: none of these four verdicts hides anything.
    if not (select is_verified from public.check_ins where id = v_id) then
      raise exception 'FAIL: EXIF verdict % hid a check-in', v_got;
    end if;
  end loop;
  raise notice 'PASS: none / no_camera_tags / edited / camera all classify correctly';
  raise notice 'PASS: and not one of them hides a check-in on its own';
end $$;


\echo '=== TEST 5: strikes do not stack on the same offence ==='
do $$
declare
  v_u uuid := 'b2000000-0000-4000-a000-000000000a01';
  v_ci uuid; r jsonb; n integer;
begin
  select id into v_ci from public.check_ins where user_id = v_u limit 1;

  r := public.record_strike(v_u, 'faked_check_in', v_ci, null);
  if (r->>'new')::boolean and (r->>'strikes')::int = 1
    then raise notice 'PASS: first strike recorded';
    else raise exception 'FAIL: %', r; end if;

  r := public.record_strike(v_u, 'faked_check_in', v_ci, null);
  if not (r->>'new')::boolean and (r->>'strikes')::int = 1
    then raise notice 'PASS: the same offence twice is still one strike';
    else raise exception 'FAIL: %', r; end if;

  select count(*) into n from public.user_strikes where user_id = v_u;
  if n = 1 then raise notice 'PASS: one ledger row';
  else raise exception 'FAIL: % rows', n; end if;
end $$;


\echo '=== TEST 6: three strikes suspends the account, and says so ==='
do $$
declare
  v_u uuid := 'b2000000-0000-4000-a000-000000000a01';
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  a uuid; b uuid; r jsonb; v_until timestamptz; n integer;
begin
  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values (v_u, v_pool, 'p/a01/s2.jpg', 'p/a01/s2.jpg', 'ready', now(),
          (now() at time zone 'Asia/Kolkata')::date - 20) returning id into a;
  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values (v_u, v_pool, 'p/a01/s3.jpg', 'p/a01/s3.jpg', 'ready', now(),
          (now() at time zone 'Asia/Kolkata')::date - 21) returning id into b;

  r := public.record_strike(v_u, 'faked_check_in', a, null);
  if (r->>'strikes')::int = 2 and not (r->>'suspended')::boolean
    then raise notice 'PASS: two strikes is a warning, not a suspension';
    else raise exception 'FAIL: %', r; end if;

  r := public.record_strike(v_u, 'faked_check_in', b, null);
  if (r->>'strikes')::int = 3 and (r->>'suspended')::boolean
    then raise notice 'PASS: the third strike suspends';
    else raise exception 'FAIL: %', r; end if;

  select suspended_until into v_until from public.users where id = v_u;
  if v_until > now() + interval '6 days'
    then raise notice 'PASS: suspension is on the user record (7 days)';
    else raise exception 'FAIL: suspended_until=%', v_until; end if;

  select count(*) into n from public.notifications
   where user_id = v_u and type = 'moderation_verdict';
  if n >= 3 then raise notice 'PASS: they were told at each step (% notifications)', n;
  else raise exception 'FAIL: only % notifications', n; end if;
end $$;


\echo '=== TEST 7: a suspension actually stops a check-in ==='
do $$
declare r jsonb; v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
begin
  perform set_config('request.jwt.claims',
    '{"sub":"b2000000-0000-4000-a000-000000000a01","role":"authenticated"}', true);

  r := public.submit_check_in(v_pool,
        'b2007001-0000-4000-a000-00000000700a/b2000000-0000-4000-a000-000000000a01/x.jpg');
  if r->>'error' = 'account_suspended'
    then raise notice 'PASS: refused while suspended — the punishment is real';
    else raise exception 'FAIL: %', r; end if;

  -- And a ban is harder than a suspension.
  update public.users set suspended_until = null, banned_at = now()
   where id = 'b2000000-0000-4000-a000-000000000a01';
  r := public.submit_check_in(v_pool,
        'b2007001-0000-4000-a000-00000000700a/b2000000-0000-4000-a000-000000000a01/x.jpg');
  if r->>'error' = 'account_banned'
    then raise notice 'PASS: a banned account is refused too';
    else raise exception 'FAIL: %', r; end if;

  update public.users set banned_at = null where id = 'b2000000-0000-4000-a000-000000000a01';
end $$;


\echo '=== TEST 8: strikes expire, so a bad week does not follow you forever ==='
do $$
declare v_u uuid := 'b2000000-0000-4000-a000-000000000a01'; n integer;
begin
  update public.user_strikes set expires_at = now() - interval '1 day' where user_id = v_u;
  n := public.live_strike_count(v_u);
  if n = 0 then raise notice 'PASS: expired strikes do not count';
  else raise exception 'FAIL: % still live', n; end if;

  -- The ledger keeps the history even when the strike is spent.
  select count(*) into n from public.user_strikes where user_id = v_u;
  if n = 3 then raise notice 'PASS: the record is kept, only its effect lapses';
  else raise exception 'FAIL: % rows', n; end if;

  update public.user_strikes set expires_at = now() + interval '90 days' where user_id = v_u;
end $$;


\echo '=== TEST 9: an upheld verdict is a strike, and reviewing twice is not two ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_ci uuid; r jsonb; n integer;
begin
  delete from public.user_strikes where user_id = 'b2000000-0000-4000-a000-000000000b01';

  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values ('b2000000-0000-4000-a000-000000000b01', v_pool, 'p/b01/judge.jpg', 'p/b01/judge.jpg',
          'ready', now(), (now() at time zone 'Asia/Kolkata')::date - 3)
  returning id into v_ci;

  perform set_config('request.jwt.claims',
    '{"sub":"b2000000-0000-4000-a000-000000000c01","role":"authenticated"}', true);

  r := public.review_check_in(v_ci, 'upheld', 'Reverse image search found it.');
  if (r->>'ok')::boolean and (r->'strike'->>'strikes')::int = 1
    then raise notice 'PASS: upholding a report issues a strike';
    else raise exception 'FAIL: %', r; end if;

  r := public.review_check_in(v_ci, 'upheld', 'Again.');
  select count(*) into n from public.user_strikes
   where user_id = 'b2000000-0000-4000-a000-000000000b01';
  if n = 1 then raise notice 'PASS: reviewing the same check-in twice is still one strike';
  else raise exception 'FAIL: % strikes', n; end if;
end $$;


\echo '=== TEST 10: clearing a check-in removes the machine flags too ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_ci uuid; v_prior uuid; r jsonb; v public.check_ins%rowtype;
begin
  select id into v_prior from public.check_ins
   where user_id = 'b2000000-0000-4000-a000-000000000a01' and phash is not null limit 1;

  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values ('b2000000-0000-4000-a000-000000000b01', v_pool, 'p/b01/gym.jpg', 'p/b01/gym.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date - 4)
  returning id into v_ci;

  r := public.complete_check_in_image(v_ci, 'p/b01/gym.jpg', 'dddd4444', 0.2,
        (select phash from public.check_ins where id = v_prior), null, null);
  if r->>'near_duplicate_of' is not null
    then raise notice 'PASS: flagged as a near-duplicate of an earlier photo';
    else raise exception 'FAIL: %', r; end if;

  perform set_config('request.jwt.claims',
    '{"sub":"b2000000-0000-4000-a000-000000000c01","role":"authenticated"}', true);
  r := public.review_check_in(v_ci, 'cleared', 'Same gym, different day. Fine.');

  select * into v from public.check_ins where id = v_ci;
  if v.is_verified and v.near_duplicate_of is null and v.duplicate_of is null
    then raise notice 'PASS: a human overrules the machine, and the flag is gone';
    else raise exception 'FAIL: verified=% near=%', v.is_verified, v.near_duplicate_of; end if;
end $$;


\echo '=== TEST 11: a near-duplicate reaches the queue with nobody reporting it ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_ci uuid; r jsonb; q record;
begin
  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values ('b2000000-0000-4000-a000-000000000a01', v_pool, 'p/a01/again.jpg', 'p/a01/again.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date - 6)
  returning id into v_ci;

  r := public.complete_check_in_image(v_ci, 'p/a01/again.jpg', 'eeee5555', 0.2,
        (1234567890123::bigint # 1::bigint), '{"Make":"Xiaomi"}'::jsonb, null);

  perform set_config('request.jwt.claims',
    '{"sub":"b2000000-0000-4000-a000-000000000c01","role":"authenticated"}', true);

  select * into q from public.moderation_queue('check_in') where id = v_ci;
  if q.id is null then raise exception 'FAIL: not in the queue'; end if;

  if 'near_duplicate_image' = any(q.reasons) and q.report_count = 0
    then raise notice 'PASS: in the queue, unreported, labelled near_duplicate_image';
    else raise exception 'FAIL: reasons=% reports=%', q.reasons, q.report_count; end if;

  if q.hamming_distance = 1 and q.exif_verdict = 'camera'
    then raise notice 'PASS: the moderator gets the distance and the EXIF verdict';
    else raise exception 'FAIL: d=% exif=%', q.hamming_distance, q.exif_verdict; end if;

  if q.author_strikes >= 1
    then raise notice 'PASS: and how many strikes this person already has';
    else raise exception 'FAIL: strikes=%', q.author_strikes; end if;
end $$;


\echo '=== TEST 12: two accounts on one phone are visible to a moderator ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_ci uuid; q record;
begin
  update public.check_ins set device_id = 'install-shared-1'
   where pool_id = v_pool and user_id = 'b2000000-0000-4000-a000-000000000b01';

  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                device_id, client_captured_at, checkin_date, is_verified)
  values ('b2000000-0000-4000-a000-000000000a01', v_pool, 'p/a01/shared.jpg', 'p/a01/shared.jpg',
          'ready', 'install-shared-1', now(),
          (now() at time zone 'Asia/Kolkata')::date - 7, false)
  returning id into v_ci;

  insert into public.reports (reporter_id, check_in_id, reason)
  values ('b2000000-0000-4000-a000-000000000c01', v_ci, 'other');

  perform set_config('request.jwt.claims',
    '{"sub":"b2000000-0000-4000-a000-000000000c01","role":"authenticated"}', true);

  select * into q from public.moderation_queue('check_in') where id = v_ci;
  if q.shared_device_with >= 1
    then raise notice 'PASS: % other member(s) in this pool used the same install', q.shared_device_with;
    else raise exception 'FAIL: shared_device_with=%', q.shared_device_with; end if;
end $$;


\echo '=== TEST 13: an explicit image hides itself and earns a strike ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_ci uuid; r jsonb; v_thresh numeric; n_before integer; n_after integer;
begin
  select nsfw_threshold into v_thresh from public.anti_cheat_config;
  delete from public.user_strikes where user_id = 'b2000000-0000-4000-a000-000000000b01';
  n_before := public.live_strike_count('b2000000-0000-4000-a000-000000000b01');

  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values ('b2000000-0000-4000-a000-000000000b01', v_pool, 'p/b01/nsfw.jpg', 'p/b01/nsfw.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date - 8)
  returning id into v_ci;

  -- The SCORE is stubbed here: no classifier is wired (see the migration
  -- header). What is under test is everything the score triggers.
  r := public.complete_check_in_image(v_ci, 'p/b01/nsfw.jpg', 'ffff6666', 0.2, null, null,
        v_thresh + 0.05);

  if (r->>'nsfw')::boolean then raise notice 'PASS: over the threshold is treated as explicit';
  else raise exception 'FAIL: %', r; end if;

  if not (select is_verified from public.check_ins where id = v_ci)
    then raise notice 'PASS: hidden immediately rather than waiting for a queue';
    else raise exception 'FAIL: still visible'; end if;

  n_after := public.live_strike_count('b2000000-0000-4000-a000-000000000b01');
  if n_after = n_before + 1
    then raise notice 'PASS: and it earns a strike without a human';
    else raise exception 'FAIL: % then %', n_before, n_after; end if;
end $$;


\echo '=== TEST 14: a score under the threshold changes nothing ==='
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_ci uuid; r jsonb; v_thresh numeric; n_before integer;
begin
  select nsfw_threshold into v_thresh from public.anti_cheat_config;
  n_before := public.live_strike_count('b2000000-0000-4000-a000-000000000b01');

  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date)
  values ('b2000000-0000-4000-a000-000000000b01', v_pool, 'p/b01/ok.jpg', 'p/b01/ok.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date - 9)
  returning id into v_ci;

  r := public.complete_check_in_image(v_ci, 'p/b01/ok.jpg', 'aaaa7777', 0.2, null, null,
        v_thresh - 0.3);

  if not (r->>'nsfw')::boolean
     and (select is_verified from public.check_ins where id = v_ci)
     and public.live_strike_count('b2000000-0000-4000-a000-000000000b01') = n_before
    then raise notice 'PASS: published, no strike — the threshold is a threshold';
    else raise exception 'FAIL: %', r; end if;
end $$;


\echo '=== TEST 15: a client can read its own strikes and write none ==='
set local role authenticated;
select set_config('request.jwt.claims','{"sub":"b2000000-0000-4000-a000-000000000b01","role":"authenticated"}',true);
do $$
declare r jsonb; ok boolean;
begin
  r := public.my_strikes();
  if (r->>'ok')::boolean and r ? 'strikes' and r ? 'limit' and r ? 'history'
    then raise notice 'PASS: my_strikes tells you where you stand';
    else raise exception 'FAIL: %', r; end if;

  begin
    insert into public.user_strikes (user_id, reason, expires_at)
    values ('b2000000-0000-4000-a000-000000000b01', 'self serve', now() + interval '1 day');
    raise exception 'FAIL: a client wrote its own strike row';
  exception
    when insufficient_privilege then raise notice 'PASS: the strike ledger is not client-writable';
    when others then
      if sqlstate = '42501' then raise notice 'PASS: the strike ledger is not client-writable';
      else raise; end if;
  end;

  begin
    perform public.record_strike('b2000000-0000-4000-a000-000000000a01', 'spite', null, null);
    raise exception 'FAIL: a client issued a strike against someone else';
  exception
    when insufficient_privilege then raise notice 'PASS: record_strike is service-role only';
    when others then
      if sqlstate = '42501' then raise notice 'PASS: record_strike is service-role only';
      else raise; end if;
  end;
end $$;
reset role;


\echo '=== TEST 16: you cannot see another member strike record ==='
set local role authenticated;
select set_config('request.jwt.claims','{"sub":"b2000000-0000-4000-a000-000000000b01","role":"authenticated"}',true);
do $$
declare n integer;
begin
  select count(*) into n from public.user_strikes
   where user_id = 'b2000000-0000-4000-a000-000000000a01';
  if n = 0 then raise notice 'PASS: another member strikes are invisible';
  else raise exception 'FAIL: saw % rows', n; end if;
end $$;

select set_config('request.jwt.claims','{"sub":"b2000000-0000-4000-a000-000000000c01","role":"authenticated"}',true);
do $$
declare n integer;
begin
  select count(*) into n from public.user_strikes
   where user_id = 'b2000000-0000-4000-a000-000000000a01';
  if n > 0 then raise notice 'PASS: a moderator can see them (% rows)', n;
  else raise exception 'FAIL: moderator saw nothing'; end if;
end $$;
reset role;


\echo '=== TEST 17: the worker does not wipe the EXIF that submit recorded ==='
-- Regression. The first version of complete_check_in_image computed the EXIF
-- verdict from its own argument, which the worker always passes as null — so
-- every honest check-in came out labelled "none" even though the device had
-- supplied camera tags at submit time.
reset role;
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_ci uuid; r jsonb; v_verdict text; v_exif jsonb;
begin
  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                exif, client_captured_at, checkin_date)
  values ('b2000000-0000-4000-a000-000000000a01', v_pool, 'p/a01/exif.jpg', 'p/a01/exif.jpg',
          'pending', '{"Make":"OnePlus","Model":"CPH2447"}'::jsonb,
          now(), (now() at time zone 'Asia/Kolkata')::date - 15)
  returning id into v_ci;

  -- Exactly what the worker sends: no EXIF argument at all.
  r := public.complete_check_in_image(v_ci, 'p/a01/exif.jpg', 'exifkeep', 0.2, null, null, null);

  select exif_verdict, exif into v_verdict, v_exif from public.check_ins where id = v_ci;
  if v_verdict = 'camera'
    then raise notice 'PASS: the stored claim still decides the verdict';
    else raise exception 'FAIL: verdict=%', v_verdict; end if;

  if v_exif->>'Make' = 'OnePlus'
    then raise notice 'PASS: and the claim itself is not overwritten';
    else raise exception 'FAIL: exif=%', v_exif; end if;
end $$;


\echo '=== TEST 18: replacing an old row does not make it count as earlier ==='
-- find_near_duplicate used to order by created_at. A replacement keeps the
-- original created_at, so swapping an ancient row for a reused photo would
-- have let it pose as the ORIGINAL rather than the copy — and the copy would
-- have been the one left published.
reset role;
do $$
declare
  v_pool uuid := 'b2007001-0000-4000-a000-00000000700a';
  v_old uuid; v_new uuid; m record;
begin
  -- Created long ago, but only just re-submitted.
  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                phash, image_sha256, client_captured_at, checkin_date,
                                created_at, server_received_at)
  values ('b2000000-0000-4000-a000-000000000a01', v_pool, 'p/a01/stale.jpg', 'p/a01/stale.jpg',
          'ready', 555000111::bigint, 'stale111', now(),
          (now() at time zone 'Asia/Kolkata')::date - 30,
          now() - interval '30 days', now())
  returning id into v_old;

  -- Received a minute BEFORE that replacement landed.
  insert into public.check_ins (user_id, pool_id, image_path, raw_path, image_status,
                                client_captured_at, checkin_date, created_at, server_received_at)
  values ('b2000000-0000-4000-a000-000000000b01', v_pool, 'p/b01/first.jpg', 'p/b01/first.jpg',
          'pending', now(), (now() at time zone 'Asia/Kolkata')::date - 29,
          now(), now() - interval '1 minute')
  returning id into v_new;

  select * into m from public.find_near_duplicate(v_new, (555000111::bigint # 3::bigint));
  if m.match_id is null
    then raise notice 'PASS: a row received later cannot be the earlier one';
    else raise exception 'FAIL: matched % which arrived after', m.match_id; end if;

  -- Sanity: with the arrival order the other way round, it DOES match, so the
  -- assertion above is not passing for want of a candidate.
  update public.check_ins set server_received_at = now() - interval '2 minutes'
   where id = v_old;
  select * into m from public.find_near_duplicate(v_new, (555000111::bigint # 3::bigint));
  if m.match_id = v_old and m.distance = 2
    then raise notice 'PASS: and it matches once it genuinely is earlier (d=2)';
    else raise exception 'FAIL: match=% d=%', m.match_id, m.distance; end if;
end $$;

rollback;
