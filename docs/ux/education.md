# Education — component map (SRS Addendum 001, AMD-EDU-01..06)

Batch 80 ships the education amendment: **education** — the ninth
feature surface on the expanded vertical catalogue (AMD-VXT-01) and
the second **all-ages** one after events. A KYC-verified member lists
a course — a title, a category (tutoring, a short course, exam prep,
a language, a professional skill), a total price, a milestone count
and a seat capacity — and another verified member enrolls: the FULL
course price moves into a milestone escrow **inside the enrolling
call** — the enrollment IS the escrow — the tutor starts delivery,
and the learner releases one milestone per confirmation; the last
release completes the escrow and the enrollment together. A ghosted
enrollment — the tutor never starts — refunds in full at one hundred
and sixty-eight hours; delivery that stalls for thirty days escalates
to platform moderation. Either party disputes at any time; moderation
resolves with a refund or a release, and the four-eyes gate applies
unchanged above the standing threshold. Education introduces no new
value machinery: the escrow rides the AMD-INN-03 engine — the
AMD-PAY-12 wallet hold and the AMD-PAY-11 paired ledger entries
inside the AMD-PAY-15 settlement gate — and there is **no platform
fee**: the tutor receives the full price. Education gates under its
own `education` vertical, added to the catalogue at sort order 180 by
batch 71 — **KYC-gated, all-ages, default-ON**: the definers re-prove
KYC standing on BOTH sides at enrollment.

Free-text stance: the only free text on the surface is the course
title — 1..120 characters, rendered everywhere through the copy
registry's labels; an enrollment carries **no free text at all** — no
memo, no note, no message.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `edu_courses` + guard trigger | AMD-EDU-01: tutor, title (1–120 chars), governed category (tutoring, short_course, exam_prep, language, professional, other), total price (1–5,000,000 minor NGN — the escrow engine's own ceiling), milestone count (1–12), seat capacity (1–500), currency pinned NGN. Created `open`, may only become `closed` with its stamp — never deleted, terms immutable; closing stops selling seats but never strands a live enrollment. |
| Database | `edu_enrollments` + guard trigger | AMD-EDU-02: course, learner, agreed price snapshot, milestone count, UNIQUE `escrow_id` back-reference — one enrollment per escrow, one escrow per enrollment. `accepted → in_progress \| cancelled \| disputed`, `in_progress → completed \| disputed`, `disputed → completed \| cancelled` — the database enforces it, every state its stamp. At most one LIVE enrollment per learner per course (partial unique index); a closed-out seat frees re-enrollment. |
| Database | `enroll_course` definer | AMD-EDU-02: settlement-gated; refuses `kyc_required` (re-proved on BOTH sides), `unknown_course`, `course_closed`, `self_enrollment`, `blocked` (either direction, absolute), `sold_out` (capacity enforced in the same call), `duplicate_enrollment`, then propagates the raw escrow outcomes. Composes `create_escrow` with the course price split into the course's own milestone count — even split, the last milestone absorbing the remainder so the parts always sum to the agreed total — atomically: a seat is never half-bought. |
| Database | `start_enrollment` definer | AMD-EDU-03: tutor only, accepted enrollments only; starting stops the 168-hour ghosting clock. Moves no value — deliberately NOT settlement-gated. |
| Database | `confirm_enrollment_milestone` definer | AMD-EDU-03: learner only; delegates to `release_escrow_milestone` (payer-only, settlement-gated there) — `released` maps to a confirmed milestone, `completed` completes the enrollment with the escrow, together. |
| Database | `dispute_enrollment` / `resolve_enrollment` definers | AMD-EDU-04: either party disputes a live enrollment — always available, never settlement-gated; the escrow freezes. Resolution delegates to `resolve_escrow`, so the AMD-ESC-01 four-eyes gate applies unchanged above 1,000,000 minor of remaining value and `approval_required` passes straight through; the propagation block resolves the enrollment identically on the direct and the approved paths — refund cancels, release completes, both logged. |
| Database | `expire_stale_enrollments` definer | AMD-EDU-05: raises without the settlement gate — housekeeping is operator-gated everywhere. An accepted enrollment older than 168 hours walks the escrow's legal path active → disputed → refunded so a ghosted seat always comes home; an in-progress enrollment with no completion for 30 days escalates to disputed for visibility. |
| Database | `edu_log` + guard trigger | AMD-EDU-06: every transition, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-EDU-01/06: open courses discoverable; closed courses party-only (the tutor and every enrolled learner) plus moderation; enrollments learner-or-tutor-or-moderator; log entries course-party-or-moderator; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-EDU-06: `dsar_export` gains an `education` key per course with role (tutor or learner), title, category, price, milestones, capacity, state and stamps, with an enrollments sub-array (the tutor sees all of a course's enrollments, the learner sees their own); `wallet_reconciliation` gains `openEducationDisputes`, `oldestEducationDisputeSeconds` and `stuckEducationEnrollments` beside the investment keys. |
| Edge | `education.ts` + `routes/education.ts` | 13 routes: create a course, the open catalogue, my courses, one course (with enrollments and log), close, enroll, my enrollments, one enrollment, start, confirm a milestone, dispute; moderation disputed queue and resolve. Value moves only inside `withSettlement` — exactly three endpoints (enroll, confirm, resolve); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/education/*` templates map to the `education` vertical — default-ON and all-ages, so any verified member passes (AMD-VERT-03/04). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/education.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row), deterministic ₦ formatting (no locale APIs), the even-split milestone projection mirroring the migration's integer arithmetic kobo-for-kobo, category and state labels, badges for every course and enrollment state, the draft builder re-checking bounds before the wire, and the action rules mirroring the state machines. |
| Parity | Go / Rust / Python mirrors | The `/v1/education` → education mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**A first course (AMD-EDU-01/02).** A verified member who teaches
WAEC mathematics lists a course: *WAEC Maths — algebra intensive*,
category exam_prep, ₦25,000 total, five milestones of ₦5,000, ten
seats. The course card shows **Open — enrolling** the same instant.
A parent browsing the catalogue enrolls their daughter — the full
₦25,000 locks in the parent's wallet as a milestone escrow inside the
enrolling call: the balance is untouched, the spendable drops, and
the enrollment card reads **Enrolled — waiting for the tutor**. A
seat is never half-bought: had the wallet been short, the refusal
would have named it and nothing would exist.

**The cadence (AMD-EDU-03).** The tutor starts the enrollment — the
ghosting clock stops — and the card flips to **In progress**. After
the first session block the learner confirms milestone one: ₦5,000
moves from the escrow to the tutor's wallet in paired ledger entries.
Four confirmations later the learner confirms the fifth and last:
the escrow completes and the enrollment completes with it, together —
**Completed** on both cards.

**A ghosted seat (AMD-EDU-05).** A learner enrolls in a photography
short course and the tutor never starts. At one hundred and
sixty-eight hours the janitor's expiry walk finds the accepted
enrollment, walks the escrow's legal path — active to disputed to
refunded — and the enrollment cancels: every kobo comes home and the
card reads **Cancelled**. A ghosted seat never strands money.

**A stalled delivery (AMD-EDU-05).** A language course starts well
and stops: one milestone confirmed, then silence. At thirty days the
expiry walk escalates the in-progress enrollment to disputed —
moderation's queue surfaces it with its age, and reconciliation's
`openEducationDisputes` counts it so ops and the janitor never
disagree.

**A wronged learner (AMD-EDU-04).** A learner pays ₦60,000 for a
professional certificate prep, confirms two milestones, and the tutor
disappears mid-course. The learner disputes; the escrow freezes with
₦36,000 still held. Moderation investigates and resolves with a
refund: the remaining three milestones come home in full and the
enrollment cancels. Had the evidence favoured the tutor, a release
would have paid the remainder and completed the enrollment. Above the
standing threshold the same resolution would have needed a second
moderator's approval — the four-eyes gate applies unchanged, on the
direct path and the approved path identically.

**A full house (AMD-EDU-02).** Ten learners hold the ten seats of the
algebra intensive; an eleventh tries and the refusal names it:
`sold_out`. The tutor closes the course — **Closed — no new seats** —
and the ten live enrollments run to completion, cancellation or
moderation regardless: closing a course stops selling seats, it never
strands one.

## What is deliberately NOT here

- **No free courses** — every seat is escrowed; a course with no
  price has no enrollment surface.
- **No per-lesson scheduling** — the milestone cadence IS the
  schedule; there is no calendar surface in v1.
- **No content hosting** — no videos, no files, no course materials;
  the platform is the booking and payment rail, not the classroom.
- **No geo-targeting** — the catalogue is one national list; no
  location filter, no radius.
- **No platform fee** — the tutor receives the full price; education
  introduces no fee machinery.
- **No separate vetted-tutor programme** — the catalogue row's
  "vetted tutors" rides the AMD-ONB stakeholder pipeline as the
  upgrade path, exactly like events' professional promoters; in v1
  any verified member lists.
- **No free text on an enrollment** — no memo, no note, no message;
  the only free text on the surface is the course title.
- **No adult gate** — education is an all-ages vertical like events:
  KYC-gated, default-ON, no opt-in write; an underage verified member
  may enroll and may list.
- **No mid-enrollment price change** — the terms pin at listing and
  the agreed price pins at enrollment; the guard makes both
  immutable.
