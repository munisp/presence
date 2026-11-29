# Investments — component map (SRS Addendum 001, AMD-INV-01..06)

Batch 79 ships the investments amendment: **investments** — the eighth
feature surface on the expanded vertical catalogue (AMD-VXT-01) and the
**first default-OFF vertical**. A KYC-verified adult member who has
explicitly switched investments on in their settings opens the product
catalogue — money-market, fixed-income, agri or real-estate — picks a
product, sees its declared risk level, its term and its **DECLARED
per-term yield (never guaranteed)**, and subscribes from the wallet,
from the product's minimum up to its ceiling (never above ₦100,000).
The amount locks in the investor's wallet as a hold the moment the
position is created — never half-placed. The settlement sweep then
confirms the subscription: the hold voids, the paired ledger entries
move the exact amount from the member's wallet to the product's
settlement wallet, and the payout — principal plus the declared yield,
floored to the kobo — and the maturity date **pin**, never to
recompute. At maturity the sweep pays the pinned payout back with an
`INV-` receipt; a position whose product wallet cannot yet cover the
payout **stays active** until the top-up — there are no partial
payouts. A product that goes inactive before confirmation and a
position the sweep cannot confirm inside twenty-four hours both fail
with a **full refund**. The investor cancels while the position is
still held — the hold voids, nothing ever moved; an active position
is **locked to maturity** — there is no early exit in v1. Platform
moderation reverses a paid position deterministically — the exact
payout moves back. Investments introduces no new value machinery: the
hold rides the AMD-PAY-12 wallet hold and the AMD-PAY-11 paired ledger
entries inside the AMD-PAY-15 settlement gate, and the product's
settlement wallet is a platform-owned account invisible to members,
exactly like the AMD-PAY-13 fee wallet and the AMD-BIL-01 biller
wallets. Investments gates under its own `investments` vertical,
added to the catalogue at sort order 160 by batch 71 — **KYC-gated,
adult-gated, default-OFF**: the member opts in explicitly, the
settings write re-proves KYC and age, and the subscribe definer
re-proves all three standings — KYC, age and the opt-in — at every
use: the gate enforces the member's own choice AND their eligibility.

Free-text stance: an investment position carries **no free text at
all** — no memo, no note, no description. The only words on a position
card are the copy registry's, and the product surface never uses
guaranteed-return language: yields are **declared**, and the copy says
so.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `investment_products` + guard trigger | AMD-INV-01: slug, label, category (money-market, fixed-income, agri, real-estate), declared risk (low, moderate, high), term (30–365 days), DECLARED per-term yield (1–2000 bps — never guaranteed), per-product amount bounds (≤ 10,000,000 minor, NGN), active flag, settlement wallet (kind `product`, owner NULL — invisible to application reads). Append-only — a product is deactivated, never deleted; every term but `active` immutable. Four starter products seeded with pinned wallet and product ids. |
| Database | `investment_positions` + guard trigger | AMD-INV-02: investor, product, amount inside the product's bounds, unique hold back-reference, payout pinned at activation. `held → active \| failed \| cancelled`, `active → paid`, `paid → reversed` — the database enforces it; active requires its payout and maturity stamps, paid its receipt, failed its governed reason, every state its stamp. |
| Database | `subscribe_investment` definer | AMD-INV-03: settlement-gated; refuses `kyc_required`, `adult_required`, `opt_in_required` — the default-OFF opt-in re-proved at use — then `unknown_product`, `product_inactive`, `invalid_amount`, `wallet_unavailable`; places the hold on the INVESTOR's own wallet in the same call — the amount is provably set aside the moment the position exists; raw hold outcomes refuse cleanly. Atomic. |
| Database | `settle_investments` definer | AMD-INV-04: raises without the settlement gate — housekeeping is operator-gated everywhere. Two queues, deterministic: the held queue confirms or fails in created-at order (`product_inactive` and the 24-hour `confirmation_timeout` fail with a full refund; everything else activates member → product wallet through `_inv_activate_held` with payout and maturity pinned); the maturity queue pays what the product wallets cover through `_inv_pay_matured` with an `INV-` receipt — a position the wallet cannot cover STAYS ACTIVE for a later sweep after the top-up. No partial payouts. |
| Database | `cancel_investment` definer | AMD-INV-05: investor plus settlement, held positions only; the hold voids — nothing ever moved. An active position is locked to maturity — no early exit in v1. |
| Database | `reverse_investment` definer | AMD-INV-05: moderator plus settlement, paid positions only; the paired entries move the exact payout back member → product wallet — the audit-recovery path, raising loud and named when the member balance no longer covers the payout. |
| Database | `investment_log` + guard trigger | AMD-INV-06: every transition, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-INV-06: active products discoverable (moderation sees all); positions and log entries investor-or-moderator; product settlement wallets invisible to every application read; no write policies anywhere — definer-only writes. Browsing the catalogue is NOT using the vertical: the opt-in gate lives in the subscribe definer and the edge gate. |
| Database | DSAR + reconciliation | AMD-INV-06: `dsar_export` gains an `investments` key per position with product, category, risk, amount, pinned payout, state, receipt and stamps; `wallet_reconciliation` gains `pendingInvestments`, `oldestPendingInvestmentSeconds`, `stuckInvestments`, `maturedUnpaidPositions` and `oldestMaturedUnpaidSeconds` beside the bill keys. |
| Edge | `investments.ts` + `routes/investments.ts` | 9 routes: product catalogue, one product, subscribe, mine, read one (with log), cancel; moderation pending queue, settle sweep and reverse. Value moves only inside `withSettlement` — exactly four endpoints (subscribe, cancel, settle, reverse); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/investments/*` templates map to the `investments` vertical — a caller who has not opted in gets the same neutral 403 (AMD-VERT-03/04). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/investments.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row), deterministic ₦ formatting (no locale APIs), the payout projection mirroring the migration's integer arithmetic, category, risk, state and failure labels, the draft builder re-checking the product's bounds before the wire, and the investor-only cancel rule mirroring the state machine. |
| Parity | Go / Rust / Python mirrors | The `/v1/investments` → investments mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**Opting in, then a first subscription (AMD-INV-01/03).** A verified
member hears about the Naira Money Market Fund and looks for it — the
surface is nowhere: investments is **off by default**. In settings
they switch it on; the write re-proves their KYC and their age before
it lands. Now the catalogue appears: four products with their declared
risk, term and DECLARED yield — *declared, never guaranteed*, the card
says. They subscribe ₦5,000 to the fund. The amount locks in their
wallet the same instant — the balance is untouched, the spendable
drops. The settlement sweep confirms the subscription: the hold voids,
₦5,000 moves from the member's wallet to the product's settlement
wallet in paired ledger entries, and the position card flips to
**Active — locked to maturity** with the payout ₦5,225 and the
maturity date pinned, ninety days out.

**The payout (AMD-INV-04).** Ninety days later the sweep's maturity
queue reaches the position: the product wallet covers the pinned
payout, so ₦5,225 moves back to the member in paired ledger entries
and the card flips to **Paid out — receipt ready** with its `INV-`
receipt. Had the product wallet been short, the position would have
stayed **Active** — no partial payout, ever — with reconciliation's
`maturedUnpaidPositions` counting it until the platform tops the
wallet up and the next sweep pays it in full.

**A change of mind (AMD-INV-05).** A member subscribes ₦2,500 to the
Agri Cycle Pool and reconsiders a breath later. The position is still
held — they cancel it: the hold voids, the spendable comes back, and
the ledger shows nothing ever moved. An active position would have
been locked to maturity instead — the member chose the term, and the
term holds.

**The product goes dark (AMD-INV-04).** A member subscribes to the
Treasury Note; before the sweep runs, the platform deactivates the
product — the provider pulled it upstream. The sweep reaches the
position, sees the product inactive and fails it with a **full
refund**: the hold voids, the position card reads *Failed — refunded ·
The product is unavailable*. The catalogue stops listing the product
to members the same moment; moderation still sees it, and the audit
trail never loses the row — products are deactivated, never deleted.

**The clock (AMD-INV-06).** A position the sweep cannot confirm inside
twenty-four hours fails `confirmation_timeout` with a full refund — a
hold never strands forever, and reconciliation's `stuckInvestments`
surfaces every position waiting on the sweep so ops and the janitor
never disagree.

**A wronged member (AMD-INV-05).** A paid position turns out to be
wrong — the member's account was compromised and support agrees after
the investigation. Moderation reverses the paid position: the paired
entries move the exact payout back from the member's wallet to the
product's settlement wallet. If the member's balance can no longer
cover the payout, the reversal refuses loudly — a named exception,
never a silent negative balance.

## What is deliberately NOT here

- **No guaranteed returns** — yields are DECLARED, never guaranteed;
  the catalogue copy, the cards and the docs all say so, and the
  payout pins at activation so it can never drift.
- **No free text** — no memo, note or description field anywhere; the
  only words on a position card are the copy registry's.
- **No early exit** — an active position is locked to maturity; the
  investor's cancellation exists only while held.
- **No secondary market** — a position is not transferable; there is
  no member-to-member investment surface.
- **No member dispute surface** — the product is a platform settlement
  account, not a member; a held position is the investor's to cancel,
  a paid position is moderation's to reverse (the support path).
- **No mid-term dividends** — the payout lands once, at maturity.
- **No auto-rollover** — a paid position is final; a new subscription
  is a fresh decision that re-proves the gate standings.
- **No partial payouts** — a matured position the product wallet
  cannot cover stays active until the top-up; reconciliation counts
  it.
- **No product self-serve onboarding** — the catalogue is
  platform-managed; product onboarding rides the AMD-ONB stakeholder
  pipeline.
- **No live fund-manager integration** — the settlement sweep models
  provider confirmation and payout inside the platform; the
  licensed-provider rails plug in behind it as the upgrade path,
  exactly like the reference engines stand in for the real OpenKYC
  stack.
