# Estate and compound management — component map (SRS Addendum 001, AMD-EST-01..06)

Batch 73 ships the estates amendment: **estate and compound management** —
the second feature surface on the expanded vertical catalogue (AMD-VXT-01).
A KYC-verified member registers an estate (a compound, a gated street, a
block of flats) and becomes its manager; residents join with a unit
label. Four surfaces share the roster: **dues** (the manager opens a
period, residents pay — wallet holds, not promises — and the manager
collects), **visitor passes** (one-time gate codes, digest-only at rest,
72-hour windows), **facility bookings** (capacity-capped daily slots for
the clubhouse, the gym, the hall) and **resident notices** (bounded
plain-text bulletins, withdrawable but never editable or deletable).
Estates introduce no new value machinery: every due payment is a wallet
hold (`place_wallet_hold` with a NULL transfer reference) inside the
AMD-PAY-15 settlement gate, and every collection is the paired
transfer_out/transfer_in entries the AMD-PAY ledger already reconciles.
Community governance is the manager's in-definer role — there is no
platform-moderation queue inside an estate; platform moderation sees the
dispute and stuck counters through `wallet_reconciliation` (the
AMD-ESC-02 visibility discipline). Estates gate under their own
`estates` vertical, added to the catalogue at sort order 100 by batch
71 — KYC-gated, no adult gate, default-on.

Free-text stance: an estate carries a name (1–120 chars), residents
carry unit labels (1–64 chars), passes carry visitor labels (1–120
chars), facilities carry names (1–120 chars), and notices carry bodies
(1–2000 chars) — every one a bounded plain-text field rendered as text
only, never markup; length is CHECK-enforced in the database and the
edge parsers refuse anything longer. There are no comment threads, no
chat surfaces, and no user-editable fields after write.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `estates` + guard trigger | AMD-EST-01: manager, bounded name, member count, state — terms immutable; an open estate may only see `member_count` move; `open → closed` is one-way and the database enforces it. |
| Database | `estate_memberships` + guard trigger | AMD-EST-01: one row per (estate, member) with a bounded unit label. Append-only; the only legal moves are `active → removed` (stamped) and `removed → active` (rejoin clears the stamp). |
| Database | `estate_due_periods` + guard trigger | AMD-EST-02: bounded label, amount (1–5,000,000 minor, NGN), unique per estate. Terms immutable; `open → closed` only. |
| Database | `estate_due_payments` + guard trigger | AMD-EST-02: one row per (period, member) — unique — with a unique `hold_id` back-reference. Terms immutable; `held → settled \| refunded \| disputed`, `disputed → settled \| refunded`. |
| Database | `pay_estate_due` definer | AMD-EST-02: settlement-gated, KYC re-proved; places the wallet hold and records the payment; refuses `already_paid`, `member_removed`, `not_a_member`, `illegal_state`. |
| Database | `collect_due_period` definer | AMD-EST-02: manager plus settlement; every held payment pays to the manager's wallet atomically via the ungranted `_estate_pay_held`, then the period closes; refuses `no_held_payments` rather than closing empty. |
| Database | `dispute_estate_due` definer | AMD-EST-02: the paying member only, held payments only, deliberately NOT settlement-gated — a resident must be able to flag a payment even when the rail is down. |
| Database | `resolve_estate_due` definer | AMD-EST-02: manager plus settlement, disputed payments only. *refund* voids the hold back to the member; *release* pays the disputed payment to the manager via the ungranted `_estate_pay_held_single`. |
| Database | `estate_visitor_passes` + guard trigger | AMD-EST-03: resident, bounded visitor label, window ≤ 72 h, SHA-256 code digest only — the raw code never rests. Terms immutable; `active → used \| revoked \| expired` only. |
| Database | `create_visitor_pass` definer | AMD-EST-03: active members of open estates; the 8-character code returns exactly once, over this wire, never again. |
| Database | `validate_visitor_pass` definer | AMD-EST-03: manager-only. Deterministic answers: `not_found`, `not_yet_valid`, `expired` (flips on sight), `already_used`, `revoked`, or `admitted` — a live pass inside its window, admitted exactly once. |
| Database | `estate_facilities` + guard trigger | AMD-EST-04: bounded name, daily capacity 1–500. Terms immutable; `open → closed` only. |
| Database | `estate_facility_bookings` + guard trigger | AMD-EST-04: one booking per (facility, slot date, member) — unique — at most 30 days out, capacity-capped. `booked → cancelled \| completed` only. |
| Database | `estate_notices` + guard trigger | AMD-EST-05: bounded plain-text body (1–2000 chars). Append-only; `live → withdrawn` only — no edit, no delete. |
| Database | `estate_events` + guard trigger | AMD-EST-06: every join, payment, pass, booking and notice event, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-EST-06: open estates discoverable; roster, periods, facilities, notices and events member-or-manager-or-moderator; payments and passes additionally read their own rows; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-EST-06: `dsar_export` gains an `estates` key per estate with role, unit label, member state, due payments and passes; `wallet_reconciliation` gains `openEstateDueDisputes`, `oldestEstateDueDisputeSeconds` and `stuckEstateDuePeriods` (open past 45 days) beside the savings keys. |
| Database | `expire_stale_estate_rows` definer | AMD-EST-06: passes past their window expire; bookings past their slot date complete. Raises if the settlement gate is off — housekeeping is operator-gated everywhere. |
| Edge | `estates.ts` + `routes/estates.ts` | 28 routes: create, mine, open, read one (with roster and events), join, leave, member remove, close; dues create/list/pay/collect/payments list/dispute/resolve; passes create/list/validate/revoke; facilities create/list/close, bookings create/list/cancel; notices post/list/withdraw. Value moves only inside `withSettlement` — exactly three endpoints (pay, collect, resolve); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/estates/*` templates map to the `estates` vertical — a caller who narrowed estates off gets the same neutral 403 (AMD-VERT-03). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/estates.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field — a smuggled `codeDigest` on a pass — refuses the row), the pass-window maths (`buildEstatePassDraft`, `furthestBookableDate`), deterministic ₦ formatting (no locale APIs), state badges, viewer-membership derivation, and the join/pay/collect/dispute/mint/book action rules mirroring the state machine. |
| Parity | Go / Rust / Python mirrors | The `/v1/estates` → estates mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**Setting up an estate (AMD-EST-01).** A KYC-verified member registers
the estate with a bounded plain-text name and becomes its manager.
Residents join with a unit label ("Block A-12"); leaving and rejoining
are first-class moves — the roster row never disappears, it flips state.
The manager can remove a resident, never themselves. Closing an estate
is one-way: the roster freezes, held dues still resolve, and passes,
bookings and notices stop.

**A dues run (AMD-EST-02).** The manager opens "2026-12" at ₦500. Each
resident pays — the amount leaves the available balance immediately,
held, not spent. When the manager collects, every held payment lands in
the manager's wallet atomically and the period closes. A resident who
sees a wrong charge disputes it — the hold stays parked, never collected
— until the manager refunds it back or releases it over. There is no
silent state: a disputed payment appears in reconciliation within the
same second.

**A visitor at the gate (AMD-EST-03).** A resident mints a pass for
"Plumber John", 9am–5pm today. The code shows once — copy it, read it
out, done. At the gate the manager validates: a live code inside its
window says *admitted* and never works again; yesterday's code says
*expired* (and expires on the spot); a code that starts tomorrow says
*not_yet_valid*; a revoked code says *revoked*; anything else says
*not_found*. Only digests are stored — a database read cannot leak a
working code.

**The clubhouse on Saturday (AMD-EST-04).** The manager registers the
clubhouse with capacity 4 per day. Residents book a date up to 30 days
out — one booking each per day, four bookings total per day; the fifth
answers *facility_full*. A resident cancels their own future booking;
the manager can cancel anyone's. Yesterday's bookings complete on the
janitor's clock.

**A notice that must not die quietly (AMD-EST-05).** The manager posts
"Water maintenance on Saturday 9am–12pm." — bounded plain text, shown as
text. If the plan changes, the notice is withdrawn and stays on record;
the audit trail never loses what residents were told.

## What is deliberately NOT here

- **No staff role.** The manager validates passes and manages facilities
  themselves; gate devices and delegated staff are an operational
  overlay, not a platform surface in v1.
- **No reopen.** `open → closed` is one-way; a mistaken close is a new
  estate, not an un-delete.
- **No platform-moderation queue.** Community disputes are the manager's
  to resolve; platform moderation watches the counters in
  reconciliation, not individual estate rows (RLS keeps the rows
  visible, the queue keeps the signal).
- **No facility fees and no dues refunds outside disputes.** Money only
  moves through the hold-collect and dispute-resolve paths.
- **No blocks gating.** Estate membership is a community record; blocks
  gate pairwise surfaces (dating, swaps, savings), not estates.
- **No free-text surfaces beyond the bounded fields.** No comments, no
  chat, no edits after write — everything is append-only with bounded
  plain text rendered as text.
