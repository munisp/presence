# Health — component map (SRS Addendum 001, AMD-HEA-01..06)

Batch 81 ships the health amendment: **health** — the tenth feature
surface on the expanded vertical catalogue (AMD-VXT-01) and the
privacy-hardened one (AMD-VXT-03): a **directory of clinicians and an
appointment-scheduling surface, and nothing more**. A KYC-verified
adult member lists as a clinician — a headline, a specialty (general
practice, mental health, sexual health, dermatology, nutrition,
physiotherapy), a consultation fee and a slot length — and another
verified adult member books a slot: the FULL fee moves into a
single-milestone escrow **inside the booking call** — the escrow IS
the appointment — the clinician confirms the booking, and the patient
completes it after the visit; the single release completes the escrow
and the appointment together. A ghosted booking — the slot passes
unconfirmed — refunds in full and is declined by the clock; a
confirmed appointment seventy-two hours past its slot with no
completion escalates to platform moderation. Either party disputes at
any time; moderation resolves with a refund or a release, and the
four-eyes gate applies unchanged above the standing threshold. Health
introduces no new value machinery: the escrow rides the AMD-INN-03
engine — the AMD-PAY-12 wallet hold and the AMD-PAY-11 paired ledger
entries inside the AMD-PAY-15 settlement gate — and there is **no
platform fee**: the clinician receives the full fee. Health gates
under its own `health` vertical, added to the catalogue at sort order
190 by batch 71 — **KYC-gated, 18+, default-ON**: the definers
re-prove KYC and age on BOTH sides at booking.

Privacy stance (AMD-VXT-03, structural): the platform holds **no
medical records, no consultation content and no health data** — a
booking carries **no free text at all**: no reason, no symptoms, no
notes; the only content of a booking is a timestamp. The consultation
itself happens off-platform. Neither the listing nor the appointment
feeds matching, discovery or the interest graph. The only free text
on the whole surface is the clinician's own headline — 1..120
characters, rendered everywhere through the copy registry's labels.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `health_providers` + guard trigger | AMD-HEA-01: clinician, headline (1–120 chars), governed specialty (general_practice, mental_health, sexual_health, dermatology, nutrition, physiotherapy, other), fee (1–2,000,000 minor NGN — a visit, not a procedure), slot length (15–120 minutes), currency pinned NGN. Created `active`, may only become `inactive` with its stamp — never deleted, terms immutable; deactivating stops new bookings but never strands a live appointment. One ACTIVE listing per clinician (partial unique index). |
| Database | `health_appointments` + guard trigger | AMD-HEA-02: provider, patient, agreed fee snapshot, slot (start and minutes), UNIQUE `escrow_id` back-reference — one appointment per escrow, one escrow per appointment. `requested → confirmed \| declined \| disputed`, `confirmed → completed \| disputed`, `disputed → completed \| cancelled` — the database enforces it, every state its stamp. NO free text of any kind: the only content is a timestamp. At most one LIVE appointment per patient per provider (partial unique index); a closed-out booking frees re-booking. |
| Database | `book_appointment` definer | AMD-HEA-02: settlement-gated; refuses `kyc_required` and `adult_required` (re-proved on BOTH sides), `unknown_provider`, `provider_inactive`, `self_booking`, `blocked` (either direction, absolute), `invalid_slot` (one hour to thirty days ahead), `slot_unavailable` (no overlap over the clinician's live appointments), `duplicate_booking`, then propagates the raw escrow outcomes. Composes `create_escrow` with the listing's fee as its single milestone — atomically: a booking is never half-placed. |
| Database | `confirm_appointment` definer | AMD-HEA-03: clinician only, requested bookings only; confirming stops the ghost clock. Moves no value — deliberately NOT settlement-gated. |
| Database | `decline_appointment` definer | AMD-HEA-03: clinician only, requested bookings only; walks the escrow active → disputed → refunded inside the call — the money always comes home. Settlement-gated. |
| Database | `complete_appointment` definer | AMD-HEA-03: patient only, confirmed appointments only; delegates to `release_escrow_milestone` (payer-only, settlement-gated there) — the single release completes the escrow and the appointment together. |
| Database | `dispute_appointment` / `resolve_appointment` definers | AMD-HEA-04: either party disputes a live appointment — always available, never settlement-gated; the escrow freezes. Resolution delegates to `resolve_escrow`, so the AMD-ESC-01 four-eyes gate applies unchanged above 1,000,000 minor of remaining value and `approval_required` passes straight through; the propagation block resolves the appointment identically on the direct and the approved paths — refund cancels, release completes, both logged. |
| Database | `expire_stale_appointments` definer | AMD-HEA-05: raises without the settlement gate — housekeeping is operator-gated everywhere. A requested appointment whose slot has passed walks the escrow's legal path active → disputed → refunded and is declined by the clock; a confirmed appointment 72 hours past its slot with no completion escalates to disputed, the escrow escalating with it. |
| Database | `health_log` + guard trigger | AMD-HEA-06: every transition, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-HEA-01/06: active listings discoverable; inactive listings party-only (the clinician and every patient with an appointment) plus moderation; appointments patient-or-clinician-or-moderator; log entries provider-party-or-moderator; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-HEA-06: `dsar_export` gains a `health` key per listing with role (clinician or patient), headline, specialty, fee, slot minutes, state and stamps, with an appointments sub-array (the clinician sees all of a listing's appointments, the patient sees their own) — booking metadata only: by design there is no health data to export; `wallet_reconciliation` gains `openHealthDisputes`, `oldestHealthDisputeSeconds` and `stuckHealthAppointments` beside the education keys. |
| Edge | `health.ts` + `routes/health.ts` | 14 routes: list as a clinician, the directory, my listings, one listing (with appointments and log), deactivate, book, my appointments, one appointment, confirm, decline, complete, dispute; moderation disputed queue and resolve. Value moves only inside `withSettlement` — exactly four endpoints (book, decline, complete, resolve); every POST rate-limited; strict parsers with exact key counts (the booking body is exactly one key — a timestamp). |
| Edge | `verticals.ts` gate | `/v1/health/*` templates map to the `health` vertical — default-ON, 18+, KYC-gated (AMD-VERT-03/04). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/health.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row — a booking with a smuggled `reason` is unparseable by construction), deterministic ₦ formatting (no locale APIs), the booking-window projection mirroring the definer's clock, specialty and state labels, badges for every provider and appointment state, the draft builders re-checking bounds before the wire, and the action rules mirroring the state machines. |
| Parity | Go / Rust / Python mirrors | The `/v1/health` → health mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**A first listing (AMD-HEA-01).** A verified adult member who
practises family medicine lists as a clinician: *Dr. Ada — general
practice*, specialty general_practice, ₦5,000 per consultation,
30-minute slots. The directory card shows **Taking bookings** the
same instant. One listing per clinician at a time — a second attempt
refuses `duplicate_listing`; to change her terms she deactivates and
lists again, and the old listing's appointments run on untouched.

**A booking (AMD-HEA-02).** A verified adult member opens the
directory, picks Dr. Ada, and books tomorrow at 14:00. The request
body is exactly one field — a timestamp. There is nowhere to type a
reason: not hidden, not optional — **absent**. The full ₦5,000 locks
in the patient's wallet as a single-milestone escrow inside the
booking call: the balance is untouched, the spendable drops, and the
appointment card reads **Requested — waiting for the clinician**. A
booking is never half-placed: had the wallet been short, the refusal
would have named it and no appointment row would exist. A second
member asking for the same slot refuses `slot_unavailable`; the same
patient asking for a second live booking with the same clinician
refuses `duplicate_booking`.

**The visit (AMD-HEA-03).** Dr. Ada confirms from her listings
surface — the card flips to **Confirmed** and the ghost clock stops.
The consultation happens off-platform; the platform never learns what
was said. Afterwards the patient taps **Confirm the visit happened**:
the escrow releases in full to Dr. Ada and the appointment completes
with it — one release, both rows final.

**A decline (AMD-HEA-03).** A booking Dr. Ada cannot take is declined
from the same card: the escrow walks its legal path active →
disputed → refunded inside the call and the patient's full fee is
spendable again the same instant — the card reads **Declined —
refunded**. The money always comes home.

**A ghost (AMD-HEA-05).** A booking whose slot passes without a
confirmation is declined by the housekeeping clock: the escrow walks
the same legal refund path and the patient is made whole without
lifting a finger. A confirmed appointment the patient never completes
— seventy-two hours past the slot — escalates to disputed so
moderation sees it, the escrow freezing with it.

**A dispute (AMD-HEA-04).** Either party disputes a live appointment
at any time; the escrow freezes. Moderation resolves with a refund to
the patient or a release to the clinician; above the standing
threshold the four-eyes gate records the request and a second
moderator approves — the appointment resolves identically on both
paths, and every hop lands in the append-only log.

## What is deliberately NOT here

- **No medical records.** The schema has nowhere to put them.
- **No consultation content or chat.** The consultation happens
  off-platform; the platform never carries what was said.
- **No reason, symptoms or notes on a booking.** A booking is a
  timestamp — the free-text surface is exactly one field on the
  clinician's own listing (the headline), and nothing else.
- **No health data in matching inputs.** Neither the listing nor the
  appointment feeds matching, discovery or the interest graph
  (AMD-VXT-03).
- **No prescriptions, no referrals, no follow-up plans.**
- **No free consultations.** Every booking is escrowed; the clinician
  receives the full fee (no platform fee in v1).
- **No rescheduling.** A declined or cancelled booking is simply
  booked again — a new escrow, a fresh decision.
- **No member-initiated cancellation.** A wrong booking is disputed
  and resolved by moderation — the education discipline; the ghost
  clock covers a clinician who never confirms.
- **No geo-targeting on the directory**, no ratings, no reviews, and
  no separate vetted-clinician programme in v1 — the "vetted
  clinician" of the catalogue row rides the AMD-ONB stakeholder
  pipeline as the upgrade path, exactly like education's vetted
  tutors.
- **No under-18 access.** The catalogue row is requires_kyc AND
  requires_adult, and the definers re-prove both standings on BOTH
  sides at booking — a minor can neither list nor book.
