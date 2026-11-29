/**
 * Bills and utilities (SRS Addendum 001 — AMD-BIL-01..06): client
 * contract.
 *
 * A verified member picks a biller from the platform's governed
 * directory — power, water, data or TV — enters the biller's account
 * reference (machine-checked against the biller's own format), and
 * pays from the wallet. The amount moves into an AMD-PAY-12 hold at
 * payment time; the settlement sweep confirms the bill with a receipt
 * reference (plus a 20-digit prepaid token for power) and moves the
 * value member -> biller wallet inside the settlement gate. A biller
 * that goes inactive, an account reference the biller rejects and a
 * payment the sweep cannot confirm inside 24 hours all fail with a
 * full refund; the payer cancels while pending; moderation reverses a
 * settled payment deterministically. The catalogue marks utilities
 * requires_kyc but NOT requires_adult: the gate enforces the member's
 * own choice and the definers re-prove KYC standing at use.
 *
 * The constants and transition tables mirror
 * services/edge/src/utilities.ts, which mirrors
 * db/migrations/0048_utilities.sql; the client test cross-pins all
 * three. The client never decides a transition or an eligibility
 * outcome — it mirrors them so a card can explain its own state; the
 * definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/**
 * AMD-BIL-02: every legal transition — byte-identical to the guard
 * transition table in the migration.
 */
export const BILL_PAYMENT_TRANSITIONS: ReadonlyArray<
  readonly [BillPaymentState, BillPaymentState]
> = [
  ["pending", "settled"],
  ["pending", "failed"],
  ["pending", "cancelled"],
  ["settled", "reversed"],
];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of a biller directory row (GET /v1/utilities/billers). */
export interface BillerWire {
  slug: string;
  label: string;
  category: BillerCategory;
  accountLabel: string;
  accountPattern: string;
  minMinor: number;
  maxMinor: number;
}

/** The wire shape of one bill payment. */
export interface BillPaymentWire {
  paymentId: string;
  payer: string;
  billerSlug: string;
  billerLabel: string;
  category: BillerCategory;
  accountRef: string;
  amountMinor: number;
  currency: string;
  state: BillPaymentState;
  receiptRef: string | null;
  receiptToken: string | null;
  failureReason: BillFailureReason | null;
  createdAt: string;
  settledAt: string | null;
  failedAt: string | null;
  cancelledAt: string | null;
  reversedAt: string | null;
}

/**
 * The wire shape of one bill-log entry. `entryId` is a bigserial — it
 * crosses the wire as a string (node-pg int8).
 */
export interface BillLogWire {
  entryId: string;
  paymentId: string;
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

function isBillerCategory(value: unknown): value is BillerCategory {
  return typeof value === "string"
    && (BILLER_CATEGORIES as readonly string[]).includes(value);
}

/** A wire biller the client cannot read is dropped, never repaired. */
export function parseBillerWire(body: unknown): BillerWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const {
    slug, label, category, accountLabel, accountPattern,
    minMinor, maxMinor,
  } = body;
  if (typeof slug !== "string" || !SLUG_RE.test(slug)) return null;
  if (typeof label !== "string" || label.length < 1 || label.length > 60) {
    return null;
  }
  if (!isBillerCategory(category)) return null;
  if (typeof accountLabel !== "string" || accountLabel.length < 1
      || accountLabel.length > 40) {
    return null;
  }
  if (typeof accountPattern !== "string" || accountPattern.length < 1
      || accountPattern.length > 120) {
    return null;
  }
  if (!isMinor(minMinor) || minMinor === 0) return null;
  if (!isMinor(maxMinor) || maxMinor === 0
      || (maxMinor as number) > BILL_MAX_AMOUNT_MINOR
      || (minMinor as number) > (maxMinor as number)) {
    return null;
  }
  return {
    slug, label, category, accountLabel, accountPattern,
    minMinor: minMinor as number, maxMinor: maxMinor as number,
  };
}

/** A wire payment the client cannot read is dropped, never repaired. */
export function parseBillPaymentWire(
  body: unknown,
): BillPaymentWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 17) return null;
  const {
    paymentId, payer, billerSlug, billerLabel, category, accountRef,
    amountMinor, currency, state, receiptRef, receiptToken,
    failureReason, createdAt, settledAt, failedAt, cancelledAt,
    reversedAt,
  } = body;
  if (!isUuid(paymentId) || !isUuid(payer)) return null;
  if (typeof billerSlug !== "string" || !SLUG_RE.test(billerSlug)) {
    return null;
  }
  if (typeof billerLabel !== "string" || billerLabel.length < 1
      || billerLabel.length > 60) {
    return null;
  }
  if (!isBillerCategory(category)) return null;
  if (typeof accountRef !== "string" || accountRef.length < 1
      || accountRef.length > 40) {
    return null;
  }
  if (!isMinor(amountMinor) || amountMinor === 0
      || (amountMinor as number) > BILL_MAX_AMOUNT_MINOR) {
    return null;
  }
  if (currency !== BILL_CURRENCY) return null;
  if (typeof state !== "string"
      || !(BILL_PAYMENT_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (receiptRef !== null && typeof receiptRef !== "string") return null;
  if (receiptToken !== null && typeof receiptToken !== "string") {
    return null;
  }
  if (failureReason !== null
      && (typeof failureReason !== "string"
          || !(BILL_FAILURE_REASONS as readonly string[]).includes(
            failureReason))) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(settledAt) || !isIsoOrNull(failedAt)
      || !isIsoOrNull(cancelledAt) || !isIsoOrNull(reversedAt)) {
    return null;
  }
  return {
    paymentId, payer, billerSlug, billerLabel, category, accountRef,
    amountMinor: amountMinor as number, currency,
    state: state as BillPaymentState,
    receiptRef: receiptRef as string | null,
    receiptToken: receiptToken as string | null,
    failureReason: failureReason as BillFailureReason | null,
    createdAt, settledAt, failedAt, cancelledAt, reversedAt,
  };
}

/** A log entry the client cannot read is dropped, never repaired. */
export function parseBillLogWire(body: unknown): BillLogWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 6) return null;
  const { entryId, paymentId, actor, fromState, toState, at } = body;
  if (typeof entryId !== "string" || !/^[0-9]+$/.test(entryId)) return null;
  if (!isUuid(paymentId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && typeof fromState !== "string") return null;
  if (typeof toState !== "string" || toState.length < 1
      || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return {
    entryId, paymentId, actor: actor as string | null, fromState,
    toState: toState as string, at,
  };
}

// ---------------------------------------------------------------------------
// Drafting — the client-known refusals
// ---------------------------------------------------------------------------

export interface PayBillDraft {
  billerSlug: string;
  accountRef: string;
  amountMinor: number;
}

export type PayBillRefusal =
  "invalid_biller" | "invalid_account_ref" | "invalid_amount";

/**
 * The refusals the client can know before the wire: the biller must be
 * in the directory, the account reference must match the biller's
 * format, and the amount must sit inside the biller's bounds (and
 * never above BILL_MAX_AMOUNT_MINOR). Eligibility (KYC) and the hold
 * are server-side — the definer repeats every check.
 */
export function buildPayBillDraft(
  biller: BillerWire | null,
  accountRef: string,
  amountMinor: number,
): { ok: true; draft: PayBillDraft } | { ok: false; refusal: PayBillRefusal } {
  if (biller === null) return { ok: false, refusal: "invalid_biller" };
  const trimmed = accountRef.trim();
  let pattern: RegExp;
  try {
    pattern = new RegExp(biller.accountPattern);
  } catch {
    return { ok: false, refusal: "invalid_biller" };
  }
  if (trimmed.length < 1 || trimmed.length > 40 || !pattern.test(trimmed)) {
    return { ok: false, refusal: "invalid_account_ref" };
  }
  if (!Number.isSafeInteger(amountMinor) || amountMinor < biller.minMinor
      || amountMinor > biller.maxMinor
      || amountMinor > BILL_MAX_AMOUNT_MINOR) {
    return { ok: false, refusal: "invalid_amount" };
  }
  return {
    ok: true,
    draft: {
      billerSlug: biller.slug,
      accountRef: trimmed,
      amountMinor,
    },
  };
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦2,500.00 — no locale APIs. */
export function formatBillAmount(
  amountMinor: number,
  currency: string = BILL_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short display label for a biller category. */
export function billerCategoryLabel(category: BillerCategory): string {
  switch (category) {
    case "power": return "Power";
    case "water": return "Water";
    case "data": return "Data";
    case "tv": return "TV";
  }
}

/** Short state badge for a payment card. */
export function billPaymentBadge(state: BillPaymentState): string {
  switch (state) {
    case "pending": return "Pending — confirming with the biller";
    case "settled": return "Paid — receipt ready";
    case "failed": return "Failed — refunded";
    case "cancelled": return "Cancelled — refunded";
    case "reversed": return "Reversed — refunded";
  }
}

/** Short label for a governed failure reason. */
export function billFailureLabel(reason: BillFailureReason): string {
  switch (reason) {
    case "biller_inactive": return "The biller is unavailable";
    case "account_ref_rejected": return "The biller rejected the account";
    case "settlement_timeout": return "Confirmation took too long";
  }
}

/**
 * The account reference on screen: masked to its last four characters.
 * The full reference leaves the client only on its own payment detail
 * and in the member's own DSAR export.
 */
export function maskAccountRef(accountRef: string): string {
  if (accountRef.length <= 4) return accountRef;
  return `••••${accountRef.slice(-4)}`;
}

/** The cancel action exists only for the payer while pending. */
export function canCancelBillPayment(
  payment: Pick<BillPaymentWire, "state" | "payer">,
  viewerId: string,
): boolean {
  return payment.state === "pending" && payment.payer === viewerId;
}

/**
 * The render model for a payment card: the structured rows a surface
 * shows, in order. The receipt row appears only once settled; a power
 * payment adds its prepaid token.
 */
export function billItems(
  payment: Pick<
    BillPaymentWire,
    "state" | "billerLabel" | "category" | "accountRef" | "amountMinor"
    | "receiptRef" | "receiptToken" | "failureReason"
  >,
): Array<{ label: string; value: string }> {
  const items = [
    { label: "Biller", value: payment.billerLabel },
    { label: "Category", value: billerCategoryLabel(payment.category) },
    { label: "Account", value: maskAccountRef(payment.accountRef) },
    { label: "Amount", value: formatBillAmount(payment.amountMinor) },
    { label: "State", value: billPaymentBadge(payment.state) },
  ];
  if (payment.state === "settled" && payment.receiptRef !== null) {
    items.push({ label: "Receipt", value: payment.receiptRef });
  }
  if (payment.state === "settled" && payment.receiptToken !== null) {
    items.push({ label: "Token", value: payment.receiptToken });
  }
  if (payment.state === "failed" && payment.failureReason !== null) {
    items.push({
      label: "Reason",
      value: billFailureLabel(payment.failureReason),
    });
  }
  return items;
}
