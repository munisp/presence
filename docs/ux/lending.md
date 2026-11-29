# Member-to-member lending — component map (SRS Addendum 001, AMD-LND-01..06)

Batch 74 ships the lending amendment: **member-to-member credit** — the
third feature surface on the expanded vertical catalogue (AMD-VXT-01).
A KYC-verified adult posts a loan request — a principal (₦0.01 to
₦50,000), an interest rate (0 to 20%) and a term (7 to 365 days). Any
other verified adult funds it: the principal leaves the lender's wallet
and lands in the borrower's **atomically** — a loan is never
half-funded. Repayment is one shot, principal + interest, computed with
truncating integer bps maths so the amount a card displays IS the amount
the hold moves; the lender confirms receipt and the loan is repaid. A
borrower who disputes a held repayment parks it for platform moderation:
**refund** returns it (the obligation stands), **release** pays it over
(the loan closes). A lender may forgive an active or defaulted loan — a
one-way gift. Lending introduces no new value machinery: funding and
repayment ride the AMD-PAY-12 wallet hold and the AMD-PAY-11 paired
ledger entries inside the AMD-PAY-15 settlement gate. Lending gates
under its own `lending` vertical, added to the catalogue at sort order
110 by batch 71 — **KYC-gated AND adult-gated, default-on** — and the
definers re-prove both standings at every use: the gate enforces the
member's own choice, never eligibility.

Free-text stance: a loan carries **no free text at all** — principal,
interest, term, state and stamps, all numeric. There is no reason
field, no note to the lender, no comment thread; the only prose on a
lending card is the copy registry's.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `lending_loans` + guard trigger | AMD-LND-01: borrower, principal (1–5,000,000 minor, NGN), interest (0–2000 bps), term (7–365 days). Terms immutable; lender/funded_at/due_at freeze once stamped; `open → active \| expired \| cancelled`, `active → repaid \| defaulted \| forgiven`, `defaulted → forgiven` — the database enforces it. |
| Database | `lending_repayments` + guard trigger | AMD-LND-02: unique `hold_id` back-reference; at most one LIVE repayment per loan (partial unique over held, disputed — a refunded repayment frees the loan). Terms immutable; `held → settled \| refunded \| disputed`, `disputed → settled \| refunded`. |
| Database | `create_loan_request` definer | AMD-LND-01: re-proves KYC + adult standing; bounded principal/interest/term; refuses `invalid_principal`, `invalid_interest`, `invalid_term`. |
| Database | `fund_loan` definer | AMD-LND-02: settlement-gated, KYC + adult re-proved; refuses `self_funding`, `blocked` (either direction) and the hold outcomes; places the lender's hold and releases it to the borrower via the ungranted `_lending_pay_held` — atomic. |
| Database | `repay_loan` definer | AMD-LND-02: settlement-gated, KYC re-proved, borrower only; one shot, principal + truncating bps interest; the hold IS the repayment; refuses `repayment_pending` while one is live. |
| Database | `confirm_repayment` definer | AMD-LND-02: lender plus settlement; a held repayment pays over and the loan flips to repaid. |
| Database | `dispute_repayment` definer | AMD-LND-03: the borrower only, held repayments only, deliberately NOT settlement-gated — a dispute is always available. |
| Database | `resolve_loan_repayment` definer | AMD-LND-03: moderator plus settlement, disputed repayments only. *refund* voids the hold back (the loan stays active); *release* pays the lender (the loan is repaid). |
| Database | `forgive_loan` definer | AMD-LND-04: the lender's one-way gift over active or defaulted loans; no value moves; refuses `repayment_pending` while value is live. |
| Database | `expire_stale_lending` definer | AMD-LND-05: unfunded requests expire at 30 days; active loans default past due + 7 days of grace — never with a live repayment. Raises if the settlement gate is off. |
| Database | `lending_events` + guard trigger | AMD-LND-06: every transition and row-level marker, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-LND-06: open requests discoverable; repayments and events party-or-moderator; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-LND-06: `dsar_export` gains a `lending` key per loan with role, counterparty, terms, stamps and repayment history; `wallet_reconciliation` gains `openLendingDisputes`, `oldestLendingDisputeSeconds` and `stuckLendingLoans` beside the estate keys. |
| Edge | `lending.ts` + `routes/lending.ts` | 13 routes: request create, open list, mine, read one (with repayments and events), cancel, fund; loans mine, repay, confirm, forgive; repayment dispute; moderation queue and resolve. Value moves only inside `withSettlement` — exactly four endpoints (fund, repay, confirm, resolve); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/lending/*` templates map to the `lending` vertical — a caller who narrowed lending off gets the same neutral 403 (AMD-VERT-03). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/lending.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row), the truncating bps repayment maths cross-pinned to the definer, deterministic ₦ and percent formatting (no locale APIs), the due/grace schedule label, state badges, and the fund/cancel/repay/confirm/dispute/forgive action rules mirroring the state machine. |
| Parity | Go / Rust / Python mirrors | The `/v1/lending` → lending mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**Borrowing (AMD-LND-01/02).** A verified adult requests ₦10,000 at 10%
for 30 days. The request sits on the open board — any verified adult can
fund it. A lender funds: ₦10,000 leaves their wallet and arrives in the
borrower's in the same breath; the due date stamps. Thirty days later
the borrower repays ₦11,000 — held, not spent — the lender confirms,
and the ₦11,000 lands. Every card always showed the same numbers the
ledger moved.

**A disputed repayment (AMD-LND-03).** The borrower repaid but the
lender went quiet — or the borrower claims the terms were wrong. The
borrower disputes: the ₦11,000 stays parked, resolvable both ways.
Moderation refunds it (the loan stays active; the borrower repays
again) or releases it (the lender is paid; the loan closes). There is
no silent state: a disputed repayment appears in reconciliation within
the same second.

**Default and forgiveness (AMD-LND-04/05).** The due date passes. Seven
days of grace later the janitor marks the loan defaulted — a record of
standing, not a collections machine: v1 has no penalties, no compounding,
no credit score. The lender may still forgive — the obligation closes as
a gift. Renegotiation is a fresh request after resolution, never a
reschedule.

**An expired request (AMD-LND-05).** A request nobody funds expires at
30 days. No value was ever held; the expiry is a clean state flip, and
the borrower may post again.

## What is deliberately NOT here

No licensed-lender accounts (the AMD-ONB stakeholder pipeline is the
upgrade path — a licensed-lender application kind plugs into these same
tables without a schema change), no partial repayments (one shot keeps
the held value exactly resolvable), no rescheduling or refinancing, no
credit scoring (the platform records outcomes, it does not score), no
platform fee on lending, no free text anywhere on a loan, and no
collections automation — default is a record, forgiveness is the only
exit.
