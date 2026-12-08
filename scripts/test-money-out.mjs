#!/usr/bin/env node
/**
 * Money-out harness (F5.8, F5.9).
 *
 * The SQL suite proves the arithmetic and the state machine. This proves the
 * part only a real client can: that a winner, holding nothing but their own
 * JWT, can see what they won, say where to send it, and end up with the money
 * — and that they cannot reach any of the machinery that moves it.
 *
 * It mixes two voices deliberately, because production does:
 *   psql  = the engine and the worker (service role, no HTTP)
 *   REST  = the member, with a real access token
 *
 * It MUTATES the dev database (it completes a pool). Run `pnpm db:reset`
 * afterwards. Needs: supabase start, pnpm db:reset.
 *
 *   pnpm test:moneyout
 */
import { execSync, execFileSync } from 'node:child_process';

const status = JSON.parse(execSync('supabase status -o json', { encoding: 'utf8' }));
const url = status.API_URL;
const anon = status.ANON_KEY;

const POOL = '900d0001-0000-4000-a000-000000000001'; // 75 Hard Boyz, pot 2095
const AVANISH = '5eed0000-0000-4000-a000-000000000001';

let total = 0;
let fails = 0;
const check = (name, cond, extra = '') => {
  total++;
  console.log(`${cond ? 'PASS' : 'FAIL'}: ${name}${extra ? ' — ' + extra : ''}`);
  if (!cond) fails++;
};

/** The engine's voice: service role, straight at the database. */
function sql(q) {
  return execFileSync(
    'docker',
    ['exec', '-i', 'supabase_db_CONQR', 'psql', '-U', 'postgres', '-d', 'postgres', '-tAc', q],
    { encoding: 'utf8' },
  ).trim();
}

async function signIn(phone) {
  await fetch(`${url}/auth/v1/otp`, {
    method: 'POST',
    headers: { apikey: anon, 'content-type': 'application/json' },
    body: JSON.stringify({ phone }),
  });
  const r = await fetch(`${url}/auth/v1/verify`, {
    method: 'POST',
    headers: { apikey: anon, 'content-type': 'application/json' },
    body: JSON.stringify({ phone, token: '123456', type: 'sms' }),
  });
  const j = await r.json();
  if (!j.access_token) throw new Error('sign-in failed: ' + JSON.stringify(j).slice(0, 160));
  return j.access_token;
}

const rpc = async (jwt, fn, body) => {
  const r = await fetch(`${url}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { apikey: anon, authorization: `Bearer ${jwt}`, 'content-type': 'application/json' },
    body: JSON.stringify(body ?? {}),
  });
  return { status: r.status, body: await r.json().catch(() => null) };
};

const jwt = await signIn('919800000001');
const pot = Number(sql(`select total_pot from public.pools where id='${POOL}'`));
check('the seed pool holds a real pot', pot > 0, `₹${pot}`);

// ── The engine finishes the pool ──────────────────────────────────────────
sql(`select public.complete_pool('${POOL}', 'ended', (now() at time zone 'Asia/Kolkata')::date)`);

const settled = Number(sql(`select count(*) from public.pool_results where pool_id='${POOL}'`));
check('completing the pool froze a result for every member', settled > 0, `${settled} rows`);

const balance = sql(`
  select case when p.total_pot =
      coalesce((select sum(pr.net_amount) from public.pool_results pr where pr.pool_id=p.id),0)
    + coalesce((select sum(t.amount) from public.transactions t
                 where t.pool_id=p.id and t.transaction_type='platform_fee'),0)
    then 'balanced' else 'OFF' end
  from public.pools p where p.id='${POOL}'`);
check('net payouts + fee + GST = the pot, exactly', balance === 'balanced', balance);

const overpaid = sql(`
  select coalesce(sum(t.amount),0) > (select total_pot from public.pools where id='${POOL}')
  from public.transactions t
  where t.pool_id='${POOL}' and t.transaction_type in ('payout','refund')`);
check('the pool did not pay out more than it held', overpaid === 'f', `overpaid=${overpaid}`);

// ── The member, with nothing but a JWT ────────────────────────────────────
const res1 = await rpc(jwt, 'my_pool_result', { p_pool_id: POOL });
check('the member can read their own result', res1.body?.settled === true,
  JSON.stringify(res1.body).slice(0, 170));

const won = Number(res1.body?.net ?? 0);
check('and it names a rank out of the field',
  typeof res1.body?.final_rank === 'number' && res1.body.final_rank >= 1,
  `rank ${res1.body?.final_rank} of ${res1.body?.of}`);

// Only meaningful for the member who actually won.
if (won > 0) {
  check('the payout is queued, waiting on a destination',
    res1.body?.payout_status === 'pending' && res1.body?.awaiting_destination === true,
    `status=${res1.body?.payout_status} awaiting=${res1.body?.awaiting_destination}`);

  const sum1 = await rpc(jwt, 'my_wallet_summary');
  check('the wallet shows money in flight rather than a failure',
    Number(sum1.body?.awaiting_payout ?? 0) === won,
    `awaiting ₹${sum1.body?.awaiting_payout} vs won ₹${won}`);
  check('and has not yet counted it as won',
    Number(sum1.body?.won ?? 0) === 0, `won=₹${sum1.body?.won}`);

  // ── A member cannot reach the machinery ─────────────────────────────────
  for (const fn of ['settle_pool_payouts', 'refund_pool', 'disburse_payouts']) {
    const r = await rpc(jwt, fn, fn === 'refund_pool'
      ? { p_pool_id: POOL, p_reason: 'theft' }
      : fn === 'disburse_payouts' ? { p_limit: 10 } : { p_pool_id: POOL });
    check(`a member cannot call ${fn}`, r.status === 404 || r.status === 403,
      `HTTP ${r.status}`);
  }

  const bad = await rpc(jwt, 'add_payout_destination', { p_kind: 'upi', p_handle: 'nonsense' });
  check('a malformed UPI id is refused', bad.body?.error === 'bad_upi_handle',
    JSON.stringify(bad.body));

  const addR = await rpc(jwt, 'add_payout_destination',
    { p_kind: 'upi', p_handle: 'avanish@ybl', p_label: 'Main' });
  check('the member adds their UPI id', addR.body?.ok === true, JSON.stringify(addR.body));

  // ── The worker sends it ─────────────────────────────────────────────────
  const disb = JSON.parse(sql(`select public.disburse_payouts(20)`));
  check('the worker dispatches it now there is somewhere to send it',
    disb.ready >= 1, JSON.stringify(disb));

  const txnId = sql(`select id from public.transactions
    where pool_id='${POOL}' and transaction_type='payout' and user_id='${AVANISH}' limit 1`);

  const settle = await rpc(jwt, 'simulate_payout', { p_transaction_id: txnId, p_outcome: 'success' });
  check('it settles through the real event path', settle.body?.outcome === 'succeeded',
    JSON.stringify(settle.body).slice(0, 140));

  const utr = sql(`select coalesce(utr_number,'') from public.transactions where id='${txnId}'`);
  check('with a UTR to trace it', utr.length > 0, utr);

  const sum2 = await rpc(jwt, 'my_wallet_summary');
  check('the wallet now counts it as won', Number(sum2.body?.won ?? 0) === won,
    `won ₹${sum2.body?.won}`);
  check('and nothing is left in flight', Number(sum2.body?.awaiting_payout ?? 0) === 0,
    `awaiting ₹${sum2.body?.awaiting_payout}`);

  const led = await rpc(jwt, 'my_ledger', { p_filter: 'payouts', p_limit: 20, p_before: null });
  check('it appears in the payouts filter, which was empty by construction before',
    Array.isArray(led.body) && led.body.length >= 1,
    `${led.body?.length ?? 0} rows`);

  // Replay: the same webhook twice must not pay twice.
  await rpc(jwt, 'simulate_payout', { p_transaction_id: txnId, p_outcome: 'success' });
  const paid = Number(sql(`select coalesce(sum(amount),0) from public.transactions
    where pool_id='${POOL}' and transaction_type='payout' and status='succeeded'`));
  check('replaying the settlement pays nothing extra', paid === won, `₹${paid} vs ₹${won}`);
} else {
  console.log('NOTE: this seed login did not win; the payout half is covered by the SQL suite.');
}

// ── Refunds: a pool that never ran ────────────────────────────────────────
const PENDING_POOL = '900d0002-0000-4000-a000-000000000002';
sql(`insert into public.transactions
       (user_id, pool_id, amount, transaction_type, status, idempotency_key, provider, settled_at)
     values ('5eed0000-0000-4000-a000-000000000004','${PENDING_POOL}',199,'deposit','succeeded',
             '${PENDING_POOL}:sneha:deposit','simulator', now())
     on conflict (idempotency_key) do nothing`);
const ref = JSON.parse(sql(`select public.refund_pool('${PENDING_POOL}','not_enough_members')`));
check('cancelling a pool refunds every settled rupee', ref.refunds >= 1, JSON.stringify(ref));

const inOut = sql(`
  select case when
      coalesce((select sum(amount) from public.transactions
                where pool_id='${PENDING_POOL}' and transaction_type in ('deposit','fine')
                  and status='succeeded'),0)
    = coalesce((select sum(amount) from public.transactions
                where pool_id='${PENDING_POOL}' and transaction_type='refund'),0)
    then 'equal' else 'MISMATCH' end`);
check('in equals out, to the rupee', inOut === 'equal', inOut);

const feeRows = Number(sql(`select count(*) from public.transactions
  where pool_id='${PENDING_POOL}' and transaction_type='platform_fee'`));
check('and no platform fee on a pool that never ran', feeRows === 0, `${feeRows} fee rows`);

console.log(fails === 0 ? `\nGreen: ${total} checks` : `\n${fails} of ${total} FAILED`);
console.log('This mutated the dev database. Run: pnpm db:reset');
process.exit(fails === 0 ? 0 : 1);
