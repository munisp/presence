/**
 * Member-to-member lending (SRS Addendum 001 — AMD-LND-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0044_lending.sql
 * by tests/test_batch74.py — a change here without a matching migration
 * change fails the suite.
 *
 * A borrower posts a loan request — principal, term and an interest
 * rate — any verified adult member funds it atomically, the borrower
 * repays principal + interest in one shot, the lender confirms, and
 * platform moderation resolves disputes deterministically. The
 * catalogue row marks lending requires_kyc + requires_adult: the
 * vertical gate enforces the member's own choice and the definers
 * re-prove both standings at use. Value moves exclusively through the
 * AMD-PAY-12 hold and the AMD-PAY-11 ledger inside the AMD-PAY-15
 * settlement gate — no new value machinery.
 */

/** AMD-LND-01: a principal rides the AMD-PAY-05 ceiling. */
export const LENDING_MAX_PRINCIPAL_MINOR = 5_000_000;
/** AMD-LND-01: a term runs 7..365 days. */
export const LENDING_MIN_TERM_DAYS = 7;
export const LENDING_MAX_TERM_DAYS = 365;
/** AMD-LND-01: interest caps at 2000 bps (20%). */
export const LENDING_MAX_INTEREST_BPS = 2_000;
/** AMD-LND-05: an unfunded request expires at 30 days. */
export const LENDING_REQUEST_TTL_DAYS = 30;
/** AMD-LND-05: an active loan defaults past due + 7 days of grace. */
export const LENDING_GRACE_DAYS = 7;
/** AMD-LND-01: NGN is the launch currency (AMD-PAY-10). */
export const LENDING_CURRENCY = "NGN";

/** AMD-LND-01: the loan state machine. */
export const LENDING_LOAN_STATES = [
  "open", "active", "repaid", "defaulted", "forgiven",
  "expired", "cancelled",
] as const;
export type LendingLoanState = (typeof LENDING_LOAN_STATES)[number];

/** AMD-LND-02: the repayment state machine. */
export const LENDING_REPAYMENT_STATES = [
  "held", "settled", "refunded", "disputed",
] as const;
export type LendingRepaymentState =
  (typeof LENDING_REPAYMENT_STATES)[number];

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface LoanRequestDraft {
  principalMinor: number;
  interestBps: number;
  termDays: number;
}

/** AMD-LND-01: {principalMinor, interestBps, termDays} only. */
export function parseLoanRequestBody(
  body: unknown,
): LoanRequestDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 3) return null;
  const { principalMinor, interestBps, termDays } = body;
  if (typeof principalMinor !== "number"
      || !Number.isSafeInteger(principalMinor)
      || principalMinor < 1
      || principalMinor > LENDING_MAX_PRINCIPAL_MINOR) {
    return null;
  }
  if (typeof interestBps !== "number"
      || !Number.isSafeInteger(interestBps)
      || interestBps < 0
      || interestBps > LENDING_MAX_INTEREST_BPS) {
    return null;
  }
  if (typeof termDays !== "number"
      || !Number.isSafeInteger(termDays)
      || termDays < LENDING_MIN_TERM_DAYS
      || termDays > LENDING_MAX_TERM_DAYS) {
    return null;
  }
  return { principalMinor, interestBps, termDays };
}

/** AMD-LND-03: {decision} only — moderation's resolution. */
export function parseLendingResolutionBody(
  body: unknown,
): { decision: "refund" | "release" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "refund" && body.decision !== "release") return null;
  return { decision: body.decision };
}

/**
 * AMD-LND-02: the one-shot repayment amount — principal + interest with
 * truncating integer bps maths, the exact computation the definer runs,
 * so the amount displayed here IS the amount the hold moves.
 */
export function lendingRepaymentMinor(
  principalMinor: number,
  interestBps: number,
): number {
  return principalMinor
    + Math.floor((principalMinor * interestBps) / 10_000);
}
