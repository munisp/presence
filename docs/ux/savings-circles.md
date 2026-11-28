# Savings circles — component map (SRS Addendum 001, AMD-SAV-01..06)

Batch 72 ships the savings amendment: **rotating savings circles** — the
ajo/esusu pattern — as the first feature surface on the expanded vertical
catalogue (AMD-VXT-01). A KYC-verified member creates a circle with fixed
terms — contribution, cadence, capacity — others join to fill the roster,
and each round the whole pot pays out to one member in slot order until
every member has received exactly one pot. Circles extend the platform
without touching its two hardest invariants — no photos (FR-87) and no
free text (FR-96/SEC-37): a circle has no name, no description, nowhere
to type anything; it is numbers and structure only. And they introduce no
new value machinery: every contribution is a wallet hold
(`place_wallet_hold` with a NULL transfer reference) inside the
AMD-PAY-15 settlement gate, and every payout is the paired
transfer_out/transfer_in entries the AMD-PAY ledger already reconciles.
Savings gate under their own `savings` vertical, added to the catalogue
at sort order 90 by batch 71 — KYC-gated, no adult gate, default-on.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `savings_circles` + guard trigger | AMD-SAV-01: creator, contribution (1–5,000,000 minor, NGN), cadence weekly\|monthly, capacity 2–24, member count, current round, state — no name column exists, no description column exists. Terms immutable; an open circle may only see `member_count` rise, an active circle may only see `current_round` advance; `open → active \| cancelled`, `active → completed \| disputed`, `disputed → active \| cancelled \| completed` enforced by the database. |
| Database | `savings_memberships` + guard trigger | AMD-SAV-01: one row per (circle, member) with a unique slot in 1–24 — slot order IS the payout order. Append-only; the only legal move is `active → defaulted`. |
| Database | `savings_contributions` + guard trigger | AMD-SAV-02: one row per (circle, round, member) — unique — with a unique `hold_id` back-reference to the wallet hold. Terms immutable; `held → settled \| refunded` only. |
| Database | `create_savings_circle` definer | AMD-SAV-01: KYC-verified members only; the creator takes slot 1. Bounds are re-checked inside the definer so a forged call cannot slip a bad term past the edge. |
| Database | `join_savings_circle` definer | AMD-SAV-01: open circles only, one membership per member, refuses `circle_full` at capacity and `blocked` when the joiner has a block against any active member in either direction. No leave definer exists in v1 — joining is a commitment of record. |
| Database | `start_savings_circle` definer | AMD-SAV-01: creator-only, refuses `not_full` until the roster is complete; starting stamps `round_opened_at` and starts the round clock. No creator cancel definer exists — exit is completion, resolution or the ghost clock. |
| Database | `contribute_savings_round` definer | AMD-SAV-02: settlement-gated, KYC re-proved; places the wallet hold and records the contribution; refuses `already_contributed`, `member_defaulted`, `not_a_member`, `illegal_state`. |
| Database | `settle_savings_round` definer | AMD-SAV-03: settlement-gated, any active member may trigger; refuses `incomplete_round` until every held contribution is present; pays the whole pot to the slot holder of the current round atomically; the last round completes the circle, every earlier round advances. |
| Database | `dispute_savings_circle` definer | AMD-SAV-04: any member, active circles only, deliberately NOT settlement-gated — a member must be able to flag a stuck circle even when the rail is down. |
| Database | `resolve_savings_circle` definer | AMD-SAV-04: moderation plus settlement, disputed circles only. *refund* voids the current round's held contributions back to their owners and cancels the circle; *release* pays the held — possibly partial — pot to the slot holder, marks non-contributing members defaulted, and completes (last round) or resumes at round N+1; refuses `recipient_defaulted` so a defaulted member never receives a pot. Audited through the moderator context. |
| Database | `expire_stale_savings` definer | AMD-SAV-05: an open circle never started ghost-cancels after 168 h; an active round exceeding its cadence window (7 days weekly, 31 days monthly) escalates to disputed. Raises if the settlement gate is off. |
| Database | `savings_events` + guard trigger | AMD-SAV-06: every join, contribution, settlement, dispute and resolution, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-SAV-06: circles readable while open, by moderators, or by their members; memberships, contributions and events member-or-moderator only; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-SAV-06: `dsar_export` gains a `savings` key per circle with role, slot, member state and full contribution history; `wallet_reconciliation` gains `openSavingsDisputes`, `oldestSavingsDisputeSeconds` and `stuckSavingsRounds` beside the existing service and swap keys. |
| Edge | `savings.ts` + `routes/savings.ts` | 11 routes: create, mine, open, read one (with roster, contributions, events), join, start, contribute, settle, dispute, moderation queue, moderation resolve. Value moves only inside `withSettlement` — exactly three endpoints (contribute, settle, resolve); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/savings/*` templates map to the `savings` vertical — a caller who narrowed savings off gets the same neutral 403 (AMD-VERT-03). Moderation surfaces stay ungated. |
| Client | `presence/savingsCircles.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field — a "name", a "note" — refuses the row), the rotation maths (`potMinor`, `recipientForRound`, `roundWindowSeconds`), deterministic ₦ formatting (no locale APIs), state badges, viewer-membership derivation, and the join/start/contribute/settle/dispute action rules mirroring the state machine. |
| Parity | Go / Rust / Python mirrors | The `/v1/savings` → savings mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**Creating a circle (AMD-SAV-01).** A KYC-verified member picks three
numbers: the contribution (₦100 to ₦50,000), the cadence (weekly or
monthly), and the capacity (2 to 24 members). That is the whole circle —
there is no name field and nowhere to write anything. The creator is
slot 1: first to receive the pot, and the member everyone else is
joining beside.

**Joining (AMD-SAV-01).** Open circles are browseable by any verified
member (`GET /v1/savings/circles/open`): a structured card — contribution,
cadence, roster size, slots remaining. Joining takes the next slot. A
member you have blocked, or who has blocked you, makes the circle
unjoinable — the same AMD-DATE block discipline, applied to money.

**Running the rounds (AMD-SAV-02/03).** Once the roster is full the
creator starts the circle; round 1 opens. Each member contributes the
fixed amount — it leaves the available balance immediately, held, not
spent. When the last contribution lands, any member can settle: the
whole pot pays to slot 1's wallet in one atomic step, and round 2 opens.
Slots receive in order — slot 2 in round 2, slot N in round N — so after
the final round every member has contributed N−1 pots and received
exactly one. The card shows the roster, the round ("Round 2 of 4"), the
pot, and the recipient for the current round.

**The ghost clock (AMD-SAV-05).** A circle that never fills never traps
anyone: after 168 hours open it cancels itself, and since no
contribution can exist before a circle activates, nobody's money moved.
An active round that stalls past its cadence window — seven days weekly,
thirty-one days monthly — does not sit silently: the janitor flips it to
disputed, where moderation sees it oldest-first, and reconciliation's
`stuckSavingsRounds` counts it.

**When someone defaults (AMD-SAV-04).** A member who takes an early pot
and stops contributing can be disputed by any member — always available,
even with the rail down. Moderation resolves: *refund* returns the
current round's held contributions and closes the circle; *release*
pays the partial pot that IS held to the rightful slot holder and marks
every non-contributor defaulted — a defaulted member appears in their
own export as defaulted, and can never receive another pot from that
circle. The discipline is deliberately softer than credit scoring but
harder than nothing: the default is a permanent fact of record, visible
in the member's DSAR export.

## What is deliberately NOT here

No leave button and no creator cancel: v1 keeps the commitment-of-record
posture — exit paths are completion, dispute resolution and the ghost
clock, so nobody can quietly unwind a roster others committed to. No
interest, no fees, no yield: the platform takes nothing from the pot, and
the conservation ledger proves it. No names, notes or chat inside a
circle: conversation stays in the governed surfaces, money stays numeric.
No credit features: savings circles are rotation only — lending arrives
as its own vertical with its own gates in a later batch.
