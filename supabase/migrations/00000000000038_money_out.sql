-- ============================================================================
-- CONQR · Migration 0038 · Money out: payouts and refunds (F5.8, F5.9)
-- ----------------------------------------------------------------------------
-- Until now money could only come IN. complete_pool marked a pool finished and
-- never worked out who won; payout_rule was stored on every pool, shown in the
-- UI, and used to compute nothing; activate_pools cancelled an under-subscribed
-- pool and kept everybody's buy-in. A finished pool left real money sitting in
-- the ledger with no winner and no way out, while the wallet told people "on
-- today's standing you would take ₹1,780" — a promise nothing could keep.
--
-- The shape, and why:
--
--   complete_pool → settle_pool_payouts  freezes the ranking, writes payouts
--                                        as PENDING plus the fee rows
--   disburse_payouts (worker)            sends them; the simulator stands in
--                                        for Razorpay Route
--   apply_payment_event                  settles payout.* / refund.* through
--                                        the SAME four idempotency layers
--
-- The engine writes, a worker disburses. Identical to the split the fines
-- already use, for the same reason: a disbursement provider being down must
-- never stop a pool from completing correctly.
--
-- THE INVARIANT, asserted hardest in the tests: for every pool,
--     sum(net payouts) + platform fee + GST = the pot, to the paisa,
-- and a pool can never pay out twice.
--
-- Two product calls, made explicit rather than buried:
--   * ELIMINATED members forfeit. They failed out; their buy-in stays in the
--     pot for the people who did not.
--   * DELINQUENT members are not paid. They owe a fine that three retries
--     failed to collect; paying them their winnings while they owe would be
--     absurd. Their share redistributes to the eligible.
--   * A CANCELLED pool refunds in full, with NO fee. Nobody should pay a
--     platform fee for a pool that never ran.
-- ============================================================================

-- ── Where money can actually go ────────────────────────────────────────────
-- Razorpay Route needs a fund account; today there is nowhere to send a rupee.
-- A payout with no destination is not an error, it is a pending payout waiting
-- for the winner to tell us where to put it.

create table if not exists public.payout_destinations (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.users(id) on delete cascade,
  kind        text not null check (kind in ('upi', 'bank')),
  -- A UPI handle, or an account number. Never a card.
  handle      text not null check (char_length(handle) between 3 and 120),
  label       text check (char_length(label) <= 40),
  is_default  boolean not null default false,
  verified_at timestamptz,
  created_at  timestamptz not null default now(),
  unique (user_id, kind, handle)
);

-- At most one default per person.
create unique index if not exists payout_destinations_one_default
  on public.payout_destinations (user_id) where is_default;

alter table public.payout_destinations enable row level security;
revoke all on public.payout_destinations from anon, authenticated;
grant select on public.payout_destinations to authenticated;

create policy "payout_destinations_read_own" on public.payout_destinations
  for select to authenticated using (user_id = (select auth.uid()));

comment on table public.payout_destinations is
  'Where a winner wants their money. Written only through add_payout_destination — never directly by a client.';

-- ── The frozen result ──────────────────────────────────────────────────────
-- Computed once, at completion, and never recomputed. pool_members keeps
-- changing shape as features land; the books must not.

create table if not exists public.pool_results (
  pool_id      uuid not null references public.pools(id) on delete cascade,
  user_id      uuid not null references public.users(id) on delete cascade,
  final_rank   integer not null check (final_rank > 0),
  eligible     boolean not null,
  -- Why they were or were not paid, in one word, for the member to read.
  reason       text not null,
  gross_amount numeric(10,2) not null default 0 check (gross_amount >= 0),
  fee_amount   numeric(10,2) not null default 0 check (fee_amount >= 0),
  gst_amount   numeric(10,2) not null default 0 check (gst_amount >= 0),
  net_amount   numeric(10,2) not null default 0 check (net_amount >= 0),
  computed_at  timestamptz not null default now(),
  primary key (pool_id, user_id)
);

alter table public.pool_results enable row level security;
revoke all on public.pool_results from anon, authenticated;
grant select on public.pool_results to authenticated;

create policy "pool_results_read_visible" on public.pool_results
  for select to authenticated using (authz.can_view_pool(pool_id, (select auth.uid())));

comment on table public.pool_results is
  'The ranking frozen at completion. The books, not a view: a later edit to pool_members cannot rewrite who won.';

-- ── ONE ranking ────────────────────────────────────────────────────────────
-- The wallet's estimate had its own copy of this ordering. Two copies drift,
-- and the drift shows up as telling somebody they will get ₹1,780 and then
-- paying them something else.

create or replace function public.pool_final_ranking(p_pool_id uuid)
returns table (
  user_id uuid,
  rnk integer,
  eligible boolean,
  member_status public.member_status,
  current_streak integer,
  compliance_pct numeric,
  fines_paid numeric
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    pm.user_id,
    row_number() over (
      order by
        -- Ineligible members are ranked, but always below everyone who can win.
        (pm.status in ('active', 'completed')) desc,
        pm.current_streak desc,
        pm.fines_paid asc,
        pm.compliance_pct desc,
        pm.joined_at asc
    )::integer,
    pm.status in ('active', 'completed'),
    pm.status,
    pm.current_streak,
    pm.compliance_pct,
    pm.fines_paid
  from public.pool_members pm
  where pm.pool_id = p_pool_id
    and pm.status <> 'pending';
$$;

revoke execute on function public.pool_final_ranking(uuid) from anon, public;
grant execute on function public.pool_final_ranking(uuid) to authenticated, service_role;

-- ── What each member is owed ───────────────────────────────────────────────
-- A pure function of the pot, the rule and the ranking. No writes, so it can
-- be shown to a member before the pool ends and will agree with what they are
-- actually paid.

create or replace function public.compute_pool_payouts(p_pool_id uuid)
returns table (
  user_id uuid,
  final_rank integer,
  eligible boolean,
  reason text,
  gross_amount numeric,
  net_amount numeric
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pool       public.pools%rowtype;
  v_pot        numeric;
  v_rate       numeric;      -- platform fee + GST on that fee, as a fraction
  v_eligible   integer;
  v_weight_sum numeric;
begin
  select * into v_pool from public.pools where id = p_pool_id;
  if not found then return; end if;

  v_pot  := coalesce(v_pool.total_pot, 0);
  v_rate := v_pool.platform_fee_pct + v_pool.platform_fee_pct * 0.18;

  select count(*) into v_eligible
    from public.pool_final_ranking(p_pool_id) r where r.eligible;

  -- Nobody eligible: nothing is distributed. The money stays where it is and
  -- a human decides, rather than this function inventing a recipient.
  if v_eligible = 0 or v_pot <= 0 then
    return query
      select r.user_id, r.rnk, r.eligible,
             case when r.eligible then 'no_pot' else r.member_status::text end,
             0::numeric, 0::numeric
      from public.pool_final_ranking(p_pool_id) r;
    return;
  end if;

  -- Share weights per rule, normalised across however many are eligible, so
  -- the pot is always fully distributed. A 3-way split with 2 eligible members
  -- must not quietly leave 20% of the pot behind.
  return query
  with ranked as (
    select r.user_id, r.rnk, r.eligible, r.member_status, r.compliance_pct,
           row_number() over (order by r.rnk) as elig_rank
    from public.pool_final_ranking(p_pool_id) r
    where r.eligible
  ),
  weighted as (
    select
      q.user_id, q.rnk, q.member_status,
      case v_pool.payout_rule
        when 'winner_takes_all' then case when q.elig_rank = 1 then 1 else 0 end
        when 'top_3_split' then
          case q.elig_rank when 1 then 0.50 when 2 then 0.30 when 3 then 0.20 else 0 end
        when 'proportional' then greatest(coalesce(q.compliance_pct, 0), 0)
        else 0
      end::numeric as weight
    from ranked q
  ),
  total as (select nullif(sum(w.weight), 0) as s from weighted w),
  shares as (
    select
      w.user_id, w.rnk,
      case
        -- Proportional with every compliance at zero would divide by nothing;
        -- fall back to an equal split rather than paying no one.
        when (select s from total) is null then v_pot / v_eligible
        else v_pot * (w.weight / (select s from total))
      end as gross
    from weighted w
  )
  select
    s.user_id,
    s.rnk,
    true,
    case when s.gross > 0 then 'paid' else 'no_share' end,
    round(s.gross, 2),
    round(s.gross * (1 - v_rate), 2)
  from shares s

  union all

  select r.user_id, r.rnk, false, r.member_status::text, 0::numeric, 0::numeric
  from public.pool_final_ranking(p_pool_id) r
  where not r.eligible;
end;
$$;

revoke execute on function public.compute_pool_payouts(uuid) from anon, public;
grant execute on function public.compute_pool_payouts(uuid) to authenticated, service_role;

-- ── Settlement: freeze the result, queue the money ─────────────────────────

create or replace function public.settle_pool_payouts(p_pool_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pool     public.pools%rowtype;
  v_pot      numeric;
  v_net_sum  numeric := 0;
  v_fee_tot  numeric;
  v_gst      numeric;
  v_fee      numeric;
  v_paid     integer := 0;
  r          record;
  v_key      text;
begin
  select * into v_pool from public.pools where id = p_pool_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'pool_not_found');
  end if;

  -- Idempotent: a pool settles once. Re-running after a crash must not pay
  -- anybody twice, and this is the cheapest of the guards — the unique
  -- idempotency_key below is the one that actually holds.
  if exists (select 1 from public.pool_results where pool_id = p_pool_id) then
    return jsonb_build_object('ok', true, 'already_settled', true);
  end if;

  -- The pot is recomputed, never read from a counter.
  perform public.recalc_pool_pot(p_pool_id);
  select total_pot into v_pot from public.pools where id = p_pool_id;

  insert into public.pool_results (
    pool_id, user_id, final_rank, eligible, reason, gross_amount, net_amount)
  select p_pool_id, c.user_id, c.final_rank, c.eligible, c.reason,
         c.gross_amount, c.net_amount
  from public.compute_pool_payouts(p_pool_id) c;

  select coalesce(sum(net_amount), 0) into v_net_sum
    from public.pool_results where pool_id = p_pool_id;

  -- Whatever did not reach a member is the platform's cut, split back out into
  -- fee and the GST on it. Deriving it as a remainder — rather than computing
  -- it independently — is what makes the books balance exactly, however the
  -- per-member rounding fell.
  v_fee_tot := round(v_pot - v_net_sum, 2);
  if v_fee_tot < 0 then
    return jsonb_build_object(
      'ok', false, 'error', 'payouts_exceed_pot',
      'pot', v_pot, 'net_sum', v_net_sum);
  end if;
  v_gst := round(v_fee_tot * 0.18 / 1.18, 2);
  v_fee := round(v_fee_tot - v_gst, 2);

  for r in
    select * from public.pool_results
     where pool_id = p_pool_id and net_amount > 0
  loop
    v_key := p_pool_id::text || ':' || r.user_id::text || ':payout';
    insert into public.transactions (
      user_id, pool_id, amount, transaction_type, status, idempotency_key, provider)
    values (r.user_id, p_pool_id, r.net_amount, 'payout', 'pending', v_key, 'simulator')
    on conflict (idempotency_key) do nothing;
    if found then v_paid := v_paid + 1; end if;
  end loop;

  -- The fee is a ledger row like everything else, so the pot can be
  -- reconciled against transactions alone.
  if v_fee_tot > 0 then
    insert into public.transactions (
      user_id, pool_id, amount, transaction_type, status, idempotency_key,
      provider, gst_amount, settled_at)
    values (v_pool.creator_id, p_pool_id, v_fee_tot, 'platform_fee', 'succeeded',
            p_pool_id::text || ':platform_fee', 'simulator', v_gst, now());
    update public.pool_results
      set fee_amount = round(v_fee * (net_amount / nullif(v_net_sum, 0)), 2),
          gst_amount = round(v_gst * (net_amount / nullif(v_net_sum, 0)), 2)
      where pool_id = p_pool_id and net_amount > 0;
  end if;

  insert into public.pool_events (pool_id, user_id, event_type, event_date, metadata)
  values (p_pool_id, null, 'pool_completed',
          (now() at time zone v_pool.timezone)::date,
          jsonb_build_object('pot', v_pot, 'paid_out', v_net_sum,
                             'platform_fee', v_fee, 'gst', v_gst,
                             'winners', v_paid))
  on conflict do nothing;

  return jsonb_build_object(
    'ok', true, 'pot', v_pot, 'paid_out', v_net_sum,
    'platform_fee', v_fee, 'gst', v_gst, 'winners', v_paid);
end;
$$;

revoke execute on function public.settle_pool_payouts(uuid)
  from anon, authenticated, public;

-- ── Refunds: a pool that never ran keeps nobody's money ────────────────────

create or replace function public.refund_pool(p_pool_id uuid, p_reason text default 'cancelled')
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  r       record;
  v_count integer := 0;
  v_total numeric := 0;
  v_key   text;
begin
  -- Refresh the cached pot first. The refund itself reads the LEDGER, not the
  -- cache, so this changes no amount — but a cancelled pool that still shows
  -- a stale 0 pot would make every reconciliation report look wrong.
  perform public.recalc_pool_pot(p_pool_id);

  -- Everything that actually settled INTO this pool goes back out, in full.
  -- No fee: nobody pays us for a pool that did not happen.
  for r in
    select t.user_id, sum(t.amount) as paid
    from public.transactions t
    where t.pool_id = p_pool_id
      and t.transaction_type in ('deposit', 'fine')
      and t.status = 'succeeded'
    group by t.user_id
  loop
    v_key := p_pool_id::text || ':' || r.user_id::text || ':refund';
    insert into public.transactions (
      user_id, pool_id, amount, transaction_type, status, idempotency_key, provider)
    values (r.user_id, p_pool_id, r.paid, 'refund', 'pending', v_key, 'simulator')
    on conflict (idempotency_key) do nothing;
    if found then
      v_count := v_count + 1;
      v_total := v_total + r.paid;
    end if;
  end loop;

  -- Pending fines die with the pool. Charging for a day in a pool that was
  -- cancelled would be indefensible.
  update public.transactions
    set status = 'written_off',
        failure_reason = 'pool_' || p_reason,
        updated_at = now()
    where pool_id = p_pool_id
      and transaction_type = 'fine'
      and status in ('pending', 'retry_scheduled', 'failed');

  return jsonb_build_object(
    'ok', true, 'refunds', v_count, 'total', v_total, 'reason', p_reason);
end;
$$;

revoke execute on function public.refund_pool(uuid, text)
  from anon, authenticated, public;

-- ── Wire them into the engine ──────────────────────────────────────────────

create or replace function public.complete_pool(p_pool_id uuid, p_reason text, p_date date)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.pools set status = 'completed' where id = p_pool_id and status = 'active';
  if not found then return; end if;

  update public.pool_members
    set status = 'completed', updated_at = now()
    where pool_id = p_pool_id and status = 'active';

  -- F5.8. Writes payouts as PENDING; a worker disburses them. A disbursement
  -- provider being down must never stop a pool completing correctly, which is
  -- the same contract the fine charger has with the nightly engine.
  perform public.settle_pool_payouts(p_pool_id);
end;
$$;

-- ── The disbursement worker ────────────────────────────────────────────────

create or replace function public.pending_disbursements(p_limit integer default 50)
returns table (
  transaction_id uuid,
  user_id uuid,
  pool_id uuid,
  amount numeric,
  kind public.txn_type,
  destination_id uuid,
  destination_handle text
)
language sql
stable
security definer
set search_path = ''
as $$
  select t.id, t.user_id, t.pool_id, t.amount, t.transaction_type,
         d.id, d.handle
  from public.transactions t
  left join public.payout_destinations d
    on d.user_id = t.user_id and d.is_default
  where t.transaction_type in ('payout', 'refund')
    and t.status = 'pending'
  order by t.created_at
  limit least(greatest(coalesce(p_limit, 50), 1), 200);
$$;

revoke execute on function public.pending_disbursements(integer)
  from anon, authenticated, public;

create or replace function public.disburse_payouts(p_limit integer default 50)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  r         record;
  v_sent    integer := 0;
  v_waiting integer := 0;
begin
  for r in select * from public.pending_disbursements(p_limit) loop
    if r.destination_id is null then
      -- Not a failure. We simply do not know where to send it yet, and
      -- retrying will not help until the winner tells us.
      update public.transactions
        set failure_reason = 'no_payout_destination', updated_at = now()
        where id = r.transaction_id;
      v_waiting := v_waiting + 1;
      continue;
    end if;

    update public.transactions
      set provider_order_id = coalesce(
            provider_order_id,
            'out_' || replace(r.transaction_id::text, '-', '')),
          failure_reason = null,
          updated_at = now()
      where id = r.transaction_id;
    v_sent := v_sent + 1;
  end loop;

  return jsonb_build_object(
    'ok', true, 'ready', v_sent, 'awaiting_destination', v_waiting);
end;
$$;

revoke execute on function public.disburse_payouts(integer)
  from anon, authenticated, public;

-- ── Member-facing ──────────────────────────────────────────────────────────

create or replace function public.add_payout_destination(
  p_kind   text,
  p_handle text,
  p_label  text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid   uuid := (select auth.uid());
  v_id  uuid;
  v_any boolean;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;
  if p_kind not in ('upi', 'bank') then
    return jsonb_build_object('ok', false, 'error', 'bad_kind');
  end if;
  if p_handle is null or char_length(trim(p_handle)) < 3 then
    return jsonb_build_object('ok', false, 'error', 'bad_handle');
  end if;
  -- A UPI handle is name@psp. Catching it here saves a failed disbursement.
  if p_kind = 'upi' and trim(p_handle) !~ '^[a-zA-Z0-9._-]{2,}@[a-zA-Z]{2,}$' then
    return jsonb_build_object('ok', false, 'error', 'bad_upi_handle');
  end if;

  select exists (select 1 from public.payout_destinations where user_id = uid)
    into v_any;

  insert into public.payout_destinations (user_id, kind, handle, label, is_default)
  values (uid, p_kind, trim(p_handle), p_label, not v_any)
  on conflict (user_id, kind, handle) do update set label = excluded.label
  returning id into v_id;

  return jsonb_build_object('ok', true, 'id', v_id, 'is_default', not v_any);
end;
$$;

revoke execute on function public.add_payout_destination(text, text, text)
  from anon, public;
grant execute on function public.add_payout_destination(text, text, text) to authenticated;

create or replace function public.set_default_payout_destination(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare uid uuid := (select auth.uid());
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;
  if not exists (select 1 from public.payout_destinations
                  where id = p_id and user_id = uid) then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;

  update public.payout_destinations set is_default = false
    where user_id = uid and is_default;
  update public.payout_destinations set is_default = true where id = p_id;

  return jsonb_build_object('ok', true);
end;
$$;

revoke execute on function public.set_default_payout_destination(uuid) from anon, public;
grant execute on function public.set_default_payout_destination(uuid) to authenticated;

create or replace function public.my_pool_result(p_pool_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  uid  uuid := (select auth.uid());
  v_r  public.pool_results%rowtype;
  v_t  public.transactions%rowtype;
  v_n  integer;
begin
  if uid is null then
    return jsonb_build_object('ok', false, 'error', 'not_authenticated');
  end if;

  select * into v_r from public.pool_results
   where pool_id = p_pool_id and user_id = uid;
  if not found then
    return jsonb_build_object('ok', true, 'settled', false);
  end if;

  select count(*) into v_n from public.pool_results where pool_id = p_pool_id;
  select * into v_t from public.transactions
   where pool_id = p_pool_id and user_id = uid and transaction_type = 'payout'
   limit 1;

  return jsonb_build_object(
    'ok', true, 'settled', true,
    'final_rank', v_r.final_rank, 'of', v_n,
    'eligible', v_r.eligible, 'reason', v_r.reason,
    'gross', v_r.gross_amount, 'fee', v_r.fee_amount,
    'gst', v_r.gst_amount, 'net', v_r.net_amount,
    'payout_status', v_t.status,
    -- Derived from the ABSENCE of a destination, not from the worker having
    -- already tried and failed. The first version read failure_reason, which
    -- is null until the sweeper runs — so a winner was told nothing at all
    -- for up to five minutes, and the comparison returned null rather than
    -- false into the bargain.
    'awaiting_destination',
      (v_t.id is not null
       and v_t.status = 'pending'
       and not exists (select 1 from public.payout_destinations d
                        where d.user_id = uid and d.is_default)));
end;
$$;

revoke execute on function public.my_pool_result(uuid) from anon, public;
grant execute on function public.my_pool_result(uuid) to authenticated;

-- ── Settling money that goes OUT ───────────────────────────────────────────
-- Money in arrives as payment.captured / payment.failed. Money out arrives as
-- payout.processed / payout.failed / payout.reversed (Razorpay Route) and
-- refund.processed / refund.failed. Same function, same four idempotency
-- layers, because an outbound event is no less replayable than an inbound one
-- and a double payout is worse than a double charge.

create or replace function public.apply_payment_event(
  p_body text,
  p_signature text,
  p_provider text default 'simulator'
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ok boolean;
  v_event jsonb;
  v_event_id text;
  v_type text;
  v_order text;
  v_payment text;
  v_reason text;
  v_utr text;
  v_txn public.transactions%rowtype;
  v_outcome text;
  v_outbound boolean;
begin
  -- 1. Signature first. An unsigned body is never parsed for meaning.
  v_ok := public.verify_payment_signature(p_body, p_signature, p_provider);
  if not v_ok then
    return jsonb_build_object('ok', false, 'error', 'bad_signature');
  end if;

  begin
    v_event := p_body::jsonb;
  exception when others then
    return jsonb_build_object('ok', false, 'error', 'bad_payload');
  end;

  v_event_id := v_event->>'id';
  v_type     := v_event->>'event';
  v_order    := v_event #>> '{payload,order_id}';
  v_payment  := v_event #>> '{payload,payment_id}';
  v_reason   := v_event #>> '{payload,failure_reason}';
  v_utr      := v_event #>> '{payload,utr}';

  if v_event_id is null or v_type is null then
    return jsonb_build_object('ok', false, 'error', 'missing_fields');
  end if;

  -- 2. Replay defence. A duplicate delivery is a no-op, not a second payout.
  begin
    insert into public.payment_events (provider, provider_event_id, event_type, payload, signature_ok)
    values (p_provider, v_event_id, v_type, v_event, true);
  exception when unique_violation then
    return jsonb_build_object('ok', true, 'duplicate', true, 'event_id', v_event_id);
  end;

  select * into v_txn from public.transactions
    where provider = p_provider and provider_order_id = v_order
    for update;

  if not found then
    update public.payment_events set outcome = 'unknown_order'
      where provider = p_provider and provider_event_id = v_event_id;
    return jsonb_build_object('ok', false, 'error', 'unknown_order', 'order_id', v_order);
  end if;

  v_outbound := v_txn.transaction_type in ('payout', 'refund');

  -- 3. Terminal states are terminal. A late failure cannot un-succeed a
  --    settled payment, and a late failure cannot un-send money either.
  if v_txn.status in ('succeeded', 'written_off') then
    -- One exception, and it is a real provider behaviour: Route can REVERSE a
    -- processed payout when the beneficiary account rejects it. That is not a
    -- late failure arriving out of order, it is new money coming back, so the
    -- payout returns to pending to be sent somewhere that works.
    if v_outbound and v_type = 'payout.reversed' then
      update public.transactions
        set status = 'pending',
            settled_at = null,
            failure_reason = coalesce(v_reason, 'reversed_by_provider'),
            provider_order_id = null,
            updated_at = now()
        where id = v_txn.id;
      update public.payment_events set outcome = 'reversed', transaction_id = v_txn.id
        where provider = p_provider and provider_event_id = v_event_id;
      return jsonb_build_object('ok', true, 'outcome', 'reversed', 'transaction_id', v_txn.id);
    end if;

    update public.payment_events set outcome = 'already_terminal', transaction_id = v_txn.id
      where provider = p_provider and provider_event_id = v_event_id;
    return jsonb_build_object('ok', true, 'ignored', 'already_terminal', 'status', v_txn.status);
  end if;

  if v_type in ('payment.captured', 'order.paid',
                'payout.processed', 'refund.processed') then
    -- An inbound event must not settle an outbound transaction, or vice
    -- versa: a forged payment.captured against a payout row would mark money
    -- as sent that never left.
    if v_outbound <> (v_type in ('payout.processed', 'refund.processed')) then
      update public.payment_events set outcome = 'direction_mismatch', transaction_id = v_txn.id
        where provider = p_provider and provider_event_id = v_event_id;
      return jsonb_build_object('ok', false, 'error', 'direction_mismatch');
    end if;

    update public.transactions
      set status = 'succeeded',
          provider_payment_id = coalesce(v_payment, provider_payment_id),
          utr_number = coalesce(v_utr, utr_number),
          settled_at = now(),
          failure_reason = null,
          updated_at = now()
      where id = v_txn.id;
    v_outcome := 'succeeded';

  elsif v_type in ('payment.failed', 'payout.failed', 'refund.failed') then
    if v_outbound then
      -- An outbound failure does not go on a retry ladder. The money did not
      -- move, and the reason is almost always a bad destination, which retry
      -- cannot fix. It goes back to pending for the worker to re-send once
      -- the member has corrected it.
      update public.transactions
        set status = 'pending',
            failure_reason = coalesce(v_reason, 'disbursement_failed'),
            provider_order_id = null,
            retry_count = least(v_txn.retry_count + 1, 3),
            updated_at = now()
        where id = v_txn.id;
    else
      update public.transactions
        set status = case when v_txn.retry_count >= 3 then 'failed'::public.txn_status
                          else 'retry_scheduled'::public.txn_status end,
            failure_reason = coalesce(v_reason, 'unknown'),
            retry_count = least(v_txn.retry_count + 1, 3),
            next_retry_at = case v_txn.retry_count
                              when 0 then now() + interval '6 hours'
                              when 1 then now() + interval '24 hours'
                              when 2 then now() + interval '72 hours'
                              else null end,
            updated_at = now()
        where id = v_txn.id;
    end if;
    v_outcome := 'failed';

  else
    update public.payment_events set outcome = 'ignored_type', transaction_id = v_txn.id
      where provider = p_provider and provider_event_id = v_event_id;
    return jsonb_build_object('ok', true, 'ignored', 'unhandled_type', 'event', v_type);
  end if;

  update public.payment_events set outcome = v_outcome, transaction_id = v_txn.id
    where provider = p_provider and provider_event_id = v_event_id;

  -- 4. Pot is recomputed, never incremented. It counts settled deposits and
  --    fines only, so a payout leaving does not change it — recomputing
  --    anyway keeps one code path rather than two.
  if v_txn.pool_id is not null then
    perform public.recalc_pool_pot(v_txn.pool_id);
  end if;

  return jsonb_build_object(
    'ok', true, 'outcome', v_outcome, 'transaction_id', v_txn.id, 'event_id', v_event_id
  );
end;
$$;

revoke execute on function public.apply_payment_event(text, text, text)
  from anon, authenticated, public;

-- ── The simulator, for outbound money ──────────────────────────────────────
-- Builds a correctly-signed event and feeds it through the very same path a
-- real Route webhook takes. Nothing here short-circuits the state machine.

create or replace function public.simulate_payout(
  p_transaction_id uuid,
  p_outcome text default 'success'
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_txn    public.transactions%rowtype;
  v_cfg    public.payment_config%rowtype;
  v_event  text;
  v_body   text;
  v_sig    text;
begin
  select * into v_cfg from public.payment_config where provider = 'simulator';
  if v_cfg.is_live then
    return jsonb_build_object('ok', false, 'error', 'simulator_disabled_on_live');
  end if;

  select * into v_txn from public.transactions where id = p_transaction_id;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'not_found');
  end if;
  if v_txn.transaction_type not in ('payout', 'refund') then
    return jsonb_build_object('ok', false, 'error', 'not_outbound');
  end if;
  if v_txn.provider_order_id is null then
    return jsonb_build_object('ok', false, 'error', 'not_dispatched');
  end if;

  v_event := case
    when p_outcome = 'success' and v_txn.transaction_type = 'payout' then 'payout.processed'
    when p_outcome = 'success' then 'refund.processed'
    when p_outcome = 'reversed' then 'payout.reversed'
    when v_txn.transaction_type = 'payout' then 'payout.failed'
    else 'refund.failed'
  end;

  v_body := jsonb_build_object(
    'id', 'evt_out_' || replace(gen_random_uuid()::text, '-', ''),
    'event', v_event,
    'payload', jsonb_build_object(
      'order_id', v_txn.provider_order_id,
      'payment_id', 'pout_' || replace(v_txn.id::text, '-', ''),
      'utr', case when p_outcome = 'success'
                  then 'UTR' || upper(substring(replace(v_txn.id::text, '-', ''), 1, 12))
                  else null end,
      'failure_reason', case when p_outcome = 'success' then null
                             else 'beneficiary account invalid' end
    )
  )::text;

  v_sig := encode(
    extensions.hmac(v_body, v_cfg.webhook_secret, 'sha256'), 'hex');

  return public.apply_payment_event(v_body, v_sig, 'simulator');
end;
$$;

revoke execute on function public.simulate_payout(uuid, text) from anon, public;
-- Dev only, exactly like simulate_payment: revoked from authenticated before
-- any live provider (see the release checklist in docs/05-e2e-test-plan.md).
grant execute on function public.simulate_payout(uuid, text) to authenticated;

-- ── One ranking everywhere ─────────────────────────────────────────────────
-- my_pool_positions had its own copy of the leaderboard ordering and its own
-- copy of the fee maths. Both now come from the functions that actually pay
-- people, so the estimate a member reads cannot drift from what they get.

create or replace function public.my_pool_positions()
returns table (
  pool_id uuid,
  pool_name text,
  emoji text,
  pool_status public.pool_status,
  my_status public.member_status,
  paid_in numeric,
  fines_paid numeric,
  fines_owed numeric,
  total_pot numeric,
  my_rank integer,
  members integer,
  payout_rule public.payout_rule,
  estimated_payout numeric,
  ends_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    p.id, p.name, p.emoji, p.status, pm.status,
    coalesce((select sum(t.amount) from public.transactions t
              where t.pool_id = p.id and t.user_id = (select auth.uid())
                and t.transaction_type = 'deposit' and t.status = 'succeeded'), 0),
    coalesce(pm.fines_paid, 0),
    coalesce((select sum(t.amount) from public.transactions t
              where t.pool_id = p.id and t.user_id = (select auth.uid())
                and t.transaction_type = 'fine'
                and t.status in ('pending','retry_scheduled','failed')), 0),
    p.total_pot,
    (select r.rnk from public.pool_final_ranking(p.id) r
      where r.user_id = (select auth.uid())),
    (select count(*)::integer from public.pool_final_ranking(p.id)),
    p.payout_rule,
    -- The same function that settles the pool, so the estimate and the
    -- payment are computed by one piece of code.
    coalesce((select c.net_amount from public.compute_pool_payouts(p.id) c
               where c.user_id = (select auth.uid())), 0),
    p.end_date
  from public.pool_members pm
  join public.pools p on p.id = pm.pool_id
  where pm.user_id = (select auth.uid())
    and p.status in ('pending', 'active')
  order by p.end_date;
$$;

revoke execute on function public.my_pool_positions() from anon, public;
grant execute on function public.my_pool_positions() to authenticated;

-- ── The engine cancels a pool, and the money goes back ───────────────────

CREATE OR REPLACE FUNCTION public.activate_pools()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_run_id uuid;
  v_pool public.pools%rowtype;
  v_settled integer;
  v_activated integer := 0;
  v_cancelled integer := 0;
  v_errors jsonb := '[]'::jsonb;
begin
  insert into public.cron_runs (job_name, status)
  values ('activate-pools', 'running'::public.cron_run_status)
  returning id into v_run_id;

  for v_pool in
    select * from public.pools
    where status = 'pending' and start_date <= now()
    order by created_at
    for update skip locked
  loop
    begin
      select count(*) into v_settled
        from public.pool_members pm
        where pm.pool_id = v_pool.id
          and public.has_settled_buy_in(v_pool.id, pm.user_id);

      if v_settled >= 2 then
        update public.pools set status = 'active' where id = v_pool.id;
        update public.pool_members pm
          set status = 'active', updated_at = now()
          where pm.pool_id = v_pool.id
            and pm.status = 'pending'
            and public.has_settled_buy_in(v_pool.id, pm.user_id);
        insert into public.pool_events (pool_id, user_id, event_type, event_date, metadata)
          values (v_pool.id, null, 'pool_started',
                  (now() at time zone v_pool.timezone)::date,
                  jsonb_build_object('members', v_settled))
          on conflict do nothing;
        v_activated := v_activated + 1;
      else
        update public.pools set status = 'cancelled' where id = v_pool.id;
        -- F5.9. A pool that never ran keeps nobody money: every settled
        -- deposit goes back in full, with no platform fee.
        perform public.refund_pool(v_pool.id, 'not_enough_members');
        v_cancelled := v_cancelled + 1;
      end if;
    exception when others then
      v_errors := v_errors || jsonb_build_object(
        'pool_id', v_pool.id, 'sqlstate', sqlstate, 'message', sqlerrm
      );
    end;
  end loop;

  update public.cron_runs
    set status = (case when jsonb_array_length(v_errors) > 0 then 'failed' else 'succeeded' end)::public.cron_run_status,
        finished_at = clock_timestamp(),
        pools_processed = v_activated + v_cancelled,
        errors = v_errors
    where id = v_run_id;

  perform public.cron_heartbeat('activate-pools', jsonb_array_length(v_errors) = 0);

  return jsonb_build_object('activated', v_activated, 'cancelled', v_cancelled, 'errors', v_errors);
end;
$function$;
-- ── Scheduling the disbursement worker ─────────────────────────────────────
-- Every five minutes. A winner who adds their UPI id gets paid within minutes
-- rather than waiting for the next nightly run — and a worker that never runs
-- delays money without ever losing it, because the payout row is already
-- written and pending.

do $$
begin
  perform cron.unschedule('conqr-disburse-payouts');
exception when others then null;
end $$;

select cron.schedule(
  'conqr-disburse-payouts',
  '*/5 * * * *',
  $$select public.disburse_payouts(50);$$
);

-- Critical: this one moves money. Silence here means winners are not paid.
insert into public.cron_jobs_expected (job_name, every_minutes, grace_minutes, is_critical, enabled, note)
values ('disburse-payouts', 5, 20, true, true,
        'Sends queued payouts and refunds. Silence means winners are not being paid.')
on conflict (job_name) do update
  set every_minutes = excluded.every_minutes,
      grace_minutes = excluded.grace_minutes,
      is_critical = excluded.is_critical,
      note = excluded.note;

-- ── The wallet learns about money in flight ────────────────────────────────
CREATE OR REPLACE FUNCTION public.my_wallet_summary()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  with t as (
    select transaction_type, status, amount
    from public.transactions
    where user_id = auth.uid()
  ),
  settled as (
    select
      coalesce(sum(amount) filter (where transaction_type = 'deposit'  and status = 'succeeded'), 0) as deposited,
      coalesce(sum(amount) filter (where transaction_type = 'fine'     and status = 'succeeded'), 0) as fined,
      coalesce(sum(amount) filter (where transaction_type = 'payout'   and status = 'succeeded'), 0) as won,
      coalesce(sum(amount) filter (where transaction_type = 'refund'   and status = 'succeeded'), 0) as refunded,
      -- Money that is already yours and already queued, waiting only for
      -- somewhere to send it (F5.8). Not a failure, and never shown as one.
      coalesce(sum(amount) filter (where transaction_type in ('payout','refund') and status = 'pending'), 0) as awaiting_payout,
      coalesce(sum(amount) filter (where transaction_type = 'fine'
                                     and status in ('pending','retry_scheduled','failed')), 0)      as owed
    from t
  ),
  pools as (
    select
      count(*) filter (where pm.status = 'completed')                          as completed,
      count(*) filter (where pm.status = 'active')                             as active,
      count(*) filter (where pm.status = 'eliminated')                         as eliminated
    from public.pool_members pm
    where pm.user_id = auth.uid()
  ),
  -- "In play": money already committed to pools that have not finished.
  in_play as (
    select coalesce(sum(tx.amount), 0) as locked
    from public.transactions tx
    join public.pools p on p.id = tx.pool_id
    where tx.user_id = auth.uid()
      and tx.status = 'succeeded'
      and tx.transaction_type in ('deposit', 'fine')
      and p.status in ('pending', 'active')
  )
  select jsonb_build_object(
    'deposited',  settled.deposited,
    'fined',      settled.fined,
    'won',        settled.won,
    'refunded',   settled.refunded,
    'awaiting_payout', settled.awaiting_payout,
    'owed',       settled.owed,
    -- What they are actually up or down: winnings and refunds back, minus
    -- everything that left. Fines they still owe are not counted until paid.
    'net',        (settled.won + settled.refunded) - (settled.deposited + settled.fined),
    'in_play',    in_play.locked,
    'pools_completed', pools.completed,
    'pools_active',    pools.active,
    'pools_eliminated', pools.eliminated,
    'win_rate',   case when pools.completed = 0 then null
                  else round(
                    (select count(*) from public.transactions w
                      where w.user_id = auth.uid()
                        and w.transaction_type = 'payout' and w.status = 'succeeded'
                    )::numeric / pools.completed * 100, 0)
                  end
  )
  from settled, pools, in_play;
$function$;