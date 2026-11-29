/**
 * Investments (SRS Addendum 001 — AMD-INV-01..06): client contract.
 *
 * A verified ADULT member who has explicitly switched the vertical ON
 * — investments is the first default-OFF vertical — picks a product
 * from the platform's governed catalogue and subscribes from the
 * wallet. The amount moves into an AMD-PAY-12 hold at subscription
 * time; the settlement sweep confirms the subscription, pins the
 * payout (principal plus the DECLARED per-term yield) and the
 * maturity date, and moves the value member -> product wallet inside
 * the settlement gate. At maturity the sweep pays the pinned payout
 * back with a receipt; a position whose product wallet cannot cover
 * the payout STAYS ACTIVE until a top-up — no partial payouts. A
 * product that goes inactive before confirmation and a position the
 * sweep cannot confirm inside 24 hours both fail with a full refund;
 * the investor cancels while held; moderation reverses a paid
 * position deterministically. The catalogue marks investments
 * requires_kyc AND requires_adult with default_enabled false: the
 * gate enforces the member's own choice and the subscribe definer
 * re-proves KYC, age and the opt-in at use. Yields are DECLARED,
 * never guaranteed.
 *
 * The constants and transition tables mirror
 * services/edge/src/investments.ts, which mirrors
 * db/migrations/0049_investments.sql; the client test cross-pins all
 * three. The client never decides a transition or an eligibility
 * outcome — it mirrors them so a card can explain its own state; the
 * definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/**
 * AMD-INV-02: every legal transition — byte-identical to the guard
 * transition table in the migration.
 */
export const INVEST_POSITION_TRANSITIONS: ReadonlyArray<
  readonly [InvestPositionState, InvestPositionState]
> = [
  ["held", "active"],
  ["held", "failed"],
  ["held", "cancelled"],
  ["active", "paid"],
  ["paid", "reversed"],
];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of a product catalogue row (GET /v1/investments/products). */
export interface InvestmentProductWire {
  slug: string;
  label: string;
  category: InvestProductCategory;
  risk: InvestRiskLevel;
  termDays: number;
  yieldBps: number;
  minMinor: number;
  maxMinor: number;
}

/** The wire shape of one investment position. */
export interface InvestmentPositionWire {
  positionId: string;
  investor: string;
  productSlug: string;
  productLabel: string;
  category: InvestProductCategory;
  risk: InvestRiskLevel;
  termDays: number;
  yieldBps: number;
  amountMinor: number;
  payoutMinor: number | null;
  currency: string;
  state: InvestPositionState;
  receiptRef: string | null;
  failureReason: InvestFailureReason | null;
  createdAt: string;
  activeAt: string | null;
  maturityAt: string | null;
  paidAt: string | null;
  failedAt: string | null;
  cancelledAt: string | null;
  reversedAt: string | null;
}

/**
 * The wire shape of one investment-log entry. `entryId` is a bigserial
 * — it crosses the wire as a string (node-pg int8).
 */
export interface InvestmentLogWire {
  entryId: string;
  positionId: string;
  actor: string | null;
  fromState: string | null;
  toState: string;
  at: string;
}

const UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
const SLUG_RE = /^[a-z0-9-]{2,40}$/;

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

function isInvestCategory(value: unknown): value is InvestProductCategory {
  return typeof value === "string"
    && (INVEST_PRODUCT_CATEGORIES as readonly string[]).includes(value);
}

function isInvestRisk(value: unknown): value is InvestRiskLevel {
  return typeof value === "string"
    && (INVEST_RISK_LEVELS as readonly string[]).includes(value);
}

/** A wire product the client cannot read is dropped, never repaired. */
export function parseInvestmentProductWire(
  body: unknown,
): InvestmentProductWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 8) return null;
  const {
    slug, label, category, risk, termDays, yieldBps, minMinor, maxMinor,
  } = body;
  if (typeof slug !== "string" || !SLUG_RE.test(slug)) return null;
  if (typeof label !== "string" || label.length < 1 || label.length > 60) {
    return null;
  }
  if (!isInvestCategory(category)) return null;
  if (!isInvestRisk(risk)) return null;
  if (!isMinor(termDays) || (termDays as number) < 30
      || (termDays as number) > 365) {
    return null;
  }
  if (!isMinor(yieldBps) || (yieldBps as number) < 1
      || (yieldBps as number) > 2000) {
    return null;
  }
  if (!isMinor(minMinor) || minMinor === 0) return null;
  if (!isMinor(maxMinor) || maxMinor === 0
      || (maxMinor as number) > INVEST_MAX_AMOUNT_MINOR
      || (minMinor as number) > (maxMinor as number)) {
    return null;
  }
  return {
    slug, label, category, risk,
    termDays: termDays as number, yieldBps: yieldBps as number,
    minMinor: minMinor as number, maxMinor: maxMinor as number,
  };
}

/** A wire position the client cannot read is dropped, never repaired. */
export function parseInvestmentPositionWire(
  body: unknown,
): InvestmentPositionWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 21) return null;
  const {
    positionId, investor, productSlug, productLabel, category, risk,
    termDays, yieldBps, amountMinor, payoutMinor, currency, state,
    receiptRef, failureReason, createdAt, activeAt, maturityAt, paidAt,
    failedAt, cancelledAt, reversedAt,
  } = body;
  if (!isUuid(positionId) || !isUuid(investor)) return null;
  if (typeof productSlug !== "string" || !SLUG_RE.test(productSlug)) {
    return null;
  }
  if (typeof productLabel !== "string" || productLabel.length < 1
      || productLabel.length > 60) {
    return null;
  }
  if (!isInvestCategory(category)) return null;
  if (!isInvestRisk(risk)) return null;
  if (!isMinor(termDays) || (termDays as number) < 30
      || (termDays as number) > 365) {
    return null;
  }
  if (!isMinor(yieldBps) || (yieldBps as number) < 1
      || (yieldBps as number) > 2000) {
    return null;
  }
  if (!isMinor(amountMinor) || amountMinor === 0
      || (amountMinor as number) > INVEST_MAX_AMOUNT_MINOR) {
    return null;
  }
  if (payoutMinor !== null && (!isMinor(payoutMinor) || payoutMinor === 0)) {
    return null;
  }
  if (currency !== INVEST_CURRENCY) return null;
  if (typeof state !== "string"
      || !(INVEST_POSITION_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (receiptRef !== null && typeof receiptRef !== "string") return null;
  if (failureReason !== null
      && (typeof failureReason !== "string"
          || !(INVEST_FAILURE_REASONS as readonly string[]).includes(
            failureReason))) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(activeAt) || !isIsoOrNull(maturityAt)
      || !isIsoOrNull(paidAt) || !isIsoOrNull(failedAt)
      || !isIsoOrNull(cancelledAt) || !isIsoOrNull(reversedAt)) {
    return null;
  }
  return {
    positionId, investor, productSlug, productLabel, category, risk,
    termDays: termDays as number, yieldBps: yieldBps as number,
    amountMinor: amountMinor as number,
    payoutMinor: payoutMinor as number | null,
    currency,
    state: state as InvestPositionState,
    receiptRef: receiptRef as string | null,
    failureReason: failureReason as InvestFailureReason | null,
    createdAt, activeAt, maturityAt, paidAt, failedAt, cancelledAt,
    reversedAt,
  };
}

/** A log entry the client cannot read is dropped, never repaired. */
export function parseInvestmentLogWire(
  body: unknown,
): InvestmentLogWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 6) return null;
  const { entryId, positionId, actor, fromState, toState, at } = body;
  if (typeof entryId !== "string" || !/^[0-9]+$/.test(entryId)) return null;
  if (!isUuid(positionId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && typeof fromState !== "string") return null;
  if (typeof toState !== "string" || toState.length < 1
      || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return {
    entryId, positionId, actor: actor as string | null, fromState,
    toState: toState as string, at,
  };
}

// ---------------------------------------------------------------------------
// Drafting — the client-known refusals
// ---------------------------------------------------------------------------

export interface SubscribeInvestmentDraft {
  productSlug: string;
  amountMinor: number;
}

export type SubscribeInvestmentRefusal =
  "invalid_product" | "invalid_amount";

/**
 * The refusals the client can know before the wire: the product must be
 * in the catalogue and the amount must sit inside the product's bounds
 * (and never above INVEST_MAX_AMOUNT_MINOR). Eligibility (KYC, age,
 * the explicit opt-in) and the hold are server-side — the definer
 * repeats every check.
 */
export function buildSubscribeDraft(
  product: InvestmentProductWire | null,
  amountMinor: number,
): { ok: true; draft: SubscribeInvestmentDraft }
 | { ok: false; refusal: SubscribeInvestmentRefusal } {
  if (product === null) return { ok: false, refusal: "invalid_product" };
  if (!Number.isSafeInteger(amountMinor) || amountMinor < product.minMinor
      || amountMinor > product.maxMinor
      || amountMinor > INVEST_MAX_AMOUNT_MINOR) {
    return { ok: false, refusal: "invalid_amount" };
  }
  return {
    ok: true,
    draft: { productSlug: product.slug, amountMinor },
  };
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/**
 * AMD-INV-02: the payout the sweep pins at activation — principal plus
 * the DECLARED per-term yield, floored to the minor unit. Mirrors the
 * migration's (amount * yield_bps) / 10000 integer arithmetic.
 */
export function projectPayout(amountMinor: number, yieldBps: number): number {
  return amountMinor + Math.floor((amountMinor * yieldBps) / 10_000);
}

/** Deterministic NGN formatting: ₦2,500.00 — no locale APIs. */
export function formatInvestAmount(
  amountMinor: number,
  currency: string = INVEST_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short display label for a product category. */
export function investCategoryLabel(category: InvestProductCategory): string {
  switch (category) {
    case "money-market": return "Money market";
    case "fixed-income": return "Fixed income";
    case "agri": return "Agri";
    case "real-estate": return "Real estate";
  }
}

/** Short display label for a declared risk level. */
export function investRiskLabel(risk: InvestRiskLevel): string {
  switch (risk) {
    case "low": return "Low risk";
    case "moderate": return "Moderate risk";
    case "high": return "High risk";
  }
}

/** Short state badge for a position card. */
export function investPositionBadge(state: InvestPositionState): string {
  switch (state) {
    case "held": return "Held — confirming the subscription";
    case "active": return "Active — locked to maturity";
    case "paid": return "Paid out — receipt ready";
    case "failed": return "Failed — refunded";
    case "cancelled": return "Cancelled — refunded";
    case "reversed": return "Reversed — returned";
  }
}

/** Short label for a governed failure reason. */
export function investFailureLabel(reason: InvestFailureReason): string {
  switch (reason) {
    case "product_inactive": return "The product is unavailable";
    case "confirmation_timeout": return "Confirmation took too long";
  }
}

/** The cancel action exists only for the investor while held. */
export function canCancelInvestment(
  position: Pick<InvestmentPositionWire, "state" | "investor">,
  viewerId: string,
): boolean {
  return position.state === "held" && position.investor === viewerId;
}

/**
 * The render model for a position card: the structured rows a surface
 * shows, in order. The payout row appears once pinned (activation);
 * the receipt row appears only once paid.
 */
export function investItems(
  position: Pick<
    InvestmentPositionWire,
    "state" | "productLabel" | "category" | "risk" | "amountMinor"
    | "payoutMinor" | "receiptRef" | "failureReason"
  >,
): Array<{ label: string; value: string }> {
  const items = [
    { label: "Product", value: position.productLabel },
    { label: "Category", value: investCategoryLabel(position.category) },
    { label: "Risk", value: investRiskLabel(position.risk) },
    { label: "Amount", value: formatInvestAmount(position.amountMinor) },
    { label: "State", value: investPositionBadge(position.state) },
  ];
  if (position.payoutMinor !== null) {
    items.push({
      label: "Payout",
      value: formatInvestAmount(position.payoutMinor),
    });
  }
  if (position.state === "paid" && position.receiptRef !== null) {
    items.push({ label: "Receipt", value: position.receiptRef });
  }
  if (position.state === "failed" && position.failureReason !== null) {
    items.push({
      label: "Reason",
      value: investFailureLabel(position.failureReason),
    });
  }
  return items;
}
