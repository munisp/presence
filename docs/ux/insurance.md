# Member-to-member micro-cover — component map (SRS Addendum 001, AMD-INS-01..06)

Batch 75 ships the insurance amendment: **member-to-member micro-cover** —
the fourth feature surface on the expanded vertical catalogue
(AMD-VXT-01). A KYC-verified adult posts a cover request — a cover
amount (₦0.01 to ₦50,000), the premium they will pay (always less than
the cover), a category (health, device, travel, asset, event, other)
and a term (7 to 365 days). Any other verified adult underwrites it
**atomically**: the provider stakes the full cover as collateral and the
covered's premium is held in the same breath — a policy is never
half-underwritten. The stake is collateral, not income: it pays to the
covered when a claim is paid and voids back to the provider when the
term ends clean. The premium is earned at underwriting: it pays to the
provider at every resolution past underwriting. The covered files a
claim — a reason code and an incident date, no free text — the provider
pays or declines, and a declined claim escalates to platform moderation:
**payout** pays the stake to the covered, **uphold** returns it to the
provider. Micro-cover introduces no new value machinery: both escrows
ride the AMD-PAY-12 wallet hold and the AMD-PAY-11 paired ledger entries
inside the AMD-PAY-15 settlement gate. Insurance gates under its own
`insurance` vertical, added to the catalogue at sort order 120 by
batch 71 — **KYC-gated AND adult-gated, default-on** — and the definers
re-prove both standings at every use: the gate enforces the member's
own choice, never eligibility.

Free-text stance: a policy carries **no free text at all** — cover,
premium, category, term, state and stamps, all structured. A claim is a
reason code and a date. There is no description field, no evidence
upload, no comment thread; the only prose on an insurance card is the
copy registry's.

## The contract at a glance

| Layer | Piece | What it guarantees |
| --- | --- | --- |
| Database | `insurance_policies` + guard trigger | AMD-INS-01: covered, cover (1–5,000,000 minor, NGN), premium (> 0, < cover), category, term (7–365 days). Terms immutable; provider/underwritten_at/term_ends_at and both hold ids freeze once stamped; `open → active \| expired \| cancelled`, `active → settled \| paid_out` — the database enforces it. |
| Database | `insurance_claims` + guard trigger | AMD-INS-03: reason code, incident date; at most one LIVE claim per policy (partial unique over filed, disputed — a rejected claim frees re-filing). `filed → accepted \| rejected`, `rejected → disputed`, `disputed → paid \| upheld`. |
| Database | `create_cover_request` definer | AMD-INS-01: re-proves KYC + adult standing; bounded cover/premium/category/term; refuses `invalid_cover`, `invalid_premium`, `invalid_category`, `invalid_term`. |
| Database | `underwrite_policy` definer | AMD-INS-02: settlement-gated, KYC + adult re-proved; refuses `self_underwriting`, `blocked` (either direction) and the hold outcomes; places the provider's stake hold AND the covered's premium hold in one definer — if the premium hold fails, the stake hold is voided before the outcome returns. Atomic. |
| Database | `file_claim` definer | AMD-INS-03: the covered only, active policies only, deliberately NOT settlement-gated — a claim is always available; refuses `cover_ended`, `invalid_incident_date` (future, or before underwriting) and `claim_pending`. |
| Database | `accept_claim` definer | AMD-INS-04: provider plus settlement; the stake pays to the covered, the premium pays to the provider, the policy flips to paid_out. |
| Database | `reject_claim` definer | AMD-INS-04: the provider only, filed claims only; no value moves; a rejected claim frees re-filing. |
| Database | `dispute_claim` definer | AMD-INS-04: the covered only, rejected claims only, deliberately NOT settlement-gated — a dispute is always available. |
| Database | `resolve_insurance_claim` definer | AMD-INS-04: moderator plus settlement, disputed claims only. *payout* pays the stake to the covered and the premium to the provider (claim paid, policy paid_out); *uphold* voids the stake back and pays the premium (claim upheld, policy settled). |
| Database | `expire_stale_insurance` definer | AMD-INS-05: open requests expire at 30 days (no value was ever held); an active policy past its term end settles — stake voided, premium paid — never with a live claim. Raises if the settlement gate is off. |
| Database | `insurance_events` + guard trigger | AMD-INS-06: every transition and row-level marker, append-only for every path — the AMD-PAY-07 ledger discipline. |
| Database | RLS read shapes | AMD-INS-06: open requests discoverable; claims and events party-or-moderator; no write policies anywhere — definer-only writes. |
| Database | DSAR + reconciliation | AMD-INS-06: `dsar_export` gains an `insurance` key per policy with role, counterparty, terms, stamps and claim history; `wallet_reconciliation` gains `openInsuranceDisputes`, `oldestInsuranceDisputeSeconds` and `stuckInsurancePolicies` beside the lending keys. |
| Edge | `insurance.ts` + `routes/insurance.ts` | 13 routes: request create, open list, mine, read one (with claims and events), cancel, underwrite; policies mine, claim file; claim accept, reject, dispute; moderation queue and resolve. Value moves only inside `withSettlement` — exactly three endpoints (underwrite, accept, resolve); every POST rate-limited; strict parsers with exact key counts. |
| Edge | `verticals.ts` gate | `/v1/insurance/*` templates map to the `insurance` vertical — a caller who narrowed insurance off gets the same neutral 403 (AMD-VERT-03). The gate needed no change: batch 71's prefix was already complete. |
| Client | `presence/insurance.ts` | Constant and transition-table mirrors, fail-closed wire parsers (an extra field refuses the row), deterministic ₦ formatting (no locale APIs), the cover-days-left label, category/reason labels, state badges, and the underwrite/cancel/file/decide/dispute action rules mirroring the state machine. |
| Parity | Go / Rust / Python mirrors | The `/v1/insurance` → insurance mapping and the 22-row catalogue were pinned by batch 71 in all three parity mirrors and their tests — this batch adds no parity change, proving the gate was complete before the routes landed. |

## Journeys

**Covering a device (AMD-INS-01/02).** A verified adult requests ₦20,000
of device cover for a ₦1,000 premium over 90 days. The request sits on
the open board — any verified adult can underwrite it. A provider
underwrites: ₦20,000 locks in their wallet as the stake, ₦1,000 locks
in the covered's as the premium — both in the same breath; the term end
stamps. Every card always showed the same numbers the ledger moved.

**A paid claim (AMD-INS-03/04).** The device breaks on day 40. The
covered files: damage, the incident date. The provider accepts — the
₦20,000 stake pays to the covered, the ₦1,000 premium pays to the
provider, the policy closes paid_out. Cover that pays out is the whole
point; the ledger shows both movements in the same second.

**A disputed claim (AMD-INS-04).** The provider declines — the covered
disputes. Both escrows stay parked, resolvable both ways. Moderation
pays out (the covered is made whole; the policy closes paid_out) or
upholds (the stake returns to the provider, the premium is kept; the
policy settles). There is no silent state: a disputed claim appears in
reconciliation within the same second.

**A clean term (AMD-INS-05).** Ninety days pass with no claim. The
janitor settles the policy: the stake voids back to the provider, the
premium pays over — the provider earned the premium for carrying the
risk. A live claim pauses the clock: the held value resolves first.

**An expired request (AMD-INS-05).** A request nobody underwrites
expires at 30 days. No value was ever held; the expiry is a clean state
flip, and the covered may post again.

## What is deliberately NOT here

No licensed-underwriter accounts (the AMD-ONB stakeholder pipeline is
the upgrade path — a licensed-underwriter application kind plugs into
these same tables without a schema change), no partial claims (the
stake resolves whole, both ways, at any moment), no renewals (a fresh
request after settlement, never a reschedule), no actuarial pricing
(the premium is the covered's offer, not a computed rate), no platform
fee on insurance, no free text or evidence uploads anywhere on a policy
or claim, and no claims automation — the provider decides, moderation
resolves, the janitor only runs clocks.
