/**
 * Investments (SRS Addendum 001 — AMD-INV-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0049_investments.sql
 * by tests/test_batch79.py — a change here without a matching migration
 * change fails the suite.
 *
 * A verified ADULT member who has explicitly switched the vertical ON —
 * investments is the first default-OFF vertical (AMD-VERT-04) — picks a
 * product from the platform's governed catalogue and subscribes from
 * the wallet. The amount moves into an AMD-PAY-12 hold at subscription
 * time; the settlement sweep confirms the subscription, pins the
 * payout (principal plus the DECLARED per-term yield, floored to the
 * minor unit) and the maturity date, and moves the value member ->
 * product wallet inside the AMD-PAY-15 settlement gate. At maturity
 * the sweep pays the pinned payout back with a receipt; a position
 * whose product wallet cannot cover the payout STAYS ACTIVE until a
 * top-up — there are NO partial payouts. A product that goes inactive
 * before confirmation and a position the sweep cannot confirm inside
 * 24 hours both fail with a full refund; the investor cancels while
 * held; moderation reverses a paid position deterministically. The
 * catalogue row marks investments requires_kyc AND requires_adult
 * with default_enabled false: the subscribe definer re-proves all
 * three standings at use — KYC, age and the opt-in — and value moves
 * exclusively through the hold and the AMD-PAY-11 ledger — no new
 * value machinery. Yields are DECLARED, never guaranteed.
 */

/** AMD-INV-02: a subscription never exceeds the per-product ceiling. */
export const INVEST_MAX_AMOUNT_MINOR = 10_000_000;
/** AMD-INV-06: a held position the sweep cannot confirm inside 24
 * hours fails 'confirmation_timeout' with a full refund. */
export const INVEST_CONFIRMATION_TIMEOUT_HOURS = 24;
/** AMD-INV-02: NGN is the launch currency (AMD-PAY-10). */
export const INVEST_CURRENCY = "NGN";

/** AMD-INV-01: the product categories. */
export const INVEST_PRODUCT_CATEGORIES = [
  "money-market", "fixed-income", "agri", "real-estate",
] as const;
export type InvestProductCategory = (typeof INVEST_PRODUCT_CATEGORIES)[number];

/** AMD-INV-01: the declared risk levels. */
export const INVEST_RISK_LEVELS = [
  "low", "moderate", "high",
] as const;
export type InvestRiskLevel = (typeof INVEST_RISK_LEVELS)[number];

/** AMD-INV-02: the position state machine. */
export const INVEST_POSITION_STATES = [
  "held", "active", "paid", "failed", "cancelled", "reversed",
] as const;
export type InvestPositionState = (typeof INVEST_POSITION_STATES)[number];

/** AMD-INV-06: the governed failure vocabulary. */
export const INVEST_FAILURE_REASONS = [
  "product_inactive", "confirmation_timeout",
] as const;
export type InvestFailureReason = (typeof INVEST_FAILURE_REASONS)[number];

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface SubscribeInvestmentDraft {
  productSlug: string;
  amountMinor: number;
}

/**
 * AMD-INV-03: {productSlug, amountMinor} only — the definer re-checks
 * the amount against the product's bounds and re-proves KYC, age and
 * the explicit opt-in.
 */
export function parseSubscribeBody(
  body: unknown,
): SubscribeInvestmentDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 2) return null;
  const { productSlug, amountMinor } = body;
  if (typeof productSlug !== "string"
      || !/^[a-z0-9-]{2,40}$/.test(productSlug)) {
    return null;
  }
  if (typeof amountMinor !== "number"
      || !Number.isSafeInteger(amountMinor)
      || amountMinor < 1
      || amountMinor > INVEST_MAX_AMOUNT_MINOR) {
    return null;
  }
  return { productSlug, amountMinor };
}
