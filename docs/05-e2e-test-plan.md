# CONQR — End-to-End Test Plan

**What this is:** a script to work through, top to bottom, that exercises every
feature built so far. Each test has an ID, the login to use, what to tap, what
should happen, and how to confirm it in the database.

**How this differs from [the flow guide](04-app-flow-and-test-guide.md):** that
one explains how the system works. This one is a checklist you tick. If a test
fails, quote its ID.

**Maintenance rule:** every feature adds its tests here in the same commit it
lands, alongside its entry in the flow guide. A feature with no test here is
not finished.

Last updated: 2026-12-08 · covers everything through **F5.8 / F5.9 (money out)**.

---

## 0. Before you start

Three processes, in this order. The second and third are easy to forget and
each produces a confusing failure if missing.

```bash
supabase start
```

```bash
pnpm db:reset
```

```bash
supabase functions serve --no-verify-jwt
```

```bash
pnpm --dir apps/mobile start
```

- **Without `functions serve`** every check-in photo sits at *Stamping the
  photo…* forever (T40 will fail and nothing else will explain why).
- **`pnpm db:reset` restarts the storage container**, and Kong caches a
  negative DNS entry for it. If image uploads 502, run
  `docker restart supabase_kong_CONQR`, wait ten seconds, then
  `pnpm seed:images`.
- **Re-run `pnpm db:reset` between full passes.** Several tests are
  one-way (a cleared report cannot be un-cleared).

The dev OTP is **`123456`** for every seed number.

### The seed world

| Login | Who | State you will use them for |
|---|---|---|
| `9800000001` | **Avanish** | admin + operations. The only moderator. 5-day streak in 75 Hard Boyz. |
| `9800000002` | Priya | 5-day streak; has a flagged check-in with **no dispute** (use for the 24h window). Also pending in Subah 5 Baje Club. |
| `9800000003` | Rahul | 2-day streak, 1 miss; flagged check-in that **already has a dispute**. |
| `9800000004` | Sneha | **pending** member of Subah 5 Baje Club — pre-start and buy-in states. |
| `9800000005` | Arjun | active in No Sugar Squad (₹99 pool). |
| `9800000006` | **Kabir** | **delinquent**, with one ₹99 fine whose retries are exhausted. The Pay Now path. |
| `9800000007` | Meera | creator persona, owns No Sugar Squad. |

| Pool | Status | Buy-in | Fine | Pot |
|---|---|---|---|---|
| 75 Hard Boyz | active | ₹499 | ₹99 | ₹2,095 |
| No Sugar Squad | active | ₹99 | ₹25 | ₹198 |
| Subah 5 Baje Club | pending | ₹199 | ₹49 | ₹0 |

---

## 1. Automated gates — run these first

They cover everything you cannot see by tapping, and they take about two
minutes. If any of these is red, stop; the manual pass will only confuse you.

| ID | Command | Expected |
|---|---|---|
| **A1** | `pnpm --dir apps/mobile exec tsc --noEmit` | no output |
| **A2** | `pnpm --dir apps/mobile exec eslint .` | no output |
| **A3** | `pnpm -r test` | 87 passed (explainer) + 27 passed (authz) |
| **A4** | `pnpm test:db` | **Green: 355 assertions, 13 suites, twice** |
| **A5** | `pnpm test:pipeline` | **Green: 28 checks** (needs `functions serve` + a fresh `db:reset`) |
| **A6** | `pnpm test:moneyout` | **Green: 24 checks**. Completes a pool, so `pnpm db:reset` after |

A4 runs every suite **twice** — the second pass is the idempotency proof, and
a suite that asserts nothing is reported as a failure rather than a pass.

---

## 2. The manual script

### A · Identity and profile (F1.x)

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T1** | — | Open the app signed out | Phone screen: "Real money on the line." |
| **T2** | — | Enter `9800000001`, **Send OTP** | OTP screen, "Resend in 30s" counting down |
| **T3** | — | Enter `123456` | Lands on Home with 75 Hard Boyz |
| **T4** | — | Enter a wrong OTP (`000000`) first | Refused with an error, not a crash; you stay on the OTP screen |
| **T5** | avanish | Profile tab | Your username, XP, theme options, Settings, Sign Out |
| **T6** | avanish | Switch theme light ⇄ dark | Everything stays legible; no white-on-white, no black-on-black |
| **T7** | avanish | Profile → **Sign Out** | Back to the phone screen; relaunching does not restore the session |

**T8 — account deletion (F1.5, partial).** Settings → Delete account exists and
explains itself. **Do not run it on a seed login you still need.**

---

### B · Pools (F2.x)

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T9** | avanish | Home → **＋ / Create pool** | 4 steps: Vibe → Stakes → Schedule → Review |
| **T10** | avanish | Try a ₹50 buy-in | Refused — stakes are all-or-nothing: either free, or buy-in ₹99–5,000 with a fine ₹25–500 that does not exceed the buy-in |
| **T11** | avanish | Finish a pool with real stakes | Pool-created screen with an invite code |
| **T12** | avanish | Open the new pool | **You are a member of your own pool** — you appear on the leaderboard and can check in. (This was a shipped bug: the organiser used to be a ghost.) |
| **T13** | sneha | Join pool → paste the invite code | Pool preview, then **Join Pool** |
| **T14** | sneha | Paste the same code again | "Already joined" — not a duplicate membership |
| **T15** | sneha | Paste nonsense (`ZZZZZZ`) | A clean "not found", not a crash |
| **T16** | avanish | Open **75 Hard Boyz** | Order is deliberate: pot → readiness → anything you owe → check-in → invite → feed → rules (collapsed) → destructive actions last |
| **T17** | avanish | Leaderboard tab in the pool | Four members, ranked, your row highlighted |

---

### C · Check-ins (F3.x, F11.1)

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T18** | avanish | Pool → **Check in / Replace today's check-in** | Camera opens. **There is no gallery button** — camera only |
| **T19** | avanish | Look at the top of the camera | On roughly one day in three, a liveness prompt ("Show 2 fingers"). It came from the **server**, not the app |
| **T20** | avanish | Take a deliberately blurry photo | A warning, but you are still allowed to post |
| **T21** | avanish | Post it | Success screen with your streak, then back to the pool |
| **T22** | avanish | Watch the feed card | Briefly *Stamping the photo…*, then the stamped photo appears |

**T23 — the stamp.** The published photo carries pool · pool-local date ·
server time · @handle burned into the bottom, plus the challenge if one was
issued. Run this **after T21**, and look at the newest row — the seeded
check-ins were inserted directly and never went through the worker, so they
have no hash:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select image_status, substring(image_sha256,1,12) sha, phash, blur_score, watermarked_at from public.check_ins order by server_received_at desc limit 3;"
```

**T24 — the server owns the challenge.** A row appears the moment you open the
check-in screen, and the prompt is then fixed for that pool/user/day — opening
it again cannot re-roll it:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select pool_id, user_id, prompt, issued_at from public.check_in_challenges;"
```

**T25 — the engine closes the right day.** `closing` must never be today
unless today's deadline has genuinely passed:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select name, public.pool_closing_day(id) closing, public.pool_deadline_at(id,(now() at time zone timezone)::date) todays_deadline, now() from public.pools where status='active';"
```

**T26 — a suspended account cannot check in.** Suspend yourself, try, then
undo:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "update public.users set suspended_until=now()+interval '1 day' where username='avanish';"
```
Try to check in → refused, "Your account is suspended." Then:
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "update public.users set suspended_until=null where username='avanish';"
```

---

### D · Feed, reactions, comments, reporting (F4.x)

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T27** | avanish | Pool → Feed | Check-ins and engine events interleaved, newest first |
| **T28** | avanish | Tap 🔥 on someone's check-in | Fills instantly (optimistic), count rises, haptic |
| **T29** | avanish | Tap it again | Un-reacts; the count goes back |
| **T30** | avanish | Open comments on a check-in | Existing thread; post one; it appears immediately |
| **T31** | avanish | **⋯** on a check-in → report | A **sheet** with four reasons — not an OS dialog. Cancel closes it |
| **T32** | avanish | Report it for real | "Reported." Three reports hide a check-in |
| **T33** | avanish | Scroll the feed | Events read in the product voice — "Kabir Singh's miss just made everyone else richer" |

---

### E · Money in — buy-in (F5.1, simulated)

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T34** | sneha | Subah 5 Baje Club → **Pay your buy-in** | The simulated checkout sheet, ₹199 |
| **T35** | sneha | Choose the **failure** outcome | Declined. You are **not** in the pot and cannot check in |
| **T36** | sneha | Pay again, choose success | Settled. You appear in the pot and the member count |
| **T37** | sneha | Pay the same buy-in twice | The second is a no-op — "Already paid", pot unchanged |

**T38 — the pot is recomputed, never incremented.** After T36:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select p.name, p.total_pot, (select coalesce(sum(t.amount),0) from public.transactions t where t.pool_id=p.id and t.status='succeeded' and t.transaction_type in ('deposit','fine')) as recomputed from public.pools p;"
```
`total_pot` and `recomputed` must match for every pool.

---

### F · Money owed — fines, retries, Pay Now (F5.4–F5.7)

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T39** | kabir | Open 75 Hard Boyz | **You are locked out**: delinquent, with an outstanding ₹99 whose retries are exhausted |
| **T40** | kabir | Try to check in | Refused — clear the fine first |
| **T41** | kabir | Tap **Pay now** on the fine | Checkout sheet; choose success |
| **T42** | kabir | Back on the pool screen | Delinquency lifts **immediately** and check-in unblocks |

**T43 — paying lifted it for the right reason:**

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select u.username, pm.status, pm.fines_paid from public.pool_members pm join public.users u on u.id=pm.user_id where u.username='kabir_x';"
```
`status` = `active`, `fines_paid` = 99.

**T44 — the RBI pre-debit gate.** A live provider cannot be configured without
it; this must **refuse**:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "update public.payment_config set is_live=true, requires_pre_debit_notice=false;"
```
Expect an error from the trigger. Nothing should change.

---

### G · The engine (F6.x)

**T45 — run a day, twice.** Forced, because outside the deadline hour the job
correctly does nothing and you would learn nothing:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.process_check_ins(null,'900d0001-0000-4000-a000-000000000001');" -c "select public.process_check_ins(null,'900d0001-0000-4000-a000-000000000001');"
```

First run: `members_processed` greater than zero. **Second run: zero**, because
`last_processed_date` makes it exactly-once per member-day. That is the whole
guarantee — run it a third time if you like, it stays zero.

Undo it so the rest of the script behaves:
```bash
pnpm db:reset
```

**T46 — fines land as `pending`, never charged by the engine:**

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select status, count(*) from public.transactions where transaction_type='fine' group by status;"
```

**T47 — activation counts only settled members:**

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.activate_pools();" -c "select name, status from public.pools;"
```
Subah 5 Baje Club starts on its start date **only** if enough members have a
settled buy-in.

---

### H · Observability (F6.7)

**T48 — health:**
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select * from public.cron_health order by is_critical desc, job_name;"
```

**T49 — the watchdog notices silence.** Backdate a job's last run and confirm
an alert is raised:
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "update public.cron_runs set started_at=now()-interval '3 hours', finished_at=now()-interval '3 hours' where job_name='process-checkins'; select public.cron_watchdog(); select job_name, kind, detail from public.cron_alerts where cleared_at is null order by raised_at desc limit 5;"
```

**T50 — the watermark sweeper is honest when unconfigured:**
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.process_check_in_images(5);"
```
Must report `"configured": false` rather than claiming success.

---

### I · Notifications (F6.3, F8.x)

**T51 — quiet hours and the daily cap.** 22:00–07:00 IST suppresses anything
not critical; money and verdicts always get through:
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select type, is_critical, category from public.notification_types order by is_critical desc, type;"
```

**T52 — the queue:**
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select type, title, status, created_at from public.notifications order by created_at desc limit 10;"
```

**T53 — push token.** On a real device the token registers on launch. On web
it does not, and the console says so — that is expected, not a failure.
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select username, push_token is not null as has_token from public.users;"
```

---

### J · Wallet (F7.1, F7.2)

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T54** | avanish | Wallet tab | Leads with **In play**, not a balance |
| **T55** | avanish | Look for "Add money" | **There is none, anywhere.** CONQR holds no customer funds — a stored-value wallet is a Prepaid Payment Instrument and needs an RBI licence |
| **T56** | avanish | Lifetime block | Paid in · Lost to fines · Won · Net · Pools finished · Win rate |
| **T57** | avanish | Filter: All / Paid / Received / Owed | The ledger filters; each row shows its settlement status |
| **T58** | kabir | Wallet | Shows the outstanding ₹99 as owed, and the written-off fine as written off |

---

### K · Anti-cheat (F11.1, F11.2)

**T59 — members cannot write the published bucket.** This must be refused —
if it succeeds, the watermark is worthless:

```bash
pnpm test:pipeline
```
(Check `member CANNOT write the published bucket` passes.)

**T60 — the byte hash catches an identical repost.** Covered by `test:pipeline`
(`byte-identical reuse is detected`).

**T61 — the perceptual hash catches a re-save.** Also `test:pipeline`
(`but the perceptual hash does` — expect a distance well under 10 of 64).

**T62 — see it as a moderator.** avanish → Settings → Staff → Moderation queue.
A re-saved photo appears **with nobody having reported it**, labelled
*Same photo, re-saved*, with a graded finding like
`◆ SAME PHOTO RE-SAVED — 7 OF 64 BITS DIFFER`.
The grading is deliberate — ● proof, ◆ strong, ○ a hint.

**T63 — strikes.** Uphold a report, then:
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select u.username, s.reason, s.created_at, s.expires_at from public.user_strikes s join public.users u on u.id=s.user_id order by s.created_at desc;"
```
Upholding the **same** check-in twice must still leave one strike.

**T64 — three strikes suspends**, and the suspension actually blocks a
check-in (same as T26).

---

### L · Moderation (F11.3)

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T65** | priya | 75 Hard Boyz | Above the check-in button: *"Your … check-in is under review — 23h left to explain yourself"* |
| **T66** | priya | **Explain what happened** → type 5 characters | Refused — one word is not a defence (minimum 20) |
| **T67** | priya | Type a real explanation → **Send** | Card switches to *"Your explanation is with a moderator."* |
| **T68** | priya | Try to dispute again | Refused — one dispute per check-in, not an appeal loop |
| **T69** | rahul | 75 Hard Boyz | His check-in already has a dispute: the waiting state |
| **T70** | sneha | Settings | **No Staff section.** Moderation is invisible to ordinary members |
| **T71** | avanish | Settings → Staff → Moderation queue | Flagged items, oldest first, with photo, reasons, the 48h clock and the accused's own words |
| **T72** | avanish | **Clear it** | Confirmation **sheet** (not an OS dialog) → the check-in returns to the feed |
| **T73** | avanish | **Uphold** on another | Streak resets, the day counts as a miss, **exactly one** fine is queued, and a strike is issued |

**T74 — the verdict is on the record and the author was told:**
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select action, verdict, note, created_at from public.moderation_actions order by created_at desc;" -c "select type, title from public.notifications where type='moderation_verdict' order by created_at desc limit 5;"
```

**T75 — upholding cannot double-charge alongside the engine:**
```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select user_id, amount, status, idempotency_key from public.transactions where transaction_type='fine' and status='pending';"
```
One row per member per day, no duplicates.

---

### N · Money out — payouts and refunds (F5.8, F5.9)

The loop that was missing. Run these in order; they mutate the database, so
`pnpm db:reset` when you are done.

| ID | Login | Do this | Expect |
|---|---|---|---|
| **T81** | — | Finish a pool (command below) | No error |
| **T82** | avanish | Wallet | *"₹1,971 is waiting for you — we just need a UPI ID to send it to. Nothing is lost."* Not styled as a failure |
| **T83** | avanish | Lifetime block | **Won is still ₹0** — the money is queued, not received |
| **T84** | avanish | Ledger | *Winnings · 75 Hard Boyz · **SCHEDULED** · +₹1,971*, and a *Platform fee · −₹124* |
| **T85** | avanish | **Add your UPI ID** → `nonsense` | Refused: "That doesn't look like a UPI ID" |
| **T86** | avanish | Enter `avanish@ybl` → Save | Card becomes *"Where your winnings go"* with the handle marked DEFAULT |
| **T87** | — | Run the worker (below) | `{"ready": 1, "awaiting_destination": 0}` |
| **T88** | avanish | Reload Wallet | **Won ₹1,971**, Net **+₹1,472**, win rate **100%**, ledger row **SETTLED** with a UTR |

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.complete_pool('900d0001-0000-4000-a000-000000000001','ended',(now() at time zone 'Asia/Kolkata')::date);"
```

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.disburse_payouts(20);"
```

**T89 — the books balance.** The assertion that matters most: everything that
left the pot is accounted for, to the paisa.

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select p.name, p.total_pot, coalesce(sum(r.net_amount),0) paid, (select coalesce(sum(t.amount),0) from public.transactions t where t.pool_id=p.id and t.transaction_type='platform_fee') fee_plus_gst from public.pools p join public.pool_results r on r.pool_id=p.id group by p.id, p.name, p.total_pot;"
```

`paid + fee_plus_gst` must equal `total_pot` exactly.

**T90 — the quote equals the payment.** While a pool is still running, the
wallet's estimate comes from the same function that settles it:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select user_id, net_amount from public.compute_pool_payouts('900d0003-0000-4000-a000-000000000003');"
```

**T91 — losers are told plainly.** Log in as `9800000003` (rahul) after T81
and open the pool: his result is recorded with a rank and a reason, and he is
paid nothing.

**T92 — refunds.** A pool cancelled for being short of members returns every
rupee, with no fee:

```bash
docker exec -i supabase_db_CONQR psql -U postgres -d postgres -c "select public.refund_pool('900d0002-0000-4000-a000-000000000002','not_enough_members');" -c "select transaction_type, status, amount from public.transactions where pool_id='900d0002-0000-4000-a000-000000000002';"
```

There must be **no** `platform_fee` row, and any pending fine must now read
`written_off`.

**T93 — a member cannot move money.** All of these must be refused over REST
(covered automatically by `pnpm test:moneyout`): `settle_pool_payouts`,
`refund_pool`, `disburse_payouts`, `apply_payment_event`,
`pending_disbursements`.

---

### M · Cross-cutting

| ID | Do this | Expect |
|---|---|---|
| **T76** | Walk every screen in **both** themes | Both are first-class; no hardcoded colours showing through |
| **T77** | Kill the network mid-app | An offline banner, not a white screen |
| **T78** | Every list you can reach | Loading skeletons, then content or a real empty state — never a bare spinner forever |
| **T79** | Every destructive button | Asks first, in a themed sheet |
| **T80** | Read the copy as you go | English throughout, direct, never cruel. **No Hinglish** (ruled out 2026-10-06) |

---

## 3. What you cannot test yet, and why

Do not go hunting for these — they are not built, and the scope doc records
each as open.

| Area | State |
|---|---|
| **Real payments** | Razorpay is **simulated**. F5.2/F5.3 are blocked on credentials. The state machine, idempotency and the RBI gate are all real; only the provider is stubbed. |
| **Razorpay Route** | Payouts and refunds work end to end on the simulator; only the real disbursement transport is missing, with F5.2/F5.3. |
| **NSFW detection** | The *enforcement* is built and tested; **no classifier is wired**. Unconfigured, it is a no-op. |
| **Explore tab** | A placeholder. F10.x (discovery, spectator, sharing) is open. |
| **Notification preferences UI** | The rules engine is real; there is no settings screen yet. Prefs are DB-only. |
| **XP, badges, streak UX, power-ups** | F9.x open. XP accrues; there is no screen for it. |
| **Financial dashboard** | F11.4 partial — the moderation half is done, GMV/fees/reconciliation is not. |
| **Abuse limits** | F11.5 open — no pool-creation rate limit or max-active-pools cap. |
| **EXIF as evidence** | Recorded, but **unverifiable by design**: the client compresses before upload, which strips EXIF. It is a label for a moderator, never a gate. |

---

## 4. Traps that will waste your time

Each of these has cost a session already.

- **Nothing happens when you tap a confirm button on web.** `Alert.alert` is a
  silent no-op on react-native-web. Everything now uses `ConfirmSheet` /
  `ChoiceSheet`; if you ever see a dead button, that is the cause.
- **The browser console shows an error that is not real.** The console buffer
  survives reloads and server restarts. Check the DOM or the network tab
  before believing it.
- **Metro serves a stale bundle** after a mid-edit syntax error. Restart with
  `--clear`.
- **Camera does not work in the browser preview.** Check-in capture is
  device-only; everything else is testable on web.
- **Storage 502s right after `db reset`** — `docker restart supabase_kong_CONQR`.
- **Photos stuck at "Stamping the photo…"** — `supabase functions serve` is
  not running.

---

## 5. Release checklist

Before anything ships to a real user, on top of a green run of §1 and §2:

- [ ] `revoke execute on function public.simulate_payment(...) from authenticated` — a client must never be able to settle its own payment
- [ ] `payment_config.requires_pre_debit_notice = true` before `is_live`
- [ ] CRON heartbeat URLs configured (runbook §4) — the one thing that cannot be closed from inside the database
- [ ] `anti_cheat_config.watermark_function_url` + service key set to the deployed function
- [ ] Terms and Privacy Policy written (currently a toast saying "coming soon")
- [ ] A real NSFW provider configured, or the feature consciously shipped without one
