# CONQR — Feature Roadmap

**Updated 2026-12-08 (money out shipped).** Status is read from `docs/00-implementation-scope.md`, which stays the
authoritative checklist. This file adds what the checklist doesn't: sequence, what blocks what,
and an honest read on what is left before this can take real money from real people.

Legend: **✅ done** · **◑ partial** (shipped with a named gap) · **⏸ blocked externally** · **○ not started**

---

## Where it stands

| Section | Done | Partial | Open |
|---|---|---|---|
| 0 · Foundation | 7 | 0 | 0 |
| 1 · Auth & Identity | 3 | 1 | 1 |
| 2 · Pools | 4 | 1 | 2 |
| 3 · Check-ins | 4 | 0 | 1 |
| 4 · Feed & Social | 5 | 0 | 1 |
| 5 · Payments | 3 | 2 | 6 |
| 6 · CRON Engine | 6 | 0 | 1 |
| 7 · Wallet | 2 | 1 | 1 |
| 8 · Notifications | 1 | 1 | 2 |
| 9 · Gamification | 0 | 0 | 5 |
| 10 · Growth & Discovery | 0 | 0 | 6 |
| 11 · Trust, Safety & Admin | 2 | 2 | 1 |
| 12 · Platform Quality | 0 | 0 | 10 |
| **Total** | **37** | **8** | **37** |

**305 SQL assertions** across 12 suites, run twice, plus **28 HTTP checks** over storage
policies and the Edge Function.

---

## The hole is closed

Money can now leave. `complete_pool` works out who won, freezes the result in
`pool_results`, and queues payouts; a `*/5` worker sends them; a cancelled
pool refunds every rupee with no fee. **Conservation is asserted for all three
payout rules: net + fee + GST = the pot, to the paisa.**

What is left in money is the real provider: Razorpay Checkout, UPI Autopay
mandates and Route disbursement, all blocked on credentials. Everything they
plug into — the state machine, the four idempotency layers, the compliance
gate, the payout rules — is written and under test against the simulator.

---

## What is built

The whole daily loop runs unattended: sign in → create or join → pay the buy-in → post a
camera-only check-in that the server stamps and hashes → see it in a live feed → at 23:30 IST
the engine judges the day, breaks streaks, queues fines, issues the legally required
pre-debit notice, and 24h later collects.

- **✅ Foundation** — `@conqr/authz` (capabilities, roles, derived personas), 37 migrations,
  RLS on every table, design system, app shell.
- **✅ Identity** — phone OTP, profile, JWT `app_roles` claim. ◑ deletion ships.
- **✅ Pools** — 4-step wizard, invites + deep links, join with preview, detail with a ranked
  leaderboard and start-readiness warning.
- **✅ Check-ins** — camera-only, **server-issued** liveness challenge, server-owned deadline
  and window, rate limits, gated on a settled buy-in.
- **✅ Feed & Social** — unified feed, reactions, threaded comments, reporting with auto-flag.
- **✅ The engine** — four layers of idempotency, per-pool crash isolation, pot always
  recomputed as SUM, a watchdog and an outbound dead-man's switch.
- **✅ Money in** — provider-agnostic layer on a simulator, fine charger, 6h/24h/72h retry
  ladder, delinquency, manual Pay Now, RBI pre-debit notices.
- **✅ Wallet** — a statement, not a balance. No add-money anywhere, because holding customer
  funds is a PPI needing an RBI licence.
- **✅ Anti-cheat** — server watermark, raw SHA-256, perceptual hash, strike ledger with
  suspension.
- **✅ Moderation** — queue, 24h dispute, 48h review, verdicts, false-reporter suspension.

---

## Tier 0 — what is left, and it is all one blocker

| | Item | Why it is here |
|---|---|---|
| ⏸ | **F5.2 Buy-in via Checkout** | Blocked on Razorpay credentials. Until then no real rupee moves. |
| ⏸ | **F5.3 UPI Autopay mandate** | Blocked, and the riskiest integration left: registration, in-app approval, failure modes, cancellation. |
| ⏸ | **F5.8 Razorpay Route** | The payout *rules* ship; only the disbursement transport is missing. A thin shell over `apply_payment_event`, which already handles `payout.processed/failed/reversed`. |

✅ **F5.8 payout rules** and ✅ **F5.9 refunds** are done and settled end to
end on the simulator — see `docs/04-app-flow-and-test-guide.md` §3.5.

---

## Tier 1 — cannot legally or safely launch without these

| | Item | Why |
|---|---|---|
| ○ | **F12.9 Compliance** | DPDP consent, data localisation, breach SOP, 18+ gate. Terms and Privacy are currently a toast saying "coming soon". |
| ○ | **F5.10 GST invoices** | A platform fee is already being computed. Charging it without an invoice is not optional. |
| ○ | **F5.11 Reconciliation** | Daily settlement vs ledger, UTR tracking. You must be able to prove the books. |
| ○ | **F11.5 Abuse limits** | No pool-creation rate limit, no cap on active pools. Trivially abusable today. |
| ○ | **F12.1 Security hardening** | Rate limiting, secrets audit, webhook replay protection. |
| ○ | **F12.7 Error monitoring** | Sentry on app and Edge Functions. Without it, a production failure is invisible. |

Also on the pre-launch checklist, already written down in
[05-e2e-test-plan.md](05-e2e-test-plan.md) §5: revoke `simulate_payment` from
`authenticated`, set `requires_pre_debit_notice` before `is_live`, configure the heartbeat
URLs, point the watermark sweeper at the deployed function.

---

## Tier 2 — the product feels broken without these

| | Item | Why |
|---|---|---|
| ○ | **F3.4 Offline queue** | India, 4G. Losing a day — and being fined — because the network dropped is the worst failure this app can have. |
| ○ | **F2.6 Pool lifecycle** | 48h pending window with reminders, cancellation penalties. Overlaps F5.9. |
| ○ | **F9.1 XP engine** + **F9.3 Streaks UX** | XP already accrues and there is no screen for it. Streaks exist with no progression or milestone moment. |
| ○ | **F12.2 Offline & error handling** | Global error boundaries, retry policies, rollback on failed optimistic updates. |
| ○ | **F12.3 Performance** | Cold start under 3s on a 3GB phone; feed under 2s. Untested against the target device. |
| ○ | **F12.4 Accessibility** | Screen-reader labels, touch targets, reduced motion, a liveness accessibility mode. |
| ○ | **F12.6 Analytics** | No funnel instrumentation, so no way to know what is going wrong. |
| ◑ | **F11.2 NSFW classifier** | Enforcement is built and tested; no model is wired. |
| ◑ | **F11.4 Financial dashboard** | The moderation half is done. GMV, fees, outstanding fines, delinquents are not. |
| ○ | **F6.6 cleanup-images** | 90-day retention. A storage bill, not a bug — until it is. |
| ○ | **F2.7 Free pools** | A separate, Razorpay-free flow. The gate already handles ₹0 pools; the flow does not exist. |

---

## Tier 3 — growth, after launch

Section 9 (badges, power-ups, seasons), section 10 (Explore, spectator mode, referrals,
share cards, creator platform, CONQR Pro), **F8.3 WhatsApp**, **F4.5 pot ticker**,
**F7.3 payment methods**, **F12.5 localisation**, **F12.10 deployment pipeline**.

**F1.2 Google / Apple Sign-In** sits here with one caveat worth remembering: once *any* social
login exists, **Apple Sign-In becomes an App Store requirement**. Adding Google alone is not
an option.

---

## Two scope lines that contradict a product ruling

Hinglish copy was ruled out on 2026-10-06, but three open items still specify it:

- **F8.3** — "Hinglish copy catalog"
- **F8.4** — "all Hinglish notification strings from spec §9/§10"
- **F12.5** — "EN + HI (Hinglish voice)"

These were written from the original spec and have not been revisited since the ruling.
F8.4 should be rewritten as an English catalog; F12.5 needs a decision on whether Hindi is a
real target language or whether the app is English-only. Flagged rather than silently
changed, because it is a product call.
