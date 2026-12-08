# CONQR — working agreement

India-first accountability app: friend pools, real-money stakes, daily photo
check-ins, automated UPI-Autopay fines, pot payouts. INR only.

## Source of truth
The 8 `.docx` specs in `docs/` (SRS, FRS, UseCases, HLD, LLD, BuildBible,
Extended Spec v2 India, India Edition v2) are **canonical**. Read them; do not
guess. Working trackers I keep current:
- `docs/00-implementation-scope.md` — F-numbered checklist. **Update the
  checkboxes as features complete**, and record what was deliberately deferred
  and why (don't silently mark a partial item done).
- `docs/04-app-flow-and-test-guide.md` — every flow the app supports, how it
  works underneath, and how to test it. **Every feature updates this file in the
  same commit**: a row in the at-a-glance table, a walkthrough with the route
  and the seed login, and the suite that defends it. A feature that isn't in
  there isn't finished. Rewrite stale text; don't append to it.
- `docs/05-e2e-test-plan.md` — the tickable script that exercises every built
  feature, with the login, the taps, the expected result and the SQL to confirm
  it. **Every feature adds its tests here in the same commit.** Verify each
  command actually runs before writing it down — a test plan with a wrong
  command is worse than none.
- `docs/01-build-order.md` — dependency graph + serial order.
- `docs/02-dev-runbook.md` — daily commands, troubleshooting, Supabase ops.
- `docs/architecture/{authorization,database,environments}.md`

## How to work
Build the **real production product**, not an MVP prototype. No shortcuts for
free-tier limits. One feature at a time — never silently batch large modules.

**Before each feature**, show a `Current Feature` card:
Goal · Files affected · Database changes · Backend · Frontend · Edge Functions ·
Components · Expected Result. Name anything being deferred, with the spec
reason.

**After each feature**, give an implementation report:
✅ Completed · Files Added · Files Updated · Database Changes · APIs Created ·
UI Screens · Components · Testing Status · Pending Items · Next Feature.
Then **pause** and state the next feature — don't roll on.

## Don't claim done until it's verified
Work the ladder that applies: typecheck → lint → unit tests → live-DB SQL
(including adversarial/negative cases) → REST with a real JWT → web E2E →
on-device. For anything touching money or permissions, write an actual
assertion harness and run it twice to prove idempotency. Clean up test data
afterwards.

Report outcomes faithfully. If a test fails, show it. If a heuristic is a
proxy rather than the real algorithm, say so. If something can't be closed in
code (e.g. an external CRON heartbeat), leave the scope item open and say why
rather than rounding up to done. A wrong statement about money is worse than
an unfinished feature.

Close a feature by telling Avanish **how to try it on their phone** — the route
to tap, and which seed login exercises the path (`123456` is the dev OTP).

## Engineering invariants
- **RBAC first.** Everything resolves through `@conqr/authz` (capability +
  scope/persona). RLS is the real boundary; client `useCan()` only gates UI.
- **Never** rely on client `insert().select()` where the SELECT policy depends
  on the new row — use a `SECURITY DEFINER` RPC that returns it. See
  `create_pool` (0012), `join_pool` (0011), `submit_check_in` (0014).
- **Derived money is a cache, never a counter.** Pot/XP/counts are recomputed
  with SUM/COUNT over ledgers.
- The **CRON is the single writer** of streaks/XP/compliance. Payments stay
  decoupled: the CRON writes fines as `pending`; the Razorpay worker charges.
- IST-aware dates: store `checkin_date`/`event_date` explicitly — UTC `DATE()`
  is wrong for 5.5h around IST midnight.
- **One notion of "which day".** Never mix a UTC hour with a pool-local date:
  `check_in_deadline_utc` is a UTC hour-of-day and `(now() at pool tz)::date`
  stops naming the same day the moment the local date rolls. Everything that
  asks "has today closed?" goes through `pool_deadline_at` / `pool_closing_day`.
  Getting this wrong fined every IST member at midnight — see flow guide §6.
- **Grade every signal by what it proves.** A byte hash is proof, a perceptual
  hash is strong, a shared install is a coincidence worth a look, and an EXIF
  tag proves nothing — a moderator must be able to tell which is which without
  knowing how any of it works. Machine flags HIDE a check-in and queue it; they
  never fine, never reset a streak, and a human overrules them.
- **The client never asserts anything that costs money.** The liveness prompt
  is server-issued and persisted; the device clock is recorded as evidence and
  is never a gate; the published check-in photo is written by the watermark
  worker alone — members have no write access to the `check-ins` bucket.
- **Workers are never on the critical path.** The CRON writes fines and the
  charger collects them; `submit_check_in` counts the day and the watermark
  worker stamps the photo. If a worker is down, the thing that costs money has
  already happened correctly and the worker retries.
- Clean Architecture, SOLID, feature-first folders, atomic UI, strict TS.
  No God components, no duplicated logic, no huge files.

## Money rules (learned the hard way; do not relax)
- **Every settlement goes through `apply_payment_event`**, which is service-role only. A
  client must never be able to mark its own payment succeeded — and that now covers money
  going OUT as well: payouts and refunds settle through the same function, and an inbound
  event sent against an outbound row is refused (`direction_mismatch`).
- **A pot is conserved.** For every settled pool, net payouts + platform fee + GST equals
  the pot to the paisa, and no pool can pay out more than it holds. Derive the fee as the
  remainder of what reached members rather than computing it twice, or rounding will leak.
- **One ranking.** `pool_final_ranking` decides both what the wallet quotes and what
  settlement pays. Never write a second copy of that ordering: two copies drift, and the
  drift means telling someone ₹1,780 and paying them something else.
- **Four layers of idempotency, all load-bearing:** unique `provider_event_id` (a replayed
  webhook is a no-op), terminal states are terminal (a late failure cannot un-succeed a
  settled payment), unique `idempotency_key`, and the pot recomputed rather than incremented.
- **Participation without paying is only legal in a FREE pool.** Paid pools gate check-ins
  on a settled buy-in, and `activate_pools` counts only settled members, so a pool never
  starts around a pot that does not exist.
- **A live provider cannot be configured without the RBI pre-debit gate** — enforced by
  trigger. Enabling it delays every fine by 24h; that is the law, so the copy says
  "charged tomorrow", never "charged tonight".
- **Before any live provider:** revoke `simulate_payment` from `authenticated`, configure the
  heartbeat URLs (runbook §4), and set `requires_pre_debit_notice`.
- Anything touching money gets an assertion harness in `supabase/tests/`, run twice to prove
  idempotency. `pnpm test:db` runs all of them twice; there are 355 assertions — keep them green. Storage policies and Edge Functions cannot be asserted from SQL — `pnpm test:pipeline` covers those over HTTP.

## Design is a core feature
Reference feel: Apple Liquid Glass × Linear/Revolut restraint × Snapchat
playfulness × BeReal. **Subtle and professional — never neon/gradient-AI.**
Typography is locked (Space Grotesk display/money, Inter UI). Colors come from
semantic theme roles via `useTheme()` — **never hardcode hexes in screens** —
and dark + light are both first-class; check both. Floating dock, not an
edge-anchored tab bar. Every screen ships loading / empty / error / success
states, skeletons, haptics, transitions, accessibility. No ugly placeholders.

Product voice is English — direct, a bit savage, never cruel ("He missed. You just
got richer."). Avanish ruled out Hinglish copy on 2026-10-06.

## Platform notes
Expo **SDK 54** (pinned to Avanish's Expo Go) — see `apps/mobile/AGENTS.md`.
Known preview traps (Reanimated `entering` blank on web, Metro HMR staleness
needing `--clear`, `goBack()` over `router.back()`) are in the runbook.
**Never use `Alert.alert`** — it is a silent no-op on react-native-web, so the
button simply does nothing in the browser preview. Use `ConfirmSheet` (yes/no)
or `ChoiceSheet` (pick one) from `src/ui`.
