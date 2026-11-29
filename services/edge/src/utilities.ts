/**
 * Bills and utilities (SRS Addendum 001 — AMD-BIL-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0048_utilities.sql
 * by tests/test_batch78.py — a change here without a matching migration
 * change fails the suite.
 *
 * A verified member picks a biller from the platform's governed
 * directory — power, water, data or TV — enters the biller's account
 * reference (machine-checked against the biller's own format at pay
 * time and re-checked at settle time), and pays from the wallet. The
 * amount moves into an AMD-PAY-12 hold at payment time; the settlement
 * sweep confirms the bill with a receipt reference (plus a 20-digit
 * prepaid token for power) and moves the value member -> biller wallet
 * inside the AMD-PAY-15 settlement gate. A biller that goes inactive,
 * an account reference the biller rejects and a payment the sweep
 * cannot confirm inside 24 hours all fail with a full refund; the
 * payer cancels while pending; moderation reverses a settled payment
 * deterministically. The catalogue row marks utilities requires_kyc
 * but NOT requires_adult: the definers re-prove KYC standing at use,
 * the vertical gate enforces the member's own choice, and value moves
 * exclusively through the hold and the AMD-PAY-11 ledger — no new
 * value machinery.
 */

/** AMD-BIL-02: a bill never exceeds the per-biller ceiling. */
export const BILL_MAX_AMOUNT_MINOR = 10_000_000;
/** AMD-BIL-06: a pending payment the sweep cannot confirm inside 24
 * hours fails 'settlement_timeout' with a full refund. */
export const BILL_PENDING_TIMEOUT_HOURS = 24;
/** AMD-BIL-02: NGN is the launch currency (AMD-PAY-10). */
export const BILL_CURRENCY = "NGN";

/** AMD-BIL-01: the biller categories. */
export const BILLER_CATEGORIES = [
  "power", "water", "data", "tv",
] as const;
export type BillerCategory = (typeof BILLER_CATEGORIES)[number];

/** AMD-BIL-02: the payment state machine. */
export const BILL_PAYMENT_STATES = [
  "pending", "settled", "failed", "cancelled", "reversed",
] as const;
export type BillPaymentState = (typeof BILL_PAYMENT_STATES)[number];

/** AMD-BIL-06: the governed failure vocabulary. */
export const BILL_FAILURE_REASONS = [
  "biller_inactive", "account_ref_rejected", "settlement_timeout",
] as const;
export type BillFailureReason = (typeof BILL_FAILURE_REASONS)[number];

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface PayBillDraft {
  billerSlug: string;
  accountRef: string;
  amountMinor: number;
}

/**
 * AMD-BIL-02: {billerSlug, accountRef, amountMinor} only — the definer
 * re-checks the account reference against the biller's format and the
 * amount against the biller's bounds.
 */
export function parsePayBillBody(
  body: unknown,
): PayBillDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 3) return null;
  const { billerSlug, accountRef, amountMinor } = body;
  if (typeof billerSlug !== "string"
      || !/^[a-z0-9-]{2,40}$/.test(billerSlug)) {
    return null;
  }
  if (typeof accountRef !== "string"
      || accountRef.length < 1 || accountRef.length > 40) {
    return null;
  }
  if (typeof amountMinor !== "number"
      || !Number.isSafeInteger(amountMinor)
      || amountMinor < 1
      || amountMinor > BILL_MAX_AMOUNT_MINOR) {
    return null;
  }
  return { billerSlug, accountRef, amountMinor };
}
