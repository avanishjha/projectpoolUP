# CONQR — Dependency Graph & Build Order

## Dependency graph

```mermaid
graph TD
    F01[F0.1 Monorepo & tooling] --> F02[F0.2 Authorization core]
    F02 --> F03[F0.3 Database schema]
    F03 --> F04[F0.4 RLS policies]
    F01 --> F05[F0.5 Supabase setup]
    F05 --> F03
    F01 --> F06[F0.6 Design system]
    F06 --> F07[F0.7 App shell]
    F04 --> F11[F1.x Authentication & profile]
    F07 --> F11
    F11 --> F21[F2.x Pools: create/join/detail]
    F21 --> F31[F3.x Check-ins]
    F31 --> F41[F4.x Feed & social]
    F21 --> F51[F5.1 Razorpay foundation]
    F51 --> F52[F5.2 Buy-in]
    F51 --> F53[F5.3 UPI Autopay mandate]
    F52 --> F61[F6.1 CRON engine]
    F53 --> F61
    F31 --> F61
    F61 --> F55[F5.5-5.7 Retry / manual pay / pre-debit]
    F61 --> F58[F5.8 Payouts]
    F58 --> F71[F7.x Wallet]
    F61 --> F81[F8.x Notifications]
    F41 --> F91[F9.x Gamification]
    F61 --> F91
    F41 --> F101[F10.1-10.2 Explore & spectators]
    F91 --> F105[F10.5-10.6 Creators & Pro]
    F61 --> F111[F11.x Moderation & admin]
    F111 --> F121[F12.x Hardening, testing, deployment]
```

## Build order (serial, one feature at a time)

**Status as of 2026-10-17.** ✅ done · ◑ partial · ⏸ blocked externally · ○ open

| # | ✓ | Feature | Depends on | Why this position |
|---|---|---------|-----------|-------------------|
| 1 | ✅ | F0.1 Monorepo & tooling | — | Everything lives here |
| 2 | ✅ | F0.2 Authorization core | F0.1 | RBAC-first mandate: every later table, screen and function resolves permissions through it |
| 3 | ✅ | F0.3 Database schema | F0.2 | Schema references authz; Build Bible: "if this is not solid, everything on top is fragile" |
| 4 | ✅ | F0.4 RLS policies | F0.3 | Ships with schema while context is fresh; blocks any client code touching data |
| 5 | ✅ | F0.5 Supabase local setup | F0.1 | Lets migrations run + edge functions develop locally |
| 6 | ✅ | F0.6 Design system | F0.1 | Design-first mandate; all screens consume tokens/components |
| 7 | ✅ | F0.7 App shell | F0.6 | Navigation + providers that every feature plugs into |
| 8 | ✅ | F1.1–F1.4 Auth + profile | F0.4, F0.7 | First user-facing flow; unlocks every authenticated feature |
| 9 | ✅ | F2.1–F2.5 Pools (no money) | F1.x | Core object model; payments stubbed behind interface |
| 10 | ✅ | F3.1–F3.5 Check-ins | F2.x | Core daily loop |
| 11 | ✅ | F4.1–F4.6 Feed & social | F3.x | The addictive layer on top of check-ins |
| 12 | ◑ | F5.1 Payment foundation | F2.x | Built provider-agnostic against a **simulator** so the rest of F5 was not blocked on credentials. Real Razorpay is a keys + transport swap. |
| 13 | ⏸ | F5.2–F5.3 Buy-in + mandate | F5.1 | **Blocked on Razorpay credentials.** Simulated buy-in and mandate work end to end today. |
| 14 | ✅ | F6.1 CRON engine core | F3.x | Built **before** real payments, not after: the simulator meant the engine did not have to wait. Plus F5.4 charger, F5.5 retries, F6.2, F6.7 observability. |
| 15 | ✅ | F5.5–F5.7 Retry/manual/pre-debit | F6.1 | Retries, manual "Pay Now" and pre-debit notices all done. Clearing a fine lifts delinquency immediately. |
| 16 | ◑ | F2.6 Pool lifecycle CRONs | F6.1 | Activation (settled-members-only) and auto-complete ✅. 48h pending window and cancellation refunds still open. |
| 17 | ○ | F5.8–F5.9 Payouts + refunds | F6.1 | Completes the money loop |
| 18 | ◑ | F7.x Wallet | F5.8 | F7.1/F7.2 done as a **statement, not a balance** — CONQR holds no customer funds (a stored-value wallet is a PPI needing an RBI licence). F7.3 open. |
| 19 | ◑ | F8.x Notifications | F6.1 | F6.3/F8.1/F8.2 done: queue, quiet hours, daily cap, push tokens, dispatcher. Delivery to a real push service still open. |
| 20 | ○ | F9.1–F9.3 XP/badges/streak UX | F6.1, F4.x | Dopamine layer |
| 21 | ○ | F9.4 Power-ups | F9.1, F5.1 | Purchases + CRON consumption |
| 22 | ○ | F10.1–F10.4 Explore/spectator/share | F4.x | Growth layer |
| 23 | ○ | F10.5–F10.6 Creators + Pro | F10.1, F5.8 | Revenue layer 2 |
| 24 | ○ | F9.5 Seasons | F9.1 | Retention loops |
| 25 | ◑ | F11.x Moderation & admin | F6.1 | **F11.3 done**, **F11.1 done**, **F11.2 done bar NSFW classification** (no model or vision API is wired; the hide/warn/3-strikes path is built and tested). The moderation half of F11.4 is done. The financial dashboard and F11.5 abuse limits are open. |
| 26 | ○ | F12.x Hardening/analytics/testing/deploy | all | Continuous, with a dedicated final pass |

Cross-cutting rules applied to every feature: loading/empty/error/success states, skeletons,
transitions, optimistic updates, accessibility, haptics — per the UX standards. RLS + authz
checks land in the same PR as the feature that introduces the surface.
