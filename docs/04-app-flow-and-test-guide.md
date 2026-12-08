# CONQR — App Flow & Test Guide

**What this is:** every flow the app supports today, what happens underneath it,
and exactly how to prove it works. This is the document to read before touching
anything, and the document to open when you want to try the app on your phone.

**Maintenance rule (binding):** every feature that lands updates this file in
the same commit — a new section under §3, a new row in §2, and a new walkthrough
in §4. A feature that is not in here is not finished. If a flow changes shape,
the old text is rewritten, not appended to.

Last updated: 2026-12-08 · after **F5.8 payouts and F5.9 refunds** (migration 0038).

**Looking for a test script rather than an explanation?**
[docs/05-e2e-test-plan.md](05-e2e-test-plan.md) walks every built feature in
order, with the login, the taps and the expected result.

---

## 1. Running it

### 1.1 Cold start

```bash
supabase start
```

```bash
pnpm db:reset
```

```bash
pnpm --dir apps/mobile start
```

`db:reset` reapplies every migration from scratch, loads `supabase/seed.sql`,
and uploads the seed check-in photos to storage. Run it whenever the seed or a
migration changes, and whenever you want the demo data back the way it was.

For the browser instead of a phone:

```bash
pnpm --dir apps/mobile web --port 8090
```

If the browser shows a stale error that does not match the code — the known
Metro trap — restart with `--clear`:

```bash
pnpm --dir apps/mobile web --port 8091 --clear
```

### 1.2 Who to log in as

Every seed number takes the dev OTP **`123456`**.

| Login | Who | What they are good for |
|---|---|---|
| `9800000001` | **Avanish Jha** | admin + operations. The only account that can open the moderation queue. In *75 Hard Boyz*, paid up, 5-day streak. |
| `9800000002` | Priya Sharma | 5-day streak, and one flagged check-in with **no dispute yet** — use this to test the 24h "explain yourself" window. |
| `9800000003` | Rahul Verma | one flagged check-in that **already has a dispute** — use this to see the waiting state, and to see what a moderator reads. |
| `9800000004` | Sneha Kulkarni | pending member of *Subah 5 Baje Club* — pre-start / buy-in states. |
| `9800000005` | Arjun Mehta | active in *No Sugar Squad* (₹99 pool). |
| `9800000006` | Kabir Singh | **delinquent**: one fine collected, one written off after 3 retries. Use for the owed-fines and Pay Now path. |
| `9800000007` | Meera Nair | creator persona, owns *No Sugar Squad*. |

### 1.3 Seed world

- **75 Hard Boyz** (`900d0001…`) — active, ₹499 in, ₹99 a miss, pot ₹2,095,
  4 members (avanish, priya, rahul, kabir).
- **Subah 5 Baje Club** (`900d0002…`) — pending, starts in 2 days.
- **No Sugar Squad** (`900d0003…`) — active, ₹99 pool, meera + arjun.
- Two check-ins start **flagged** (3 reports each) so the moderation queue is
  never empty on a fresh reset.

---

## 2. What exists, at a glance

| Area | Feature | Where it lives | Proof |
|---|---|---|---|
| Identity | Phone OTP, profile, onboarding | `app/(auth)`, `app/(onboarding)` | §4.1 |
| Pools | Create, join by code, detail, leaderboard | `app/create-pool.tsx`, `app/join-pool.tsx`, `app/pool/[id].tsx` | §4.2 |
| Check-ins | Camera-only, liveness prompt, blur score | `app/checkin/[poolId].tsx` | §4.3 |
| Feed | Check-ins + CRON events, reactions, comments, reports | `src/features/feed` | §4.4 |
| Money in | Buy-in, simulated checkout, settlement | `src/features/payments` | §4.5 |
| Money owed | Fines, retries, manual Pay Now | `start_fine_payment`, `my_outstanding_fines` | §4.6 |
| The engine | Nightly judgment, streaks, fines, activation | `process_check_ins`, `activate_pools` | §4.7 |
| Observability | Heartbeat, watchdog, alerts | `cron_health`, `cron_watchdog` | §4.8 |
| Notifications | Queue, quiet hours, daily cap, push tokens | `queue_notification`, `dispatch_notifications` | §4.9 |
| Wallet | Statement, positions, ledger | `app/(tabs)/wallet.tsx` | §4.10 |
| Money out | Winners paid, cancelled pools refunded | `settle_pool_payouts`, `refund_pool` | §4.16 |
| Moderation | Queue, disputes, verdicts, suspensions | `app/admin/moderation.tsx`, `FlaggedCard` | §4.11 |
| Anti-cheat | Server-issued liveness challenge, deadline/window truth, rate limits | `check_in_challenge`, `submit_check_in` | §4.12 |
| Watermark | Server-stamped photo, raw hash, server-side blur, duplicate detection | `watermark-check-in` Edge Function | §4.13 |
| Reuse detection | Perceptual hash, shared installs, EXIF labels | `hamming`, `find_near_duplicate` | §4.14 |
| Strikes | Confirmed offences, expiry, suspension at three | `user_strikes`, `record_strike` | §4.15 |

Counts as of this writing: **36 scope items done, 7 partial, 39 open**
(`docs/00-implementation-scope.md` is the authority).

---

## 3. How the system actually works

### 3.1 The three rules everything obeys

1. **RLS is the boundary.** `useCan()` in the client only decides what to
   render. Every RPC re-checks the capability server-side, and the tests prove
   a non-moderator gets an empty queue rather than a hidden button.
2. **Derived money is a cache.** The pot, fines paid and XP are recomputed with
   `SUM`/`COUNT` over the ledgers, never incremented. A double-processed day
   therefore cannot inflate anything.
3. **The CRON is the single writer** of streaks, misses and compliance.
   Payments are decoupled: the CRON writes fines as `pending`, and a separate
   charger collects them.

### 3.2 Money, and why it cannot go wrong quietly

Every settlement goes through `apply_payment_event`, which is service-role
only — a client cannot mark its own payment succeeded. Four independent layers
of idempotency, all load-bearing:

- unique `provider_event_id` — a replayed webhook is a no-op;
- terminal states are terminal — a late failure cannot un-succeed a settled payment;
- unique `idempotency_key` — one fine per member per day, whoever issues it;
- the pot is recomputed, not incremented.

Participation without paying is legal **only in a free pool**. Paid pools gate
check-ins on a settled buy-in, and `activate_pools` counts only settled members,
so a pool never starts around a pot that does not exist.

### 3.3 Whose version of events counts (F11.1)

A check-in used to be largely what the device said it was. Now:

- **The liveness challenge is the server's.** `check_in_challenge` issues one
  per pool/user/day, derived from a per-install secret and then persisted, so
  it cannot be re-rolled by retrying or predicted from the client. The submit
  RPC has no prompt parameter at all — PostgREST returns 404 to anything that
  sends one.
- **The day and the deadline are the server's.** `pool_deadline_at(pool, day)`
  is the UTC instant a pool-local day closes; `pool_closing_day(pool)` is the
  most recent day whose deadline has actually passed. Both the submit rule and
  the CRON read from those, so they cannot disagree about which day it is.
- **The device clock is evidence, never a gate.** `clock_skew_seconds` is
  recorded and shown to moderators. A wrong phone clock is common and is not
  cheating, so it never refuses a check-in.
- **Rate limits are real.** The unique constraint only ever limited *rows*;
  `check_in_submissions` counts submissions, so replacements are capped per
  day and submissions capped per hour across every pool.

### 3.4 What a published photo is (F11.1 pass 2)

```
client → check-ins-raw/{pool}/{user}/{file}   private; only you can read your own
       → submit_check_in(p_raw_path)          the day counts from HERE
       → watermark-check-in Edge Function     stamp, hash, measure, publish
       → check-ins/{pool}/{user}/{file}       the only object other members see
```

- **Members cannot write the published bucket at all.** Stamping would be
  pointless if anyone could PUT unstamped bytes at the path the feed reads, so
  the old insert/update policies on `check-ins` are gone; the worker's service
  role writes it and nothing else does.
- **The hash is of the RAW bytes.** Hashing the stamped output would be
  useless — the stamp embeds a timestamp, so every output differs. Byte-identical
  raw bytes are proof of reuse, and that goes in front of a moderator with
  reason `duplicate_image` without anyone having to report it.
- **Blur is now measured on the server** — a real Laplacian variance, mapped
  through `1/(1 + v/100)` so it is anchored on the conventional "variance
  under 100 is blurry" threshold. The 0..1 score is a calibration; the raw
  variance is the measurement, and that is what a moderator should argue with.
- **The worker is never on the critical path.** The check-in counted when the
  RPC returned. If the worker is down the photo shows as *Stamping the photo…*,
  the sweeper retries every two minutes, and after five attempts it says so
  while the day still counts. Nobody is ever fined for an outage.

### 3.5 Money going out (F5.8, F5.9)

```
complete_pool → settle_pool_payouts   freeze the ranking, queue payouts PENDING
disburse_payouts (*/5 worker)         send them, once there is a destination
apply_payment_event                   settle payout.* through the same 4 layers
```

- **The pot is conserved.** net payouts + platform fee + GST = the pot, to the
  paisa, for every rule. The fee is derived as *what did not reach members*
  rather than computed separately — compute it twice and rounding leaks.
- **One ranking.** `pool_final_ranking` decides what the wallet quotes **and**
  what settlement pays. The estimate used to carry its own copy of the
  ordering and the fee maths.
- **Share weights normalise.** A top-3 split with only 2 eligible members
  distributes the whole pot instead of stranding 20% of it.
- **Eliminated members forfeit; delinquent members are not paid** while a fine
  of theirs went uncollected. Both shares redistribute.
- **A cancelled pool refunds in full, with no fee.** Nobody pays us for a pool
  that never ran, and pending fines are written off rather than collected.
- **A payout with nowhere to go is not a failure.** It stays pending, the
  wallet says "₹X is waiting for you", and the worker sends it the moment a
  UPI ID exists.

### 3.6 How much each signal is worth (F11.2)

Four signals, graded — and a moderator sees the grade, not the mechanism:

| Signal | Worth | Why |
|---|---|---|
| `duplicate_of` (SHA-256) | **proof** | Byte-identical. A re-encode never collides. |
| `near_duplicate_of` (dHash) | **strong** | Same photograph re-saved or lightly cropped. Server-computed on the raw bytes. |
| `shared_device_with` | weak | An install id in AsyncStorage. A reinstall resets it. Catches casual multi-accounting, nothing more. |
| `exif_verdict` | weak | The device's own claim. **Unverifiable** — the client compresses before upload, which strips EXIF, so the raw object carries none. |

**None of them fines anyone or resets a streak.** They hide the check-in and
put it in front of a human, which is exactly what three reports do. A verdict
of *cleared* wipes the machine's flags.

**Strikes** are a ledger, not a counter, and they expire after 90 days. Three
live strikes suspends for 7 days, and `submit_check_in` refuses a suspended
or banned account — a suspension that did not stop anything would be theatre.
One strike per (user, check-in, reason), so reviewing the same offence twice
cannot stack punishment.

**NSFW is not implemented.** The enforcement is: over the threshold the photo
is hidden immediately and earns a strike without waiting for a queue. The
*classifier* is not wired to anything — `nsfw_provider_url` is unconfigured
and therefore a no-op, the same contract `cron_heartbeat` has. Tested with a
stubbed score; it stays open until a provider exists.

### 3.7 Moderation, end to end (F11.3)

1. Three members report a check-in. The existing trigger sets
   `is_verified = false` and it disappears from the feed as *Under review*.
2. The author gets **24h** to explain (`submit_dispute`, minimum 20 characters,
   one dispute per check-in — it is a statement, not an appeal loop).
3. A moderator has **48h**. `moderation_queue` hands them the photo, that day's
   liveness prompt, the blur score, every distinct reason, and the accused's own
   words, in one row.
4. **Upheld** → the check-in stays hidden, the streak resets to 0, the day
   counts as a miss, and **one** ₹fine is queued `pending` — on the same
   idempotency key the CRON uses, so the two can never double-charge. Reporters
   are marked vindicated.
   **Cleared** → the check-in is restored and the reporters are marked wrong.
   Five wrong reports and that person loses the ability to report for 30 days.
5. Either way the author is told, as a **`moderation_verdict`** notification.
   That type is `is_critical`, deliberately: it can cost ₹99, so quiet hours and
   the daily cap must not be able to swallow it.
6. Everything a moderator does lands in `moderation_actions` with the note.

**Known gap, on purpose:** a moderator can still rule on a check-in they
reported themselves. In a 4-person pool, forbidding that would leave nobody able
to moderate at all. The real fix is staff moderators who are not pool members,
and that waits for a moderator roster.

---

## 4. Walkthroughs — tap these on your phone

Each one names the route, the login, and what you should see.

### 4.1 Sign in
`9800000001` → OTP `123456` → Home. Two pools for priya, one for avanish.

### 4.2 Pool detail
Home → **75 Hard Boyz**. Order is deliberate: pot → readiness → anything you owe
→ check-in → invite → feed → rules (collapsed) → destructive actions last.

### 4.3 Check in
Pool → **Replace today's check-in** (or *Check in* if you have not). Camera only —
no gallery. You get a liveness prompt for the day, and a blur score is recorded.

### 4.4 Feed and reporting
Pool → Feed tab → **⋯** on someone's card → the report sheet opens with four
reasons. Three reports hide the check-in. *(This sheet was dead on web before
2026-10-17 — see §6.)*

### 4.5 Buy in
Log in as `9800000004` (sneha) → *Subah 5 Baje Club* → **Pay your buy-in** →
the simulated checkout. Success settles it and you appear in the pot; failure
leaves you outside it and unable to check in.

### 4.6 Pay a fine
Log in as `9800000006` (kabir) → *75 Hard Boyz* → the owed card → **Pay now**.
Customer-initiated, so it bypasses the 24h pre-debit notice by design.

### 4.7 The nightly engine, on demand
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.process_check_ins();"
```
Run it twice. Nothing changes the second time — `last_processed_date` makes it
exactly-once per member-day.

### 4.8 CRON health
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select * from public.cron_health order by is_critical desc, job_name;"
```

### 4.9 Notifications
Profile → notifications. Quiet hours are 22:00–07:00 IST and the cap is 4 push a
day — both skipped for `is_critical` types (money, verdicts).

### 4.10 Wallet
Tab bar → **Wallet**. It leads with *In play*, not a balance, and there is no
add-money anywhere: CONQR holds no customer funds, because that would be a
Prepaid Payment Instrument needing an RBI licence.

### 4.12 Anti-cheat — what the server decides
Log in as `9800000001` → any pool → **Check in**. The liveness prompt you see
(on roughly one day in three) came from the server, not the app. Prove it:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select pool_id, user_id, prompt, issued_at from public.check_in_challenges;"
```

And prove the engine closes the right day:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select name, public.pool_closing_day(id) as closing, public.pool_deadline_at(id, (now() at time zone timezone)::date) as todays_deadline from public.pools where status='active';"
```

### 4.13 The watermark, seen
Check in from the app, then pull the published photo and look at it — it should
carry the pool, the pool-local date, the server's time and your handle burned
into the bottom:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select image_status, substring(image_sha256,1,12) as sha, blur_score, watermarked_at, duplicate_of from public.check_ins order by server_received_at desc limit 5;"
```

While it is still being stamped the feed card says *Stamping the photo…* rather
than showing a broken image — the check-in itself already counted.

### 4.14 Reuse detection, seen
Open **Settings → Staff → Moderation queue** as `9800000001`. A re-saved photo
appears there with nobody having reported it, labelled *Same photo, re-saved*
and carrying the distance — e.g. `◆ SAME PHOTO RE-SAVED — 7 OF 64 BITS DIFFER`.
The grading is deliberate: ● is proof, ◆ is strong, ○ is a hint.

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select substring(image_sha256,1,10) sha, phash, near_duplicate_of, hamming_distance, exif_verdict from public.check_ins where phash is not null order by server_received_at desc limit 5;"
```

### 4.15 Strikes
Uphold a report in the moderation queue, then check what it cost the author:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select u.username, s.reason, s.created_at, s.expires_at from public.user_strikes s join public.users u on u.id = s.user_id order by s.created_at desc;"
```

Three live strikes sets `users.suspended_until`, and the next check-in is
refused with `account_suspended`.

### 4.16 Getting paid
Finish a pool and take the money:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.complete_pool('900d0001-0000-4000-a000-000000000001','ended',(now() at time zone 'Asia/Kolkata')::date);"
```

Then log in as `9800000001` → **Wallet**. It reads *"₹1,971 is waiting for
you — we just need a UPI ID"*. Add `avanish@ybl`, then run the worker and
settle:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.disburse_payouts(20);"
```

Reload the wallet: **Won ₹1,971**, win rate 100%, and the ledger row carries a
UTR. Check the books balanced:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select p.name, p.total_pot, sum(r.net_amount) paid, (select sum(t.amount) from public.transactions t where t.pool_id=p.id and t.transaction_type='platform_fee') fee from public.pools p join public.pool_results r on r.pool_id=p.id group by p.id, p.name, p.total_pot;"
```

### 4.11 Moderation — the full round trip

**As the accused:** log in as `9800000002` (priya) → *75 Hard Boyz*. Above the
check-in button: *"Your 16 Oct check-in is under review · 23h left to explain
yourself"* → **Explain what happened** → type at least 20 characters → **Send**.
The card switches to *"Your explanation is with a moderator."*

**As the moderator:** log in as `9800000001` (avanish) → Profile → Settings →
**Staff · Moderation queue** (the row only exists for staff) → both flagged
check-ins, oldest first, with the photo, the reasons, the clock and the
accused's side → **Clear it** or **Uphold**, confirm in the sheet.

Then check the result:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select action, verdict, note from public.moderation_actions;"
```

Upholding should leave exactly one `pending` fine:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select user_id, amount, status, idempotency_key from public.transactions where transaction_type='fine' and status='pending';"
```

When you are done playing, put the world back:

```bash
pnpm db:reset
```

---

## 5. The test ladder

Run these in order. Nothing is "done" until the rung that applies is green.

```bash
pnpm --dir apps/mobile exec tsc --noEmit
```

```bash
pnpm --dir apps/mobile exec eslint .
```

```bash
pnpm -r test
```

```bash
pnpm test:db
```

`pnpm test:db` runs every harness in `supabase/tests` **twice** — the second
pass is what proves idempotency rather than mere success. Each file is one
transaction that rolls back, so it is safe against a seeded dev database and
leaves nothing behind. A suite that asserts nothing is reported as a failure,
not a pass.

Current state: **355 assertions across 13 suites, green twice**, plus 28 HTTP
checks in the pipeline harness.

Storage policies and the Edge Function cannot be asserted from SQL, so they
have their own harness. It needs `supabase functions serve` running and a
freshly reset database:

```bash
pnpm test:pipeline
```

And the money-out path end to end with a real JWT (it completes a pool, so
reset afterwards):

```bash
pnpm test:moneyout
```

| Suite | Assertions | What it defends |
|---|---|---|
| `cron_test` | 18 | streaks, misses, fines, activation, completion |
| `cron_chaos` | 10 | concurrency, partial failure, IST midnight |
| `payments_test` | 30 | the four idempotency layers, the free-pool rule |
| `charger_test` | 21 | retries, write-offs, delinquency, pot recompute |
| `observability_test` | 20 | heartbeat, watchdog, alerting |
| `pre_debit_test` | 19 | the RBI 24h notice gate |
| `manual_pay_test` | 20 | customer-initiated fine payment |
| `notifications_test` | 24 | quiet hours, caps, dedup, critical bypass |
| `wallet_test` | 21 | statement maths, positions, ledger filters |
| `moderation_test` | 33 | the whole of §3.7, including both verdicts |
| `anti_cheat_test` | 46 | §3.3 and §3.4 — including the midnight-fine bug in §6 |
| `anti_cheat_phase2_test` | 43 | §3.6 — reuse detection, strikes, suspension |
| `money_out_test` | 50 | §3.5 — conservation for all three rules, refunds |

To run one suite while working on it:

```bash
node scripts/run-sql-tests.mjs moderation --once
```

---

## 6. Things that were wrong, and are not any more

Kept because each one cost real time and would otherwise be rediscovered.

- **`Alert.alert` does nothing on web.** Report-a-check-in and cancel-a-pool
  were dead buttons in the browser preview for as long as they had existed, and
  the first moderation verdict button was too. Replaced by `ConfirmSheet` and
  `ChoiceSheet` in the UI kit — which also look like CONQR rather than like the
  operating system. **Do not reach for `Alert` again.**
- **The engine fined everyone at midnight.** `process_check_ins` runs every
  minute, gated on `hour(now() UTC) >= check_in_deadline_utc`, but closed the
  day `(now() at pool tz)::date`. For an IST pool with the default 18:00 UTC
  deadline those two disagree from 18:30 UTC — so from **00:00 IST** it closed
  the day that had just begun: graces burned at midnight, fines once graces ran
  out, and because `last_processed_date` then pointed at the new day, the real
  day was skipped, so genuine check-ins went uncredited. Fixed by giving the
  system one shared notion of time (`pool_deadline_at` / `pool_closing_day`)
  and asserted in `anti_cheat_test` TESTs 1–2.
- **A verdict notification was being dropped silently.** It used the social
  `verdict` type, so quiet hours ate it. Anything that costs money is
  `is_critical`.
- **The SQL test runner reported 216 suites green while reading zero
  assertions** — `psql` writes `RAISE NOTICE` to stderr and the runner only read
  stdout. It now reads both, and treats a zero-assertion suite as a failure.
- **The ghost organiser.** `create_pool` set `creator_id` but never inserted a
  `pool_members` row, so the organiser could not check in, could not pay, and
  `activate_pools` would *cancel* a pool with creator + 1 joiner. Fixed with a
  backfill in migration 0019.
- **Write grants had leaked to `authenticated`** on seven money and ops tables,
  including the one holding the webhook signing secret. RLS was still blocking
  it, but the second axis mattered; migration 0026 revoked them.
- **Metro serves a stale bundle** after a mid-edit syntax error, and the browser
  console keeps showing the old error. Restart with `--clear`.
- **`expo export` is the definitive check** that code is valid, when the preview
  is lying to you.
