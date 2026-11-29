# Bills and utilities — component map (SRS Addendum 001, AMD-BIL-01..06)

Batch 78 ships the utilities amendment: **bills and utilities** — the
seventh feature surface on the expanded vertical catalogue
(AMD-VXT-01). A KYC-verified member opens the biller directory —
power, water, data or TV — picks a biller, enters the biller's account
reference (a meter number, customer account, phone or smartcard
number, machine-checked against the biller's own format) and pays from
the wallet, from the biller's minimum up to its ceiling (never above
₦100,000). The amount locks in the payer's wallet as a hold the moment
the payment is created — never half-paid. The settlement sweep then
confirms the bill: the hold voids, the paired ledger entries move the
exact amount from the member's wallet to the biller's settlement
wallet, and the receipt lands — a receipt reference for every biller,
plus a deterministic twenty-digit prepaid token for power. A biller
that goes inactive, an account reference the biller rejects and a
payment the sweep cannot confirm inside twenty-four hours all fail
with a **full refund**. The payer cancels while the payment is still
pending — the hold voids, nothing ever moved. Platform moderation
reverses a settled payment deterministically — the exact amount moves
back. Utilities introduces no new value machinery: the hold rides the
AMD-PAY-12 wallet hold and the AMD-PAY-11 paired ledger entries inside
the AMD-PAY-15 settlement gate, and the biller's settlement wallet is
a platform-owned account invisible to members, exactly like the
AMD-PAY-13 fee wallet. Utilities gates under its own `utilities`
vertical, added to the catalogue at sort order 150 by batch 71 —
**KYC-gated, NOT adult-gated, default-on** — bills are an all-ages
surface; the definers re-prove KYC standing at every use: the gate
enforces the member's own choice, never eligibility.

Free-text stance: a bill payment carries **no free text at all** — no
memo, no narration, no description. The account reference is a bounded
machine-checked string (1–40 characters, matched against the biller's
format at pay time and re-checked at settle time), never a sentence;
on screen it is masked to its last four characters, and it never
touches matching, discovery or the interest graph. The only words on
a payment card are the copy registry's.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `billers` + guard trigger | AMD-BIL-01: slug, label, category (power, water, data, tv), account-reference label and machine-checked format, per-biller amount bounds (≤ 10,000,000 minor, NGN), active flag, settlement wallet (kind `biller`, owner NULL — invisible to application reads). Append-only — a biller is deactivated, never deleted; every term but `active` immutable. Six starter billers seeded with pinned wallet and biller ids. |
| Database | `bill_payments` + guard trigger | AMD-BIL-02: payer, biller, bounded account reference (1–40 chars), amount inside the biller's bounds, unique hold back-reference. `pending → settled \| failed \| cancelled`, `settled → reversed` — the database enforces it; settled requires its receipt, failed its governed reason, every state its stamp. |
| Database | `pay_bill` definer | AMD-BIL-02: settlement-gated, KYC re-proved; refuses `unknown_biller`, `biller_inactive`, `invalid_account_ref`, `invalid_amount`, `wallet_unavailable`; places the hold on the PAYER's own wallet in the same call — the amount is provably set aside the moment the payment exists; raw hold outcomes refuse cleanly. Atomic. |
| Database | `settle_bill_payments` definer | AMD-BIL-03: raises without the settlement gate — housekeeping is operator-gated everywhere. Every pending payment confirms or fails, deterministically, in created-at order: `biller_inactive`, `account_ref_rejected` and the 24-hour `settlement_timeout` all fail with a full refund; everything else settles member → biller wallet through `_bill_settle_held` with its receipt — and a 20-digit prepaid token for power. |
| Database | `cancel_bill_payment` definer | AMD-BIL-04: payer plus settlement, pending payments only; the hold voids — nothing ever moved. A settled payment is no longer the payer's to cancel. |
| Database | `reverse_bill_payment` definer | AMD-BIL-05: moderator plus settlement, settled payments only; the paired entries move the exact amount back biller wallet → member. A settled payment only ever sits over value the biller wallet holds, so a reversal is always resolvable. |
| Database | `bill_log` + guard trigger | AMD-BIL-06: every transition, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-BIL-06: active billers discoverable (moderation sees all); payments and log entries payer-or-moderator; biller settlement wallets invisible to every application read; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-BIL-06: `dsar_export` gains a `utilities` key per payment with biller, account reference (the member's own receipt), amount, state, receipt and stamps; `wallet_reconciliation` gains `pendingBillPayments`, `oldestPendingBillSeconds` and `stuckBillPayments` beside the job keys. |
| Edge | `utilities.ts` + `routes/utilities.ts` | 9 routes: biller directory, one biller, pay, mine, read one (with log), cancel; moderation pending queue, settle sweep and reverse. Value moves only inside `withSettlement` — exactly four endpoints (pay, cancel, settle, reverse); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/utilities/*` templates map to the `utilities` vertical — a caller who narrowed utilities off gets the same neutral 403 (AMD-VERT-03). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/utilities.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row), deterministic ₦ formatting (no locale APIs), account-reference masking to the last four characters, category labels, state badges and failure labels, the draft builder re-checking the biller's format and bounds before the wire, and the payer-only cancel rule mirroring the state machine. |
| Parity | Go / Rust / Python mirrors | The `/v1/utilities` → utilities mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**A power bill with a token (AMD-BIL-02/03).** A verified member opens
the directory, picks Eko Power Prepaid, types the eleven-digit meter
number and pays ₦2,500. The amount locks in their wallet the same
instant — the balance is untouched, the spendable drops. The
settlement sweep confirms the bill: the hold voids, ₦2,500 moves from
the member's wallet to the biller's settlement wallet in paired ledger
entries, and the payment card flips to **Paid — receipt ready** with a
`BIL-` receipt reference and the twenty-digit prepaid token, grouped
in fives, ready to key into the meter.

**A change of mind (AMD-BIL-04).** A member pays ₦500 of NairaTel data
to the wrong phone number and notices a breath later. The payment is
still pending — they cancel it: the hold voids, the spendable comes
back, and the ledger shows nothing ever moved. A settled payment would
have been a support conversation instead — never a self-serve clawback.

**The biller goes dark (AMD-BIL-03).** A member pays a CelliCom data
bundle; before the sweep runs, the platform deactivates CelliCom —
outage upstream. The sweep reaches the payment, sees the biller
inactive and fails it with a **full refund**: the hold voids, the
payment card reads *Failed — refunded · The biller is unavailable*.
The directory stops listing CelliCom to members the same moment;
moderation still sees it, and the audit trail never loses the row —
billers are deactivated, never deleted.

**The account that isn't (AMD-BIL-02/03).** A meter number passes the
pay-time format check but the biller rejects it at confirmation — the
sweep's settle-time re-check fails the payment `account_ref_rejected`
with a full refund. No value ever moved: the hold simply voids, and
the member pays again with the right number.

**The clock (AMD-BIL-06).** A payment the sweep cannot confirm inside
twenty-four hours fails `settlement_timeout` with a full refund — a
hold never strands forever, and reconciliation's `stuckBillPayments`
surfaces every payment waiting on the sweep so ops and the janitor
never disagree.

**A wronged member (AMD-BIL-05).** A settled payment turns out to be
wrong — the member swears the smartcard was mistyped and support
agrees. Moderation reverses the settled payment: the paired entries
move the exact amount back from the biller's settlement wallet to the
member. The reversal is always resolvable because a settled payment
only ever sits over value the biller wallet still holds — biller
wallets never pay out in v1.

## What is deliberately NOT here

- **No free text** — no memo, narration or description field anywhere;
  the account reference is a machine-checked string, never a sentence.
- **No member dispute surface** — the biller is a platform settlement
  account, not a member; a pending payment is the payer's to cancel, a
  settled payment is moderation's to reverse (the support path).
- **No platform fee on bills in v1** — the convenience fee is the
  upgrade path; the biller's minimum-to-ceiling is the whole price.
- **No saved beneficiaries** — every payment keys its account
  reference fresh; favourites and beneficiary books ride a later
  batch.
- **No scheduled or recurring payments** — every payment is one shot;
  standing orders are the upgrade path.
- **No biller self-serve onboarding** — the directory is
  platform-managed; biller onboarding rides the AMD-ONB stakeholder
  pipeline.
- **No live vend integration** — the settlement sweep models provider
  confirmation inside the platform; the external vend rails plug in
  behind it as the upgrade path, exactly like the reference engines
  stand in for the real OpenKYC stack.
- **No airtime resale between members** — bills are member → biller
  only; member-to-member value moves through transfers, swaps and the
  other verticals.
