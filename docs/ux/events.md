# Ticketed gatherings — component map (SRS Addendum 001, AMD-EVT-01..06)

Batch 76 ships the events amendment: **ticketed gatherings** — the
fifth feature surface on the expanded vertical catalogue (AMD-VXT-01).
A KYC-verified member lists an event — a title, a category (concert,
meetup, sports, theatre, conference, other), a ticket price (₦0.01 to
₦50,000), a capacity (1 to 10,000) and a start at most a year out.
Any other verified member buys a ticket: the price locks in their
wallet as an escrow hold — never half-bought, never half-refunded.
The organizer checks attendees in at the door — a one-time stamp that
works even when the rail is down. After the start, the organizer
completes the event: every held ticket pays out **atomically** in one
statement. A cancellation is equally atomic: every live ticket —
held and disputed alike — refunds in the same breath. An attendee who
feels wronged disputes a held ticket; platform moderation resolves it
deterministically: **refund** voids the escrow back to the attendee,
**release** pays it to the organizer. An event still open thirty days
after its start auto-cancels and refunds everyone — escrow never
strands forever. Ticketing introduces no new value machinery: the
escrow rides the AMD-PAY-12 wallet hold and the AMD-PAY-11 paired
ledger entries inside the AMD-PAY-15 settlement gate. Events gates
under its own `events` vertical, added to the catalogue at sort order
130 by batch 71 — **KYC-gated, NOT adult-gated, default-on** — a
ticketed gathering is an all-ages surface; the definers re-prove KYC
standing at every use: the gate enforces the member's own choice,
never eligibility.

Free-text stance: the only prose on an event is its **title** — 1 to
120 characters, immutable after listing. A ticket carries no text at
all — event, attendee, price, state and stamps, all structured. There
is no description field, no poster upload, no comment thread; the only
other words on an event card are the copy registry's.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `event_listings` + guard trigger | AMD-EVT-01: organizer, title (1–120 chars), category, ticket price (1–5,000,000 minor, NGN), capacity (1–10,000), start (never past, ≤ 365 days out). Terms immutable; `open → completed \| cancelled` — the database enforces it; completed/cancelled require their stamps. |
| Database | `event_tickets` + guard trigger | AMD-EVT-02: event, attendee, price snapshot, unique hold back-reference. At most one LIVE ticket per attendee per event (partial unique over held, disputed — a refunded ticket frees re-purchase). `held → settled \| refunded \| disputed`, `disputed → settled \| refunded`; the check-in stamp rides a same-state exception and never moves twice. |
| Database | `create_event` definer | AMD-EVT-01: re-proves KYC standing; bounded title/category/price/capacity/start; refuses `invalid_title`, `invalid_category`, `invalid_price`, `invalid_capacity`, `invalid_starts_at`. |
| Database | `buy_ticket` definer | AMD-EVT-02: settlement-gated, KYC re-proved; refuses `event_started` (sales close at the start), `sold_out` (capacity over live tickets), `self_purchase`, `blocked` (either direction) and `duplicate_ticket`; places the escrow hold in the same call. Atomic. |
| Database | `check_in_ticket` definer | AMD-EVT-03: the organizer only, held tickets only, deliberately NOT settlement-gated — the door is always available; refuses `already_checked_in`; never moves value, never blocks a refund. |
| Database | `dispute_ticket` definer | AMD-EVT-05: the attendee only, held tickets only, deliberately NOT settlement-gated — a dispute is always available. |
| Database | `complete_event` definer | AMD-EVT-04: organizer plus settlement, refuses `not_started`; every HELD ticket pays out to the organizer in one atomic call through `_event_pay_held`; disputed tickets stay put for moderation. |
| Database | `cancel_event` definer | AMD-EVT-04: organizer plus settlement; every live ticket — held AND disputed — refunds in one atomic statement; a cancelled event never leaves value stranded. |
| Database | `resolve_event_ticket` definer | AMD-EVT-05: moderator plus settlement, disputed tickets only. *refund* voids the hold back to the attendee; *release* pays it to the organizer. |
| Database | `expire_stale_events` definer | AMD-EVT-06: an event still open 30 days after its start auto-cancels with full refund. Raises if the settlement gate is off. |
| Database | `event_log` + guard trigger | AMD-EVT-06: every transition and row-level marker, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-EVT-06: open listings discoverable; tickets and log entries party-or-moderator; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-EVT-06: `dsar_export` gains an `events` key per event with role, terms, stamps and ticket history; `wallet_reconciliation` gains `openEventDisputes`, `oldestEventDisputeSeconds` and `stuckEventTickets` beside the insurance keys. |
| Edge | `events.ts` + `routes/events.ts` | 12 routes: create, open list, mine, read one (with tickets and log), cancel, buy ticket; tickets mine, check-in, dispute; complete; moderation queue and resolve. Value moves only inside `withSettlement` — exactly four endpoints (cancel, purchase, complete, resolve); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/events/*` templates map to the `events` vertical — a caller who narrowed events off gets the same neutral 403 (AMD-VERT-03). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/events.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row), deterministic ₦ formatting (no locale APIs), the days-until-start countdown label, category labels, state badges, and the buy/cancel/complete/check-in/dispute action rules mirroring the state machine. |
| Parity | Go / Rust / Python mirrors | The `/v1/events` → events mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**A sold-out night (AMD-EVT-01/02).** A verified organizer lists
"Lagos Jazz Night" — concert, ₦5,000 a ticket, 200 seats, Christmas
Eve. The listing sits on the open board. Attendees buy: each ₦5,000
locks as an escrow hold, one ticket per attendee, sales closing the
moment the event starts. Seat 200 sells; seat 201 answers `sold_out`.
Every card always showed the same numbers the ledger moved.

**The door (AMD-EVT-03).** Christmas Eve, 8 pm. The organizer checks
attendees in — one tap per ticket, a stamp that sticks exactly once.
The rail hiccups that evening; the door keeps working, because
check-in never needed the settlement gate. A checked-in attendee and a
no-show refund identically if the event cancels — the stamp is a
record, not a forfeiture.

**A completed event (AMD-EVT-04).** The show happens. The organizer
completes the event: every held ticket pays ₦5,000 to the organizer in
one atomic statement — 197 payouts, one breath. Two disputed tickets
stay parked; they resolve on their own track, after the lights are
already up.

**A disputed ticket (AMD-EVT-05).** An attendee says the headline act
never showed and disputes. The escrow stays parked, resolvable both
ways. Moderation refunds (the attendee is made whole) or releases
(the organizer is paid). There is no silent state: a disputed ticket
appears in reconciliation within the same second.

**A cancellation (AMD-EVT-04).** The venue floods a week out. The
organizer cancels: every live ticket — held and disputed alike —
refunds in the same atomic statement. Nobody queues for a refund;
nobody waits on moderation for money a cancelled event was holding.

**The clock (AMD-EVT-06).** An organizer lists a meetup, sells three
tickets, and disappears. Thirty days after the start, the janitor
auto-cancels: the listing closes cancelled and all three escrows void
back to the attendees. Escrow never strands forever.

## What is deliberately NOT here

No free events (a zero price is a v2 question — the escrow machinery
prices everything), no tiered seating or seating charts (one price,
one capacity), no resale or transfer market (a refunded ticket frees
re-purchase; nothing else moves a ticket), no geo fencing or
venue binding (the AMD-MAP surfaces stay uninvolved), no recurring
events (a fresh listing per gathering), no platform fee on ticketing,
no description field, poster upload or comment thread anywhere on an
event or ticket, and no payout automation — the organizer completes,
moderation resolves, the janitor only runs clocks.
