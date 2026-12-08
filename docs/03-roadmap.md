# CONQR — Feature Roadmap

**Updated 2026-12-08.** Status is read from `docs/00-implementation-scope.md`, which stays the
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

## The one thing to understand about what is missing

**Money can come in. Nothing can send it back out.**

- `complete_pool` marks the pool and its members completed. It does **not** work out who won.
- `payout_rule` (`winner_takes_all` / `top_3_split` / `proportional`) is stored on every pool,
  shown in the UI, and **never used to compute anything**.
- Nothing anywhere inserts a `payout` transaction. The wallet's payouts filter renders and
  stays empty by construction.
- `activate_pools` cancels a pool that is short of members — and **does not refund it**. The
  code even says so: *"Otherwise cancelled (refunds are F5)."*

So today a 30-day pool ends with ₹2,095 of real member money sitting in the ledger, no winner
named, and no way to return a cancelled pool's buy-ins. The wallet meanwhile tells people
*"On today's standing you'd take ₹1,780"* — a promise nothing in the system can keep.

Everything else on this list is a feature. **This is the product not working.**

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

## Tier 0 — the product does not work without these

| | Item | Why it is here |
|---|---|---|
| ○ | **F5.8 Payouts** | Nothing determines a winner and nothing pays one. The single largest gap in the product. |
| ○ | **F5.9 Refunds** | A pool cancelled for being short of members keeps everyone's money. |
| ⏸ | **F5.2 Buy-in via Checkout** | Blocked on Razorpay credentials. Until then no real rupee moves. |
| ⏸ | **F5.3 UPI Autopay mandate** | Blocked, and the riskiest integration left: registration, in-app approval, failure modes, cancellation. |

F5.8 and F5.9 are **not blocked** — the payout *rules* and refund *logic* can be written,
tested and settled through the existing simulator exactly as the buy-in was. Only the final
transport (Razorpay Route) needs credentials. There is no reason to wait.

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
