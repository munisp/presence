/**
 * Member-to-member micro-cover (SRS Addendum 001 — AMD-INS-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0045_insurance.sql
 * by tests/test_batch75.py — a change here without a matching migration
 * change fails the suite.
 *
 * A member posts a cover request — a cover amount, the premium they will
 * pay, a category and a term — any verified adult member underwrites it
 * atomically (their stake hold as collateral, the covered's premium hold
 * as the earned premium, both placed in one definer), the covered files
 * a claim against a live policy, the provider accepts or rejects, and
 * platform moderation resolves a disputed claim deterministically. The
 * catalogue row marks insurance requires_kyc + requires_adult: the
 * vertical gate enforces the member's own choice and the definers
 * re-prove both standings at use. Value moves exclusively through the
 * AMD-PAY-12 hold and the AMD-PAY-11 ledger inside the AMD-PAY-15
 * settlement gate — no new value machinery.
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

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface CoverRequestDraft {
  coverAmountMinor: number;
  premiumMinor: number;
  category: InsuranceCategory;
  termDays: number;
}

/** AMD-INS-01: {coverAmountMinor, premiumMinor, category, termDays} only. */
export function parseCoverRequestBody(
  body: unknown,
): CoverRequestDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 4) return null;
  const { coverAmountMinor, premiumMinor, category, termDays } = body;
  if (typeof coverAmountMinor !== "number"
      || !Number.isSafeInteger(coverAmountMinor)
      || coverAmountMinor < 1
      || coverAmountMinor > INSURANCE_MAX_COVER_MINOR) {
    return null;
  }
  if (typeof premiumMinor !== "number"
      || !Number.isSafeInteger(premiumMinor)
      || premiumMinor < 1
      || premiumMinor >= coverAmountMinor) {
    return null;
  }
  if (typeof category !== "string"
      || !(INSURANCE_CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (typeof termDays !== "number"
      || !Number.isSafeInteger(termDays)
      || termDays < INSURANCE_MIN_TERM_DAYS
      || termDays > INSURANCE_MAX_TERM_DAYS) {
    return null;
  }
  return {
    coverAmountMinor,
    premiumMinor,
    category: category as InsuranceCategory,
    termDays,
  };
}

const ISO_DATE = /^\d{4}-\d{2}-\d{2}$/;

/**
 * AMD-INS-03: {reasonCode, occurredOn} only — occurredOn is an ISO
 * calendar date; the definer rejects a future date or one before the
 * policy was underwritten.
 */
export function parseClaimBody(
  body: unknown,
): { reasonCode: InsuranceReasonCode; occurredOn: string } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 2) return null;
  const { reasonCode, occurredOn } = body;
  if (typeof reasonCode !== "string"
      || !(INSURANCE_REASON_CODES as readonly string[]).includes(reasonCode)) {
    return null;
  }
  if (typeof occurredOn !== "string" || !ISO_DATE.test(occurredOn)) {
    return null;
  }
  return {
    reasonCode: reasonCode as InsuranceReasonCode,
    occurredOn,
  };
}

/** AMD-INS-04: {decision} only — moderation's resolution. */
export function parseInsuranceResolutionBody(
  body: unknown,
): { decision: "payout" | "uphold" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "payout" && body.decision !== "uphold") return null;
  return { decision: body.decision };
}
