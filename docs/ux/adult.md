# Adult services — component map (SRS Addendum 001, AMD-ADT-01..06)

Batch 82 ships the adult-services amendment: **adult** — the twelfth
and last feature surface on the expanded vertical catalogue
(AMD-VXT-01) and the strictest one: a **directory of providers and a
session-booking surface, and nothing more**. A KYC-verified adult
member who has explicitly opted in lists as a provider — a governed
category (companionship, massage & wellness, entertainment, other), a
rate and a slot length — and another verified, opted-in adult member
books a slot: the FULL rate moves into a single-milestone escrow
**inside the booking call** — the escrow IS the session — the provider
confirms the booking, and the client completes it after the session;
the single release completes the escrow and the session together. A
ghosted booking — the slot passes unconfirmed — refunds in full and is
declined by the clock; a confirmed session seventy-two hours past its
slot with no completion escalates to platform moderation. Either party
disputes at any time; moderation resolves with a refund or a release,
and the four-eyes gate applies unchanged above the standing threshold.
Adult services introduce no new value machinery: the escrow rides the
AMD-INN-03 engine — the AMD-PAY-12 wallet hold and the AMD-PAY-11
paired ledger entries inside the AMD-PAY-15 settlement gate — and
there is **no platform fee**: the provider receives the full rate.

Adult gates under its own `adult` vertical, added to the catalogue at
sort order 200 by batch 71 — **KYC-gated, 18+, DEFAULT-OFF**: the
second opt-in vertical after investments, and the strictest surface on
the platform. The opt-in is not a one-time consent screen: the
definers re-prove KYC, age AND the opt-in on BOTH sides at every
booking — a provider who turns the vertical off cannot be booked, a
client who turns it off cannot book, and the directory is
**RLS-invisible** to every member who has not opted in: a non-opted-in
member sees an empty list, never a refusal and never a hint that the
surface exists.

Privacy stance (AMD-VXT-03, structural, and harder than health): the
platform holds **no free text of any kind on this surface** — no
headline, no description, no notes, no preferences, no chat. A listing
is vocabulary, a rate and a duration; a booking is a timestamp. Where
health allows exactly one free-text field (the clinician's headline),
adult allows none: there is nothing to leak, nothing to scrape, and
nothing to feed matching, discovery or the interest graph. The session
itself happens off-platform; the platform never learns what happened.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `adult_providers` + guard trigger | AMD-ADT-01: provider, governed category (companionship, massage_wellness, entertainment, other — no free text anywhere), rate (1–2,000,000 minor NGN — a session, not a retainer), slot length (30–240 minutes), currency pinned NGN. Created `active`, may only become `inactive` with its stamp — never deleted, terms immutable; deactivating stops new bookings but never strands a live session. One ACTIVE listing per provider (partial unique index). |
| Database | `adult_sessions` + guard trigger | AMD-ADT-02: listing, client, agreed rate snapshot, slot (start and minutes), UNIQUE `escrow_id` back-reference — one session per escrow, one escrow per session. `requested → confirmed \| declined \| disputed`, `confirmed → completed \| disputed`, `disputed → completed \| cancelled` — the database enforces it, every state its stamp. NO free text of any kind: the only content is a timestamp. At most one LIVE session per client per provider (partial unique index); a closed-out booking frees re-booking. |
| Database | `book_adult_session` definer | AMD-ADT-02: settlement-gated; refuses `kyc_required`, `adult_required` and `opt_in_required` (all three re-proved on BOTH sides — the provider side via an explicit flag lookup, since `vertical_enabled` is caller-scoped), `unknown_provider`, `provider_inactive`, `self_booking`, `blocked` (either direction, absolute), `invalid_slot` (one hour to thirty days ahead), `slot_unavailable` (no overlap over the provider's live sessions), `duplicate_booking`, then propagates the raw escrow outcomes. Composes `create_escrow` with the listing's rate as its single milestone — atomically: a booking is never half-placed. |
| Database | `confirm_adult_session` definer | AMD-ADT-03: provider only, requested bookings only; confirming stops the ghost clock. Moves no value — deliberately NOT settlement-gated. |
| Database | `decline_adult_session` definer | AMD-ADT-03: provider only, requested bookings only; walks the escrow active → disputed → refunded inside the call — the money always comes home. Settlement-gated. |
| Database | `complete_adult_session` definer | AMD-ADT-03: client only, confirmed sessions only; delegates to `release_escrow_milestone` (payer-only, settlement-gated there) — the single release completes the escrow and the session together. |
| Database | `dispute_adult_session` / `resolve_adult_session` definers | AMD-ADT-04: either party disputes a live session — always available, never settlement-gated; the escrow freezes. Resolution delegates to `resolve_escrow`, so the AMD-ESC-01 four-eyes gate applies unchanged above 1,000,000 minor of remaining value and `approval_required` passes straight through; the propagation block resolves the session identically on the direct and the approved paths — refund cancels, release completes, both logged. |
| Database | `expire_stale_adult_sessions` definer | AMD-ADT-05: raises without the settlement gate — housekeeping is operator-gated everywhere. A requested session whose slot has passed walks the escrow's legal path active → disputed → refunded and is declined by the clock; a confirmed session 72 hours past its slot with no completion escalates to disputed, the escrow escalating with it. |
| Database | `adult_log` + guard trigger | AMD-ADT-06: every transition, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-ADT-01/06: active listings visible ONLY to opted-in members (`state = 'active' AND vertical_enabled('adult')`) plus moderation and the parties; inactive listings party-only plus moderation; sessions client-or-provider-or-moderator; log entries provider-party-or-moderator; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-ADT-06: `dsar_export` gains an `adult` key per listing with role (provider or client), category, rate, slot minutes, state and stamps, with a sessions sub-array (the provider sees all of a listing's sessions, the client sees their own) — booking metadata only: by design there is no adult content to export; `wallet_reconciliation` gains `openAdultDisputes`, `oldestAdultDisputeSeconds` and `stuckAdultSessions` beside the health keys. |
| Edge | `adult.ts` + `routes/adult.ts` | 14 routes: create a listing, the directory, my listings, one listing (with sessions and log), deactivate, book, my sessions, one session, confirm, decline, complete, dispute; moderation disputed queue and resolve. Value moves only inside `withSettlement` — exactly four endpoints (book, decline, complete, resolve); every POST rate-limited; strict parsers with exact key counts (the create body is exactly three keys, the booking body exactly one — a timestamp). |
| Edge | `verticals.ts` gate | `/v1/adult/*` templates map to the `adult` vertical — default-OFF, 18+, KYC-gated (AMD-VERT-03/04); `opt_in_required` answers 403. The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/adult.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row — a listing with a smuggled `headline` is unparseable by construction), deterministic ₦ formatting (no locale APIs), the booking-window projection mirroring the definer's clock, category and state labels, badges for every provider and session state, the draft builders re-checking bounds before the wire, and the action rules mirroring the state machines. |
| Parity | Go / Rust / Python mirrors | The `/v1/adult` → adult mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**A first listing (AMD-ADT-01).** A verified adult member who has
turned adult services on in settings lists as a provider: category
companionship, ₦5,000 per session, 60-minute slots. The directory card
shows **Taking bookings** the same instant — to opted-in members only.
One listing per provider at a time — a second attempt refuses
`duplicate_listing`; to change her terms she deactivates and lists
again, and the old listing's sessions run on untouched.

**A booking (AMD-ADT-02).** A verified, opted-in adult member opens
the directory, picks the listing, and books tomorrow at 14:00. The
request body is exactly one field — a timestamp. There is nowhere to
type anything: not hidden, not optional — **absent**. The full ₦5,000
locks in the client's wallet as a single-milestone escrow inside the
booking call: the balance is untouched, the spendable drops, and the
session card reads **Requested — waiting for the provider**. A booking
is never half-placed: had the wallet been short, the refusal would
have named it and no session row would exist. A second member asking
for the same slot refuses `slot_unavailable`; the same client asking
for a second live booking with the same provider refuses
`duplicate_booking`. A member who has not opted in never sees the
listing at all — and if either side opts out after the booking, every
subsequent booking attempt by or against them refuses
`opt_in_required`.

**The session (AMD-ADT-03).** The provider confirms from her listings
surface — the card flips to **Confirmed** and the ghost clock stops.
The session happens off-platform; the platform never learns what
happened. Afterwards the client taps **Confirm the session happened**:
the escrow releases in full to the provider and the session completes
with it — one release, both rows final.

**A decline (AMD-ADT-03).** A booking the provider cannot take is
declined from the same card: the escrow walks its legal path active →
disputed → refunded inside the call and the client's full rate is
spendable again the same instant — the card reads **Declined —
refunded**. The money always comes home.

**A ghost (AMD-ADT-05).** A booking whose slot passes without a
confirmation is declined by the housekeeping clock: the escrow walks
the same legal refund path and the client is made whole without
lifting a finger. A confirmed session the client never completes —
seventy-two hours past the slot — escalates to disputed so moderation
sees it, the escrow freezing with it.

**A dispute (AMD-ADT-04).** Either party disputes a live session at
any time; the escrow freezes. Moderation resolves with a refund to the
client or a release to the provider; above the standing threshold the
four-eyes gate records the request and a second moderator approves —
the session resolves identically on both paths, and every hop lands in
the append-only log.

## What is deliberately NOT here

- **No free text anywhere.** No headline, no description, no notes,
  no preferences, no chat — a listing is a category, a rate and a
  duration; a booking is a timestamp. The schema has nowhere to put
  anything else.
- **No session content.** The session happens off-platform; the
  platform never carries what happened.
- **No directory visibility without the opt-in.** The directory is
  RLS-invisible to non-opted-in members — an empty list, never a
  refusal and never a hint the surface exists.
- **No adult data in matching inputs.** Neither the listing nor the
  session feeds matching, discovery or the interest graph
  (AMD-VXT-03).
- **No photos, no galleries, no verification selfies on the
  listing.**
- **No free sessions.** Every booking is escrowed; the provider
  receives the full rate (no platform fee in v1).
- **No rescheduling.** A declined or cancelled booking is simply
  booked again — a new escrow, a fresh decision.
- **No member-initiated cancellation.** A wrong booking is disputed
  and resolved by moderation — the education discipline; the ghost
  clock covers a provider who never confirms.
- **No geo-targeting on the directory**, no ratings, no reviews, and
  no separate vetted-provider programme in v1 — the upgrade path rides
  the AMD-ONB stakeholder pipeline, exactly like health's vetted
  clinicians.
- **No under-18 access and no passive enrolment.** The catalogue row
  is requires_kyc AND requires_adult AND default-OFF; the definers
  re-prove KYC, age and the opt-in on BOTH sides at every booking —
  a minor can neither list nor book, and nobody lands on this surface
  by default.
