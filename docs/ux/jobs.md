# Gig and shift work — component map (SRS Addendum 001, AMD-JOB-01..06)

Batch 77 ships the jobs amendment: **gig and shift work** — the sixth
feature surface on the expanded vertical catalogue (AMD-VXT-01). A
KYC-verified member posts a job — a title, a category (delivery,
errand, tutoring, repairs, cleaning, other), fixed pay (₦0.01 to
₦50,000) and a needed-by at most ninety days out. Any other verified
member accepts it: the pay locks in the POSTER's wallet as an escrow
hold the moment the work is agreed — never half-accepted, never
half-paid. The worker stamps the job done — a one-time stamp that
works even when the rail is down. The poster completes the job: every
engaged engagement pays out **atomically** in one statement. A
cancellation is equally atomic: every live engagement — engaged and
disputed alike — refunds in the same breath. Either party who feels
wronged disputes a live engagement; platform moderation resolves it
deterministically: **refund** voids the escrow back to the poster,
**release** pays it to the worker. A job still open thirty days after
its needed-by auto-cancels and refunds everyone — escrow never strands
forever. Gig work introduces no new value machinery: the escrow rides
the AMD-PAY-12 wallet hold and the AMD-PAY-11 paired ledger entries
inside the AMD-PAY-15 settlement gate. Jobs gates under its own `jobs`
vertical, added to the catalogue at sort order 140 by batch 71 —
**KYC-gated, NOT adult-gated, default-on** — gig work is an all-ages
surface; the definers re-prove KYC standing at every use: the gate
enforces the member's own choice, never eligibility.

Free-text stance: the only prose on a job is its **title** — 1 to 120
characters, immutable after posting. An engagement carries no text at
all — job, worker, pay, state and stamps, all structured. There is no
description field, no photo upload, no comment thread; the only other
words on a job card are the copy registry's.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `job_listings` + guard trigger | AMD-JOB-01: poster, title (1–120 chars), category, fixed pay (1–5,000,000 minor, NGN), needed-by (never past, ≤ 90 days out). Terms immutable; `open → completed \| cancelled` — the database enforces it; completed/cancelled require their stamps. |
| Database | `job_engagements` + guard trigger | AMD-JOB-02: job, worker, pay snapshot, unique hold back-reference. At most one LIVE engagement per job (partial unique over engaged, disputed — v1 is single-worker gigs, first-come acceptance). `engaged → paid \| refunded \| disputed`, `disputed → paid \| refunded`; the done stamp rides a same-state exception and never moves twice. |
| Database | `create_job` definer | AMD-JOB-01: re-proves KYC standing, deliberately NOT settlement-gated (posting moves no value); bounded title/category/pay/needed-by; refuses `invalid_title`, `invalid_category`, `invalid_pay`, `invalid_needed_by`. |
| Database | `accept_job` definer | AMD-JOB-02: settlement-gated, KYC re-proved; refuses `unknown_job`, `illegal_state`, `listing_expired` (needed-by passed), `self_accept`, `blocked` (either direction) and `job_taken`; places the escrow hold on the POSTER's wallet in the same call — a hold only constrains availability, so the worker's own call can set the poster's pay aside; `poster_wallet_unavailable` and raw hold outcomes refuse cleanly. Atomic. |
| Database | `mark_job_done` definer | AMD-JOB-03: the worker only, engaged engagements only, deliberately NOT settlement-gated — confirming finished work is always available; refuses `already_marked_done`; never moves value, never blocks a refund. |
| Database | `dispute_job` definer | AMD-JOB-05: EITHER party — worker or poster — live engagements only, deliberately NOT settlement-gated — a dispute is always available, whoever raises it. |
| Database | `complete_job` definer | AMD-JOB-04: poster plus settlement, refuses `not_marked_done` while any engaged engagement lacks its done stamp; every ENGAGED engagement pays out to its worker in one atomic call through `_job_pay_held`; disputed engagements stay put for moderation. |
| Database | `cancel_job` definer | AMD-JOB-04: poster plus settlement; every live engagement — engaged AND disputed — refunds in one atomic statement; an open job with no engagement cancels with nothing moving; a cancelled job never leaves value stranded. |
| Database | `resolve_job` definer | AMD-JOB-05: moderator plus settlement, disputed engagements only. *refund* voids the hold back to the poster; *release* pays it to the worker. |
| Database | `expire_stale_jobs` definer | AMD-JOB-06: a job still open 30 days after its needed-by auto-cancels with full refund. Raises if the settlement gate is off. |
| Database | `job_log` + guard trigger | AMD-JOB-06: every transition and row-level marker, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-JOB-06: open listings discoverable; engagements and log entries party-or-moderator; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-JOB-06: `dsar_export` gains a `jobs` key per job with role, terms, stamps and engagement history; `wallet_reconciliation` gains `openJobDisputes`, `oldestJobDisputeSeconds` and `stuckJobEngagements` beside the event keys. |
| Edge | `jobs.ts` + `routes/jobs.ts` | 12 routes: create, open list, mine, read one (with engagements and log), cancel, accept; engagements mine, mark-done, dispute; complete; moderation queue and resolve. Value moves only inside `withSettlement` — exactly four endpoints (cancel, accept, complete, resolve); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/jobs/*` templates map to the `jobs` vertical — a caller who narrowed jobs off gets the same neutral 403 (AMD-VERT-03). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/jobs.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row), deterministic ₦ formatting (no locale APIs), the needed-by countdown label, category labels, state and engagement badges, and the accept/cancel/complete/mark-done/dispute action rules mirroring the state machine — dispute available to either party. |
| Parity | Go / Rust / Python mirrors | The `/v1/jobs` → jobs mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**An errand run (AMD-JOB-01/02).** A verified member posts "Pickup at
Mile 12 market" — errand, ₦3,500, needed by Friday. The listing sits
on the open board. A worker accepts: the ₦3,500 locks as an escrow
hold on the poster's wallet in the same instant — the poster posted on
Tuesday while the rail was down, the acceptance on Wednesday when it
came back, and the listing never moved a kobo until the work was
agreed. A second worker answers `job_taken` — one job, one worker.
Every card always showed the same numbers the ledger moved.

**The done stamp (AMD-JOB-03).** Friday evening, the parcel is
delivered. The worker taps done — a stamp that sticks exactly once.
The rail hiccups that evening; the stamp lands anyway, because
confirming work never needed the settlement gate. A stamped worker and
an unstamped one refund identically if the job cancels — the stamp is
a record, not a forfeiture.

**A completed job (AMD-JOB-04).** The poster sees the done stamp and
completes the job: the engaged engagement pays ₦3,500 to the worker in
one atomic statement. The poster's wallet balance, untouched since the
hold was placed, finally moves — availability had been carrying the
weight all along. Had the worker never stamped done, the completion
would have answered `not_marked_done`: nobody pays for unconfirmed
work.

**A disputed job (AMD-JOB-05).** The poster says the parcel arrived
damaged and disputes — the worker could have raised the same dispute;
either party freezes the pay. The escrow stays parked, resolvable both
ways. Moderation refunds (the poster is made whole) or releases (the
worker is paid). There is no silent state: a disputed engagement
appears in reconciliation within the same second.

**A cancellation (AMD-JOB-04).** The poster's plans change before
anyone accepts: the job cancels with nothing moving at all. After an
acceptance, the same cancel refunds the live engagement — engaged and
disputed alike — in the same atomic statement. Nobody queues for a
refund; nobody waits on moderation for money a cancelled job was
holding.

**The clock (AMD-JOB-06).** A member posts a tutoring job, a worker
accepts, and both disappear. Thirty days after the needed-by, the
janitor auto-cancels: the listing closes cancelled and the escrow
voids back to the poster. Escrow never strands forever.

## What is deliberately NOT here

No hourly rates or negotiated pay (one fixed price, agreed up-front),
no applicant shortlists or bidding (first-come acceptance, one worker
per job — the partial unique index enforces it), no milestone payouts
(v1 holds the full pay from acceptance to completion; the catalogue
summary's milestone escrow is the upgrade path and plugs into these
same tables without a schema change), no recurring shifts (a fresh
listing per gig), no geo fencing or catchment binding (the AMD-MAP
surfaces stay uninvolved), no platform fee on gigs, no description
field, photo upload or comment thread anywhere on a job or engagement,
no professional employer accounts (they ride the AMD-ONB stakeholder
pipeline), and no payout automation — the poster completes, moderation
resolves, the janitor only runs clocks.
