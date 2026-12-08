-- ============================================================================
-- CONQR MONEY OUT — TESTS (F5.8 payouts, F5.9 refunds)
--
-- These decide whether real money leaves correctly. The assertion that matters
-- most is the conservation one, repeated for all three payout rules:
--
--     sum(net payouts) + platform fee + GST = the pot, to the paisa
--
-- A rounding bug here is money invented or money vanished, so every rule is
-- checked against an awkward pot (₹1,000 over 3 people) rather than a tidy one.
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
from (values ('b5000000-0000-4000-a000-000000000a01'::uuid,'918400000001'),  -- winner
             ('b5000000-0000-4000-a000-000000000b01'::uuid,'918400000002'),  -- second
             ('b5000000-0000-4000-a000-000000000c01'::uuid,'918400000003'),  -- third
             ('b5000000-0000-4000-a000-000000000d01'::uuid,'918400000004')   -- eliminated
     ) as u(id, phone);

update public.users set username = 'mo_first'  where id = 'b5000000-0000-4000-a000-000000000a01';
update public.users set username = 'mo_second' where id = 'b5000000-0000-4000-a000-000000000b01';
update public.users set username = 'mo_third'  where id = 'b5000000-0000-4000-a000-000000000c01';
update public.users set username = 'mo_out'    where id = 'b5000000-0000-4000-a000-000000000d01';

-- ₹250 each from four people = a ₹1,000 pot that does not divide tidily.
insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
  check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone,payout_rule)
values ('b5007001-0000-4000-a000-00000000700a','Payout Pool','🏆','b5000000-0000-4000-a000-000000000a01',
  'custom', now()-interval '30 days', now()-interval '1 day', 18, 250, 50, 'active','MOT001','Asia/Kolkata',
  'winner_takes_all');

insert into public.pool_members (user_id,pool_id,status,current_streak,compliance_pct,fines_paid,joined_at)
values
 ('b5000000-0000-4000-a000-000000000a01','b5007001-0000-4000-a000-00000000700a','active', 30, 100.0, 0, now()-interval '30 days'),
 ('b5000000-0000-4000-a000-000000000b01','b5007001-0000-4000-a000-00000000700a','active', 20,  80.0, 0, now()-interval '30 days'),
 ('b5000000-0000-4000-a000-000000000c01','b5007001-0000-4000-a000-00000000700a','active', 10,  40.0, 50, now()-interval '30 days'),
 ('b5000000-0000-4000-a000-000000000d01','b5007001-0000-4000-a000-00000000700a','eliminated', 0, 10.0, 0, now()-interval '30 days');

insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider,settled_at)
select pm.user_id, pm.pool_id, 250,'deposit','succeeded',
       pm.pool_id::text||':'||pm.user_id::text||':deposit','simulator', now()
from public.pool_members pm where pm.pool_id='b5007001-0000-4000-a000-00000000700a';

select public.recalc_pool_pot('b5007001-0000-4000-a000-00000000700a');


\echo '=== TEST 1: the pot is what the ledger says, not a counter ==='
do $$
declare v_pot numeric;
begin
  select total_pot into v_pot from public.pools where id='b5007001-0000-4000-a000-00000000700a';
  if v_pot = 1000 then raise notice 'PASS: pot is 1000 from four settled deposits';
  else raise exception 'FAIL: pot=%', v_pot; end if;
end $$;


\echo '=== TEST 2: the eliminated member is ranked last and cannot win ==='
do $$
declare r record; v_elig integer;
begin
  select * into r from public.pool_final_ranking('b5007001-0000-4000-a000-00000000700a')
   where user_id='b5000000-0000-4000-a000-000000000d01';
  if not r.eligible then raise notice 'PASS: eliminated is marked ineligible';
  else raise exception 'FAIL: eliminated is eligible'; end if;

  if r.rnk = 4 then raise notice 'PASS: and ranked below everyone who can win';
  else raise exception 'FAIL: rank=%', r.rnk; end if;

  select count(*) into v_elig from public.pool_final_ranking('b5007001-0000-4000-a000-00000000700a')
   where eligible;
  if v_elig = 3 then raise notice 'PASS: three eligible members';
  else raise exception 'FAIL: % eligible', v_elig; end if;
end $$;


\echo '=== TEST 3: CONSERVATION — winner takes all ==='
do $$
declare
  v_pool uuid := 'b5007001-0000-4000-a000-00000000700a';
  v_pot numeric; v_net numeric; r jsonb; v_sum numeric; v_win numeric;
begin
  r := public.settle_pool_payouts(v_pool);
  if (r->>'ok')::boolean then raise notice 'PASS: settled — %', r;
  else raise exception 'FAIL: %', r; end if;

  select total_pot into v_pot from public.pools where id = v_pool;
  select coalesce(sum(net_amount),0) into v_net from public.pool_results where pool_id = v_pool;

  -- THE assertion. Everything that left the pot must be accounted for.
  v_sum := v_net + (r->>'platform_fee')::numeric + (r->>'gst')::numeric;
  if v_sum = v_pot
    then raise notice 'PASS: % net + % fee + % gst = % pot, exactly',
      v_net, r->>'platform_fee', r->>'gst', v_pot;
    else raise exception 'FAIL: % <> % (off by %)', v_sum, v_pot, v_pot - v_sum; end if;

  -- And it went to exactly one person.
  if (r->>'winners')::int = 1 then raise notice 'PASS: winner_takes_all paid one person';
  else raise exception 'FAIL: % winners', r->>'winners'; end if;

  select net_amount into v_win from public.pool_results
   where pool_id=v_pool and user_id='b5000000-0000-4000-a000-000000000a01';
  if v_win = 941.00
    then raise notice 'PASS: the winner nets 941.00 of a 1000 pot (5%% fee + 18%% GST on it)';
    else raise exception 'FAIL: winner got %', v_win; end if;
end $$;


\echo '=== TEST 4: the losers are recorded, with a reason, and paid nothing ==='
do $$
declare v_pool uuid := 'b5007001-0000-4000-a000-00000000700a'; n integer; v_reason text;
begin
  select count(*) into n from public.pool_results where pool_id = v_pool;
  if n = 4 then raise notice 'PASS: all four members are in the frozen result';
  else raise exception 'FAIL: % rows', n; end if;

  select reason into v_reason from public.pool_results
   where pool_id = v_pool and user_id='b5000000-0000-4000-a000-000000000d01';
  if v_reason = 'eliminated' then raise notice 'PASS: the eliminated member is told why';
  else raise exception 'FAIL: reason=%', v_reason; end if;

  select count(*) into n from public.transactions
   where pool_id = v_pool and transaction_type='payout';
  if n = 1 then raise notice 'PASS: one payout transaction, not four';
  else raise exception 'FAIL: % payout rows', n; end if;
end $$;


\echo '=== TEST 5: a payout is queued PENDING, never auto-sent ==='
do $$
declare v_pool uuid := 'b5007001-0000-4000-a000-00000000700a'; t public.transactions%rowtype;
begin
  select * into t from public.transactions
   where pool_id=v_pool and transaction_type='payout';
  if t.status = 'pending' and t.settled_at is null
    then raise notice 'PASS: queued pending — the engine writes, a worker sends';
    else raise exception 'FAIL: status=% settled=%', t.status, t.settled_at; end if;
end $$;


\echo '=== TEST 6: settling twice cannot pay anyone twice ==='
do $$
declare v_pool uuid := 'b5007001-0000-4000-a000-00000000700a'; r jsonb; n integer; v_total numeric;
begin
  r := public.settle_pool_payouts(v_pool);
  if (r->>'already_settled')::boolean then raise notice 'PASS: the second settle is a no-op';
  else raise exception 'FAIL: %', r; end if;

  select count(*), coalesce(sum(amount),0) into n, v_total from public.transactions
   where pool_id=v_pool and transaction_type='payout';
  if n = 1 and v_total = 941.00
    then raise notice 'PASS: still one payout of 941.00';
    else raise exception 'FAIL: % rows totalling %', n, v_total; end if;

  select count(*) into n from public.transactions
   where pool_id=v_pool and transaction_type='platform_fee';
  if n = 1 then raise notice 'PASS: and one platform fee row, not two';
  else raise exception 'FAIL: % fee rows', n; end if;
end $$;


\echo '=== TEST 7: a payout with nowhere to go waits, and does not fail ==='
do $$
declare v_pool uuid := 'b5007001-0000-4000-a000-00000000700a'; r jsonb; t public.transactions%rowtype;
begin
  r := public.disburse_payouts(10);
  if (r->>'awaiting_destination')::int >= 1
    then raise notice 'PASS: held, awaiting a destination';
    else raise exception 'FAIL: %', r; end if;

  select * into t from public.transactions where pool_id=v_pool and transaction_type='payout';
  if t.status = 'pending' and t.failure_reason = 'no_payout_destination'
    then raise notice 'PASS: still pending, with an honest reason — not a failure';
    else raise exception 'FAIL: status=% reason=%', t.status, t.failure_reason; end if;
end $$;


\echo '=== TEST 8: a member adds a UPI id, and bad ones are refused ==='
set local role authenticated;
select set_config('request.jwt.claims','{"sub":"b5000000-0000-4000-a000-000000000a01","role":"authenticated"}',true);
do $$
declare r jsonb;
begin
  r := public.add_payout_destination('upi', 'not-a-upi-handle');
  if r->>'error' = 'bad_upi_handle' then raise notice 'PASS: a malformed UPI handle is refused';
  else raise exception 'FAIL: %', r; end if;

  r := public.add_payout_destination('card', 'x@ybl');
  if r->>'error' = 'bad_kind' then raise notice 'PASS: a card is not a payout destination';
  else raise exception 'FAIL: %', r; end if;

  r := public.add_payout_destination('upi', 'avanish@ybl', 'Main');
  if (r->>'ok')::boolean and (r->>'is_default')::boolean
    then raise notice 'PASS: the first destination becomes the default';
    else raise exception 'FAIL: %', r; end if;
end $$;
reset role;


\echo '=== TEST 9: the money actually moves, through the real event path ==='
do $$
declare
  v_pool uuid := 'b5007001-0000-4000-a000-00000000700a';
  v_id uuid; r jsonb; t public.transactions%rowtype;
begin
  r := public.disburse_payouts(10);
  if (r->>'ready')::int = 1 then raise notice 'PASS: dispatched now there is a destination';
  else raise exception 'FAIL: %', r; end if;

  select id into v_id from public.transactions
   where pool_id=v_pool and transaction_type='payout';

  r := public.simulate_payout(v_id, 'success');
  if (r->>'ok')::boolean and r->>'outcome' = 'succeeded'
    then raise notice 'PASS: settled through apply_payment_event, not around it';
    else raise exception 'FAIL: %', r; end if;

  select * into t from public.transactions where id = v_id;
  if t.status='succeeded' and t.settled_at is not null and t.utr_number is not null
    then raise notice 'PASS: succeeded, with a UTR to trace it';
    else raise exception 'FAIL: status=% utr=%', t.status, t.utr_number; end if;
end $$;


\echo '=== TEST 10: a replayed payout webhook is a no-op ==='
do $$
declare
  v_pool uuid := 'b5007001-0000-4000-a000-00000000700a';
  v_id uuid; r jsonb; v_before numeric; v_after numeric;
begin
  select id into v_id from public.transactions
   where pool_id=v_pool and transaction_type='payout';
  select coalesce(sum(amount),0) into v_before from public.transactions
   where pool_id=v_pool and transaction_type='payout' and status='succeeded';

  r := public.simulate_payout(v_id, 'success');
  select coalesce(sum(amount),0) into v_after from public.transactions
   where pool_id=v_pool and transaction_type='payout' and status='succeeded';

  if v_before = v_after
    then raise notice 'PASS: sending it again moved no additional money';
    else raise exception 'FAIL: % then %', v_before, v_after; end if;
end $$;


\echo '=== TEST 11: a late failure cannot un-send a settled payout ==='
do $$
declare
  v_pool uuid := 'b5007001-0000-4000-a000-00000000700a'; v_id uuid; r jsonb; v_status text;
begin
  select id into v_id from public.transactions
   where pool_id=v_pool and transaction_type='payout';
  r := public.simulate_payout(v_id, 'fail');
  select status into v_status from public.transactions where id = v_id;
  if v_status = 'succeeded'
    then raise notice 'PASS: terminal is terminal';
    else raise exception 'FAIL: a late failure changed it to %', v_status; end if;
end $$;


\echo '=== TEST 12: a REVERSED payout is money coming back, and re-queues ==='
do $$
declare
  v_pool uuid := 'b5007001-0000-4000-a000-00000000700a'; v_id uuid; r jsonb; t public.transactions%rowtype;
begin
  select id into v_id from public.transactions
   where pool_id=v_pool and transaction_type='payout';
  r := public.simulate_payout(v_id, 'reversed');
  if r->>'outcome' = 'reversed' then raise notice 'PASS: a Route reversal is handled';
  else raise exception 'FAIL: %', r; end if;

  select * into t from public.transactions where id = v_id;
  if t.status='pending' and t.settled_at is null and t.provider_order_id is null
    then raise notice 'PASS: back to pending, ready to send somewhere that works';
    else raise exception 'FAIL: status=% order=%', t.status, t.provider_order_id; end if;
end $$;


\echo '=== TEST 13: an inbound event cannot settle an outbound transaction ==='
do $$
declare
  v_pool uuid := 'b5007001-0000-4000-a000-00000000700a';
  v_id uuid; v_cfg public.payment_config%rowtype; v_body text; v_sig text; r jsonb;
begin
  select * into v_cfg from public.payment_config where provider='simulator';
  perform public.disburse_payouts(10);
  select id into v_id from public.transactions
   where pool_id=v_pool and transaction_type='payout';

  -- Forge a payment.captured against the payout's order. If this settled, a
  -- fake inbound event would mark money as sent that never left.
  v_body := jsonb_build_object(
    'id', 'evt_forge_1', 'event', 'payment.captured',
    'payload', jsonb_build_object(
      'order_id', (select provider_order_id from public.transactions where id=v_id),
      'payment_id', 'pay_forged')
  )::text;
  v_sig := encode(extensions.hmac(v_body, v_cfg.webhook_secret, 'sha256'), 'hex');

  r := public.apply_payment_event(v_body, v_sig, 'simulator');
  if r->>'error' = 'direction_mismatch'
    then raise notice 'PASS: refused — an inbound event cannot settle a payout';
    else raise exception 'FAIL: %', r; end if;

  if (select status from public.transactions where id=v_id) = 'pending'
    then raise notice 'PASS: and the payout is untouched';
    else raise exception 'FAIL: it was settled'; end if;
end $$;


\echo '=== TEST 14: CONSERVATION — top 3 split, on an awkward pot ==='
do $$
declare
  v_pool uuid := 'b5007002-0000-4000-a000-00000000700b';
  v_pot numeric; v_net numeric; r jsonb;
begin
  insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
    check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone,payout_rule)
  values (v_pool,'Split Pool','🥉','b5000000-0000-4000-a000-000000000a01','custom',
    now()-interval '30 days', now()-interval '1 day', 18, 250, 50, 'active','MOT002','Asia/Kolkata',
    'top_3_split');

  insert into public.pool_members (user_id,pool_id,status,current_streak,compliance_pct,joined_at)
  values
   ('b5000000-0000-4000-a000-000000000a01',v_pool,'active',30,100.0, now()-interval '30 days'),
   ('b5000000-0000-4000-a000-000000000b01',v_pool,'active',20, 80.0, now()-interval '30 days'),
   ('b5000000-0000-4000-a000-000000000c01',v_pool,'active',10, 40.0, now()-interval '30 days');

  insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider,settled_at)
  select pm.user_id, v_pool, 333.33,'deposit','succeeded',
         v_pool::text||':'||pm.user_id::text||':deposit','simulator', now()
  from public.pool_members pm where pm.pool_id=v_pool;

  perform public.recalc_pool_pot(v_pool);
  r := public.settle_pool_payouts(v_pool);

  select total_pot into v_pot from public.pools where id=v_pool;
  select coalesce(sum(net_amount),0) into v_net from public.pool_results where pool_id=v_pool;

  if v_net + (r->>'platform_fee')::numeric + (r->>'gst')::numeric = v_pot
    then raise notice 'PASS: % net + fee + gst = % pot, exactly', v_net, v_pot;
    else raise exception 'FAIL: off by %',
      v_pot - (v_net + (r->>'platform_fee')::numeric + (r->>'gst')::numeric); end if;

  if (r->>'winners')::int = 3 then raise notice 'PASS: three people paid';
  else raise exception 'FAIL: % winners', r->>'winners'; end if;

  -- Ordering must follow the ranking, not chance.
  if (select net_amount from public.pool_results where pool_id=v_pool and user_id='b5000000-0000-4000-a000-000000000a01')
   > (select net_amount from public.pool_results where pool_id=v_pool and user_id='b5000000-0000-4000-a000-000000000b01')
   and (select net_amount from public.pool_results where pool_id=v_pool and user_id='b5000000-0000-4000-a000-000000000b01')
   > (select net_amount from public.pool_results where pool_id=v_pool and user_id='b5000000-0000-4000-a000-000000000c01')
    then raise notice 'PASS: 1st > 2nd > 3rd';
    else raise exception 'FAIL: the split is out of order'; end if;
end $$;


\echo '=== TEST 15: a 3-way split with only 2 eligible strands nothing ==='
do $$
declare
  v_pool uuid := 'b5007003-0000-4000-a000-00000000700c';
  v_pot numeric; v_net numeric; r jsonb;
begin
  insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
    check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone,payout_rule)
  values (v_pool,'Short Split','🥈','b5000000-0000-4000-a000-000000000a01','custom',
    now()-interval '30 days', now()-interval '1 day', 18, 250, 50, 'active','MOT003','Asia/Kolkata',
    'top_3_split');

  insert into public.pool_members (user_id,pool_id,status,current_streak,compliance_pct,joined_at)
  values
   ('b5000000-0000-4000-a000-000000000a01',v_pool,'active',30,100.0, now()-interval '30 days'),
   ('b5000000-0000-4000-a000-000000000b01',v_pool,'active',20, 80.0, now()-interval '30 days'),
   ('b5000000-0000-4000-a000-000000000d01',v_pool,'eliminated',0,10.0, now()-interval '30 days');

  insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider,settled_at)
  select pm.user_id, v_pool, 250,'deposit','succeeded',
         v_pool::text||':'||pm.user_id::text||':deposit','simulator', now()
  from public.pool_members pm where pm.pool_id=v_pool;

  perform public.recalc_pool_pot(v_pool);
  r := public.settle_pool_payouts(v_pool);

  select total_pot into v_pot from public.pools where id=v_pool;
  select coalesce(sum(net_amount),0) into v_net from public.pool_results where pool_id=v_pool;

  if v_net + (r->>'platform_fee')::numeric + (r->>'gst')::numeric = v_pot
    then raise notice 'PASS: the whole 750 pot is distributed across 2 eligible, nothing stranded';
    else raise exception 'FAIL: pot=% net=% fee=% gst=%',
      v_pot, v_net, r->>'platform_fee', r->>'gst'; end if;
end $$;


\echo '=== TEST 16: CONSERVATION — proportional, and a zero-compliance pool ==='
do $$
declare
  v_pool uuid := 'b5007004-0000-4000-a000-00000000700d';
  v_zero uuid := 'b5007005-0000-4000-a000-00000000700e';
  v_pot numeric; v_net numeric; r jsonb; a numeric; b numeric;
begin
  insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
    check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone,payout_rule)
  values (v_pool,'Proportional','⚖️','b5000000-0000-4000-a000-000000000a01','custom',
    now()-interval '30 days', now()-interval '1 day', 18, 250, 50, 'active','MOT004','Asia/Kolkata',
    'proportional');

  insert into public.pool_members (user_id,pool_id,status,current_streak,compliance_pct,joined_at)
  values
   ('b5000000-0000-4000-a000-000000000a01',v_pool,'active',30,100.0, now()-interval '30 days'),
   ('b5000000-0000-4000-a000-000000000b01',v_pool,'active',10, 50.0, now()-interval '30 days');

  insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider,settled_at)
  select pm.user_id, v_pool, 500,'deposit','succeeded',
         v_pool::text||':'||pm.user_id::text||':deposit','simulator', now()
  from public.pool_members pm where pm.pool_id=v_pool;

  perform public.recalc_pool_pot(v_pool);
  r := public.settle_pool_payouts(v_pool);

  select total_pot into v_pot from public.pools where id=v_pool;
  select coalesce(sum(net_amount),0) into v_net from public.pool_results where pool_id=v_pool;
  if v_net + (r->>'platform_fee')::numeric + (r->>'gst')::numeric = v_pot
    then raise notice 'PASS: proportional conserves the pot too';
    else raise exception 'FAIL: off by %',
      v_pot - (v_net + (r->>'platform_fee')::numeric + (r->>'gst')::numeric); end if;

  select net_amount into a from public.pool_results where pool_id=v_pool and user_id='b5000000-0000-4000-a000-000000000a01';
  select net_amount into b from public.pool_results where pool_id=v_pool and user_id='b5000000-0000-4000-a000-000000000b01';
  if round(a / nullif(b,0), 1) = 2.0
    then raise notice 'PASS: 100%% compliance gets twice what 50%% gets';
    else raise exception 'FAIL: % vs % (ratio %)', a, b, round(a/nullif(b,0),2); end if;

  -- Everyone at zero compliance would divide by nothing. It must not pay no one.
  insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
    check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone,payout_rule)
  values (v_zero,'All Zero','0️⃣','b5000000-0000-4000-a000-000000000a01','custom',
    now()-interval '30 days', now()-interval '1 day', 18, 250, 50, 'active','MOT005','Asia/Kolkata',
    'proportional');
  insert into public.pool_members (user_id,pool_id,status,current_streak,compliance_pct,joined_at)
  values
   ('b5000000-0000-4000-a000-000000000a01',v_zero,'active',0,0.0, now()-interval '30 days'),
   ('b5000000-0000-4000-a000-000000000b01',v_zero,'active',0,0.0, now()-interval '30 days');
  insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider,settled_at)
  select pm.user_id, v_zero, 100,'deposit','succeeded',
         v_zero::text||':'||pm.user_id::text||':deposit','simulator', now()
  from public.pool_members pm where pm.pool_id=v_zero;
  perform public.recalc_pool_pot(v_zero);
  r := public.settle_pool_payouts(v_zero);

  select total_pot into v_pot from public.pools where id=v_zero;
  select coalesce(sum(net_amount),0) into v_net from public.pool_results where pool_id=v_zero;
  if (r->>'winners')::int = 2
     and v_net + (r->>'platform_fee')::numeric + (r->>'gst')::numeric = v_pot
    then raise notice 'PASS: all-zero compliance falls back to an equal split, pot conserved';
    else raise exception 'FAIL: %', r; end if;
end $$;


\echo '=== TEST 17: completing a pool settles it, through the engine ==='
do $$
declare
  v_pool uuid := 'b5007006-0000-4000-a000-00000000700f';
  n integer; v_status public.pool_status;
begin
  insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
    check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone,payout_rule)
  values (v_pool,'Engine Pool','⚙️','b5000000-0000-4000-a000-000000000a01','custom',
    now()-interval '30 days', now()-interval '1 day', 18, 250, 50, 'active','MOT006','Asia/Kolkata',
    'winner_takes_all');
  insert into public.pool_members (user_id,pool_id,status,current_streak,compliance_pct,joined_at)
  values
   ('b5000000-0000-4000-a000-000000000a01',v_pool,'active',30,100.0, now()-interval '30 days'),
   ('b5000000-0000-4000-a000-000000000b01',v_pool,'active',10, 50.0, now()-interval '30 days');
  insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider,settled_at)
  select pm.user_id, v_pool, 250,'deposit','succeeded',
         v_pool::text||':'||pm.user_id::text||':deposit','simulator', now()
  from public.pool_members pm where pm.pool_id=v_pool;
  perform public.recalc_pool_pot(v_pool);

  perform public.complete_pool(v_pool, 'ended', (now() at time zone 'Asia/Kolkata')::date);

  select status into v_status from public.pools where id=v_pool;
  if v_status = 'completed' then raise notice 'PASS: the pool is completed';
  else raise exception 'FAIL: status=%', v_status; end if;

  select count(*) into n from public.pool_results where pool_id=v_pool;
  if n = 2 then raise notice 'PASS: completing it settled the result — no separate step';
  else raise exception 'FAIL: % results', n; end if;

  select count(*) into n from public.transactions
   where pool_id=v_pool and transaction_type='payout' and status='pending';
  if n = 1 then raise notice 'PASS: and queued the payout';
  else raise exception 'FAIL: % pending payouts', n; end if;
end $$;


\echo '=== TEST 18: REFUNDS — a cancelled pool returns every rupee, no fee ==='
do $$
declare
  v_pool uuid := 'b5007007-0000-4000-a000-000000007010';
  r jsonb; v_in numeric; v_out numeric; n integer;
begin
  insert into public.pools (id,name,emoji,creator_id,challenge_type,start_date,end_date,
    check_in_deadline_utc,buy_in_amount,fine_amount,status,invite_code,timezone)
  values (v_pool,'Doomed Pool','💀','b5000000-0000-4000-a000-000000000a01','custom',
    now()-interval '1 day', now()+interval '29 days', 18, 300, 50, 'pending','MOT007','Asia/Kolkata');
  insert into public.pool_members (user_id,pool_id,status,joined_at)
  values ('b5000000-0000-4000-a000-000000000a01',v_pool,'pending', now()-interval '2 days');

  insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider,settled_at)
  values ('b5000000-0000-4000-a000-000000000a01',v_pool,300,'deposit','succeeded',
          v_pool::text||':a01:deposit','simulator', now());
  -- An unpaid fine from before the cancellation.
  insert into public.transactions (user_id,pool_id,amount,transaction_type,status,idempotency_key,provider)
  values ('b5000000-0000-4000-a000-000000000a01',v_pool,50,'fine','pending',
          v_pool::text||':a01:fine','simulator');

  r := public.refund_pool(v_pool, 'not_enough_members');
  if (r->>'ok')::boolean and (r->>'refunds')::int = 1
    then raise notice 'PASS: refunded — %', r;
    else raise exception 'FAIL: %', r; end if;

  select sum(amount) into v_in from public.transactions
   where pool_id=v_pool and transaction_type in ('deposit','fine') and status='succeeded';
  select sum(amount) into v_out from public.transactions
   where pool_id=v_pool and transaction_type='refund';
  if v_in = v_out then raise notice 'PASS: % in, % back out — in full', v_in, v_out;
  else raise exception 'FAIL: % in vs % out', v_in, v_out; end if;

  select count(*) into n from public.transactions
   where pool_id=v_pool and transaction_type='platform_fee';
  if n = 0 then raise notice 'PASS: no platform fee on a pool that never ran';
  else raise exception 'FAIL: % fee rows', n; end if;

  select count(*) into n from public.transactions
   where pool_id=v_pool and transaction_type='fine' and status='written_off';
  if n = 1 then raise notice 'PASS: the pending fine is written off, not collected';
  else raise exception 'FAIL: % written off', n; end if;
end $$;


\echo '=== TEST 19: refunding twice does not refund twice ==='
do $$
declare
  v_pool uuid := 'b5007007-0000-4000-a000-000000007010'; r jsonb; n integer; v_total numeric;
begin
  r := public.refund_pool(v_pool, 'not_enough_members');
  select count(*), coalesce(sum(amount),0) into n, v_total from public.transactions
   where pool_id=v_pool and transaction_type='refund';
  if n = 1 and v_total = 300
    then raise notice 'PASS: still one refund of 300';
    else raise exception 'FAIL: % refunds totalling %', n, v_total; end if;
end $$;


\echo '=== TEST 20: the estimate a member reads IS the amount they are paid ==='
-- The whole reason pool_final_ranking and compute_pool_payouts exist. The
-- wallet used to carry its own copy of the ranking and its own copy of the
-- fee maths; two copies drift, and the drift means quoting somebody one
-- number and paying them another.
set local role authenticated;
select set_config('request.jwt.claims','{"sub":"b5000000-0000-4000-a000-000000000a01","role":"authenticated"}',true);
do $$
declare v_est numeric; v_actual numeric;
begin
  select estimated_payout into v_est from public.my_pool_positions()
   where pool_id = 'b5007001-0000-4000-a000-00000000700a';

  select net_amount into v_actual from public.pool_results
   where pool_id = 'b5007001-0000-4000-a000-00000000700a'
     and user_id = 'b5000000-0000-4000-a000-000000000a01';

  if v_est = v_actual
    then raise notice 'PASS: quoted % and settled % — the same number from the same code', v_est, v_actual;
    else raise exception 'FAIL: quoted % but settled %', v_est, v_actual; end if;
end $$;
reset role;


\echo '=== TEST 21: a member sees their own result, and only their pools ==='
set local role authenticated;
select set_config('request.jwt.claims','{"sub":"b5000000-0000-4000-a000-000000000c01","role":"authenticated"}',true);
do $$
declare r jsonb;
begin
  r := public.my_pool_result('b5007001-0000-4000-a000-00000000700a');
  if (r->>'settled')::boolean and (r->>'final_rank')::int = 3 and (r->>'net')::numeric = 0
    then raise notice 'PASS: third place, paid nothing, and told so plainly';
    else raise exception 'FAIL: %', r; end if;
end $$;
reset role;


\echo '=== TEST 22: nobody can write their own money out ==='
set local role authenticated;
select set_config('request.jwt.claims','{"sub":"b5000000-0000-4000-a000-000000000c01","role":"authenticated"}',true);
do $$
declare n integer := 0;
begin
  if not has_function_privilege('authenticated','public.settle_pool_payouts(uuid)','execute') then n := n+1; end if;
  if not has_function_privilege('authenticated','public.refund_pool(uuid, text)','execute') then n := n+1; end if;
  if not has_function_privilege('authenticated','public.disburse_payouts(integer)','execute') then n := n+1; end if;
  if not has_function_privilege('authenticated','public.apply_payment_event(text, text, text)','execute') then n := n+1; end if;
  if not has_function_privilege('authenticated','public.pending_disbursements(integer)','execute') then n := n+1; end if;
  if n = 5 then raise notice 'PASS: settle, refund, disburse, settle-event and the queue are all service-role only';
  else raise exception 'FAIL: only % of 5 are locked', n; end if;

  begin
    insert into public.pool_results (pool_id, user_id, final_rank, eligible, reason, net_amount)
    values ('b5007001-0000-4000-a000-00000000700a','b5000000-0000-4000-a000-000000000c01',1,true,'self serve',9999);
    raise exception 'FAIL: a client wrote its own result row';
  exception
    when insufficient_privilege then raise notice 'PASS: the result table is not client-writable';
    when others then
      if sqlstate = '42501' then raise notice 'PASS: the result table is not client-writable';
      else raise; end if;
  end;
end $$;
reset role;


\echo '=== TEST 23: the books balance across every pool touched here ==='
do $$
declare bad integer;
begin
  -- For every settled pool: what went out plus the fee must equal the pot.
  select count(*) into bad
  from public.pools p
  where exists (select 1 from public.pool_results pr where pr.pool_id = p.id)
    and p.total_pot <> (
      coalesce((select sum(pr.net_amount) from public.pool_results pr where pr.pool_id = p.id), 0)
      + coalesce((select sum(t.amount) from public.transactions t
                   where t.pool_id = p.id and t.transaction_type = 'platform_fee'), 0)
    );
  if bad = 0 then raise notice 'PASS: every settled pool balances to the paisa';
  else raise exception 'FAIL: % pools do not balance', bad; end if;

  -- And no pool ever paid out more than it held.
  select count(*) into bad
  from public.pools p
  where coalesce((select sum(t.amount) from public.transactions t
                   where t.pool_id = p.id and t.transaction_type in ('payout','refund')), 0)
        > p.total_pot;
  if bad = 0 then raise notice 'PASS: no pool paid out more than its pot';
  else raise exception 'FAIL: % pools overpaid', bad; end if;
end $$;

rollback;
