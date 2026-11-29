/**
 * Member-to-member micro-cover (SRS Addendum 001 — AMD-INS-01..06):
 * client contract.
 *
 * A member posts a cover request — a cover amount, the premium they
 * will pay, a category and a term — any verified adult member
 * underwrites it atomically (their stake hold as collateral, the
 * covered's premium hold as the earned premium), the covered files a
 * claim against a live policy, the provider accepts or rejects, and
 * platform moderation resolves a disputed claim deterministically. The
 * catalogue marks insurance requires_kyc + requires_adult: the gate
 * enforces the member's own choice and the definers re-prove both
 * standings at use.
 *
 * The constants and transition tables mirror services/edge/src/insurance.ts,
 * which mirrors db/migrations/0045_insurance.sql; the client test
 * cross-pins all three. The client never decides a transition or an
 * eligibility outcome — it mirrors them so a card can explain its own
 * state; the definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
 */

/** AMD-INS-01: a cover amount rides the AMD-PAY-05 ceiling. */
export const INSURANCE_MAX_COVER_MINOR = 5_000_000;
/** AMD-INS-01: a term runs 7..365 days. */
export const INSURANCE_MIN_TERM_DAYS = 7;
export const INSURANCE_MAX_TERM_DAYS = 365;
/** AMD-INS-05: an open cover request expires at 30 days. */
export const INSURANCE_REQUEST_TTL_DAYS = 30;
/** AMD-INS-01: NGN is the launch currency (AMD-PAY-10). */
export const INSURANCE_CURRENCY = "NGN";

/** AMD-INS-01: the cover categories. */
export const INSURANCE_CATEGORIES = [
  "health", "device", "travel", "asset", "event", "other",
] as const;
export type InsuranceCategory = (typeof INSURANCE_CATEGORIES)[number];

/** AMD-INS-03: the claim reason codes. */
export const INSURANCE_REASON_CODES = [
  "damage", "loss", "theft", "accident", "cancellation", "other",
] as const;
export type InsuranceReasonCode = (typeof INSURANCE_REASON_CODES)[number];

/** AMD-INS-01: the policy state machine. */
export const INSURANCE_POLICY_STATES = [
  "open", "active", "settled", "paid_out", "expired", "cancelled",
] as const;
export type InsurancePolicyState = (typeof INSURANCE_POLICY_STATES)[number];

/** AMD-INS-03: the claim state machine. */
export const INSURANCE_CLAIM_STATES = [
  "filed", "accepted", "rejected", "disputed", "paid", "upheld",
] as const;
export type InsuranceClaimState = (typeof INSURANCE_CLAIM_STATES)[number];

/**
 * AMD-INS-01/03: every legal transition — byte-identical to the guard
 * transition tables in the migration.
 */
export const INSURANCE_POLICY_TRANSITIONS: ReadonlyArray<
  readonly [InsurancePolicyState, InsurancePolicyState]
> = [
  ["open", "active"],
  ["open", "expired"],
  ["open", "cancelled"],
  ["active", "settled"],
  ["active", "paid_out"],
];

export const INSURANCE_CLAIM_TRANSITIONS: ReadonlyArray<
  readonly [InsuranceClaimState, InsuranceClaimState]
> = [
  ["filed", "accepted"],
  ["filed", "rejected"],
  ["rejected", "disputed"],
  ["disputed", "paid"],
  ["disputed", "upheld"],
];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of a policy row (GET /v1/insurance/...). */
export interface InsurancePolicyWire {
  policyId: string;
  covered: string;
  provider: string | null;
  coverAmountMinor: number;
  premiumMinor: number;
  category: InsuranceCategory;
  termDays: number;
  currency: string;
  state: InsurancePolicyState;
  stakeHoldId: string | null;
  premiumHoldId: string | null;
  createdAt: string;
  underwrittenAt: string | null;
  termEndsAt: string | null;
  settledAt: string | null;
  paidOutAt: string | null;
  expiredAt: string | null;
  cancelledAt: string | null;
}

/** The wire shape of one claim. */
export interface InsuranceClaimWire {
  claimId: string;
  policyId: string;
  reasonCode: InsuranceReasonCode;
  occurredOn: string;
  state: InsuranceClaimState;
  createdAt: string;
  decidedAt: string | null;
  disputedAt: string | null;
  resolvedAt: string | null;
}

/**
 * The wire shape of one policy event. `eventId` is a bigserial — it
 * crosses the wire as a string (node-pg int8). `toState` is a policy
 * state or one of the row-level markers (claim_filed, claim_rejected,
 * claim_disputed).
 */
export interface InsuranceEventWire {
  eventId: string;
  actor: string | null;
  fromState: string | null;
  toState: string;
  at: string;
}

const UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
const ISO_DATE_RE = /^\d{4}-\d{2}-\d{2}$/;

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

function isUuid(value: unknown): value is string {
  return typeof value === "string" && UUID_RE.test(value);
}

function isMinor(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

function isIsoOrNull(value: unknown): value is string | null {
  return value === null || typeof value === "string";
}

/** A wire policy the client cannot read is dropped, never repaired. */
export function parseInsurancePolicyWire(
  body: unknown,
): InsurancePolicyWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 18) return null;
  const {
    policyId, covered, provider, coverAmountMinor, premiumMinor, category,
    termDays, currency, state, stakeHoldId, premiumHoldId, createdAt,
    underwrittenAt, termEndsAt, settledAt, paidOutAt, expiredAt,
    cancelledAt,
  } = body;
  if (!isUuid(policyId) || !isUuid(covered)) return null;
  if (provider !== null && !isUuid(provider)) return null;
  if (stakeHoldId !== null && !isUuid(stakeHoldId)) return null;
  if (premiumHoldId !== null && !isUuid(premiumHoldId)) return null;
  if (!isMinor(coverAmountMinor) || coverAmountMinor === 0
      || (coverAmountMinor as number) > INSURANCE_MAX_COVER_MINOR) {
    return null;
  }
  if (!isMinor(premiumMinor) || premiumMinor === 0
      || (premiumMinor as number) >= (coverAmountMinor as number)) {
    return null;
  }
  if (typeof category !== "string"
      || !(INSURANCE_CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (typeof termDays !== "number" || !Number.isSafeInteger(termDays)
      || termDays < INSURANCE_MIN_TERM_DAYS
      || termDays > INSURANCE_MAX_TERM_DAYS) {
    return null;
  }
  if (currency !== INSURANCE_CURRENCY) return null;
  if (typeof state !== "string"
      || !(INSURANCE_POLICY_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(underwrittenAt) || !isIsoOrNull(termEndsAt)
      || !isIsoOrNull(settledAt) || !isIsoOrNull(paidOutAt)
      || !isIsoOrNull(expiredAt) || !isIsoOrNull(cancelledAt)) {
    return null;
  }
  return {
    policyId, covered, provider: provider as string | null,
    coverAmountMinor: coverAmountMinor as number,
    premiumMinor: premiumMinor as number,
    category: category as InsuranceCategory,
    termDays: termDays as number,
    currency, state: state as InsurancePolicyState,
    stakeHoldId: stakeHoldId as string | null,
    premiumHoldId: premiumHoldId as string | null,
    createdAt, underwrittenAt, termEndsAt, settledAt, paidOutAt,
    expiredAt, cancelledAt,
  };
}

/** A wire claim the client cannot read is dropped, never repaired. */
export function parseInsuranceClaimWire(
  body: unknown,
): InsuranceClaimWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 9) return null;
  const {
    claimId, policyId, reasonCode, occurredOn, state, createdAt,
    decidedAt, disputedAt, resolvedAt,
  } = body;
  if (!isUuid(claimId) || !isUuid(policyId)) return null;
  if (typeof reasonCode !== "string"
      || !(INSURANCE_REASON_CODES as readonly string[]).includes(reasonCode)) {
    return null;
  }
  if (typeof occurredOn !== "string" || !ISO_DATE_RE.test(occurredOn)) {
    return null;
  }
  if (typeof state !== "string"
      || !(INSURANCE_CLAIM_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(decidedAt) || !isIsoOrNull(disputedAt)
      || !isIsoOrNull(resolvedAt)) {
    return null;
  }
  return {
    claimId, policyId, reasonCode: reasonCode as InsuranceReasonCode,
    occurredOn, state: state as InsuranceClaimState, createdAt,
    decidedAt, disputedAt, resolvedAt,
  };
}

/** An event wire the client cannot read is dropped, never repaired. */
export function parseInsuranceEventWire(
  body: unknown,
): InsuranceEventWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 5) return null;
  const { eventId, actor, fromState, toState, at } = body;
  if (typeof eventId !== "string" || !/^[0-9]+$/.test(eventId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && typeof fromState !== "string") return null;
  if (typeof toState !== "string" || toState.length < 1
      || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return { eventId, actor, fromState, toState: toState as string, at };
}

// ---------------------------------------------------------------------------
// Drafting — the client-known refusals
// ---------------------------------------------------------------------------

export interface CoverRequestDraft {
  coverAmountMinor: number;
  premiumMinor: number;
  category: InsuranceCategory;
  termDays: number;
}

export type CoverRequestRefusal =
  "invalid_cover" | "invalid_premium" | "invalid_category" | "invalid_term";

/**
 * The refusals the client can know before the wire: the bounds of
 * AMD-INS-01. Eligibility (KYC + adult) and underwriting standing are
 * server-side.
 */
export function buildCoverRequestDraft(
  coverAmountMinor: number,
  premiumMinor: number,
  category: string,
  termDays: number,
): { ok: true; draft: CoverRequestDraft } | { ok: false; refusal: CoverRequestRefusal } {
  if (!Number.isSafeInteger(coverAmountMinor) || coverAmountMinor < 1
      || coverAmountMinor > INSURANCE_MAX_COVER_MINOR) {
    return { ok: false, refusal: "invalid_cover" };
  }
  if (!Number.isSafeInteger(premiumMinor) || premiumMinor < 1
      || premiumMinor >= coverAmountMinor) {
    return { ok: false, refusal: "invalid_premium" };
  }
  if (!(INSURANCE_CATEGORIES as readonly string[]).includes(category)) {
    return { ok: false, refusal: "invalid_category" };
  }
  if (!Number.isSafeInteger(termDays) || termDays < INSURANCE_MIN_TERM_DAYS
      || termDays > INSURANCE_MAX_TERM_DAYS) {
    return { ok: false, refusal: "invalid_term" };
  }
  return {
    ok: true,
    draft: {
      coverAmountMinor,
      premiumMinor,
      category: category as InsuranceCategory,
      termDays,
    },
  };
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦50,000.00 — no locale APIs. */
export function formatInsuranceAmount(
  amountMinor: number,
  currency: string = INSURANCE_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short display label for a cover category. */
export function insuranceCategoryLabel(category: InsuranceCategory): string {
  switch (category) {
    case "health": return "Health";
    case "device": return "Device";
    case "travel": return "Travel";
    case "asset": return "Asset";
    case "event": return "Event";
    case "other": return "Other";
  }
}

/** Short display label for a claim reason code. */
export function insuranceReasonLabel(reasonCode: InsuranceReasonCode): string {
  switch (reasonCode) {
    case "damage": return "Damage";
    case "loss": return "Loss";
    case "theft": return "Theft";
    case "accident": return "Accident";
    case "cancellation": return "Cancellation";
    case "other": return "Other";
  }
}

/** Short state badge for a policy card. */
export function insurancePolicyBadge(state: InsurancePolicyState): string {
  switch (state) {
    case "open": return "Open — awaiting an underwriter";
    case "active": return "Active — cover running";
    case "settled": return "Settled — term ended";
    case "paid_out": return "Paid out — claim paid";
    case "expired": return "Expired — ununderwritten";
    case "cancelled": return "Cancelled";
  }
}

/** Short state badge for a claim row. */
export function insuranceClaimBadge(state: InsuranceClaimState): string {
  switch (state) {
    case "filed": return "Filed — awaiting the provider";
    case "accepted": return "Accepted — paid";
    case "rejected": return "Rejected";
    case "disputed": return "In dispute";
    case "paid": return "Paid — resolved";
    case "upheld": return "Rejection upheld";
  }
}

/**
 * The cover label for an active policy: whole days of cover left.
 * Deterministic — the caller passes now.
 */
export function insuranceCoverLabel(
  state: InsurancePolicyState,
  termEndsAt: string | null,
  nowMs: number,
): string | null {
  if (state !== "active" || termEndsAt === null) return null;
  const ends = Date.parse(termEndsAt);
  if (!Number.isFinite(ends)) return null;
  const dayMs = 86_400_000;
  if (nowMs <= ends) {
    const days = Math.ceil((ends - nowMs) / dayMs);
    return `Covered for ${days} more day${days === 1 ? "" : "s"}`;
  }
  return "Term ended — settles on the next sweep";
}

/** A live claim (filed or disputed), when one exists. */
export function liveInsuranceClaim(
  claims: ReadonlyArray<Pick<InsuranceClaimWire, "state">>,
): boolean {
  return claims.some((c) => c.state === "filed" || c.state === "disputed");
}

/** The viewer's role on a policy, or null when they are outside it. */
export function insuranceRole(
  policy: Pick<InsurancePolicyWire, "covered" | "provider">,
  viewerId: string,
): "covered" | "provider" | null {
  if (policy.covered === viewerId) return "covered";
  if (policy.provider === viewerId) return "provider";
  return null;
}

/** The underwrite action exists only on an open request the viewer did not post. */
export function canUnderwritePolicy(
  policy: Pick<InsurancePolicyWire, "state" | "covered">,
  viewerId: string,
): boolean {
  return policy.state === "open" && policy.covered !== viewerId;
}

/** The cancel action exists only for the covered while open. */
export function canCancelCoverRequest(
  policy: Pick<InsurancePolicyWire, "state" | "covered">,
  viewerId: string,
): boolean {
  return policy.state === "open" && policy.covered === viewerId;
}

/** The file-claim action exists only for the covered of an active policy
 * with no live claim. */
export function canFileClaim(
  policy: Pick<InsurancePolicyWire, "state" | "covered">,
  hasLiveClaim: boolean,
  viewerId: string,
): boolean {
  return policy.state === "active" && policy.covered === viewerId
    && !hasLiveClaim;
}

/** The accept/reject actions exist only for the provider over a filed claim. */
export function canDecideClaim(
  policy: Pick<InsurancePolicyWire, "state" | "provider">,
  claim: Pick<InsuranceClaimWire, "state"> | null,
  viewerId: string,
): boolean {
  return policy.state === "active" && policy.provider === viewerId
    && claim !== null && claim.state === "filed";
}

/** The dispute action exists only for the covered over a rejected claim. */
export function canDisputeClaim(
  policy: Pick<InsurancePolicyWire, "state" | "provider" | "covered">,
  claim: Pick<InsuranceClaimWire, "state"> | null,
  viewerId: string,
): boolean {
  return policy.state === "active" && policy.covered === viewerId
    && claim !== null && claim.state === "rejected";
}

/**
 * The render model for a policy card: the structured rows a surface
 * shows, in order.
 */
export function insuranceItems(
  policy: Pick<
    InsurancePolicyWire,
    "state" | "coverAmountMinor" | "premiumMinor" | "category" | "termDays"
  >,
): Array<{ label: string; value: string }> {
  return [
    { label: "Cover", value: formatInsuranceAmount(policy.coverAmountMinor) },
    { label: "Premium", value: formatInsuranceAmount(policy.premiumMinor) },
    { label: "Category", value: insuranceCategoryLabel(policy.category) },
    { label: "Term", value: `${policy.termDays} days` },
    { label: "State", value: insurancePolicyBadge(policy.state) },
  ];
}
