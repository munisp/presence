/**
 * Member-to-member lending (SRS Addendum 001 — AMD-LND-01..06):
 * client contract.
 *
 * A borrower posts a loan request — principal, interest and a term —
 * any verified adult member funds it atomically, the borrower repays
 * principal + interest in one shot, the lender confirms, and platform
 * moderation resolves disputes deterministically. The catalogue marks
 * lending requires_kyc + requires_adult: the gate enforces the
 * member's own choice and the definers re-prove both standings at use.
 *
 * The constants and transition tables mirror services/edge/src/lending.ts,
 * which mirrors db/migrations/0044_lending.sql; the client test
 * cross-pins all three. The client never decides a transition or an
 * eligibility outcome — it mirrors them so a card can explain its own
 * state; the definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/**
 * AMD-LND-01/02: every legal transition — byte-identical to the guard
 * transition tables in the migration.
 */
export const LENDING_LOAN_TRANSITIONS: ReadonlyArray<
  readonly [LendingLoanState, LendingLoanState]
> = [
  ["open", "active"],
  ["open", "expired"],
  ["open", "cancelled"],
  ["active", "repaid"],
  ["active", "defaulted"],
  ["active", "forgiven"],
  ["defaulted", "forgiven"],
];

export const LENDING_REPAYMENT_TRANSITIONS: ReadonlyArray<
  readonly [LendingRepaymentState, LendingRepaymentState]
> = [
  ["held", "settled"],
  ["held", "refunded"],
  ["held", "disputed"],
  ["disputed", "settled"],
  ["disputed", "refunded"],
];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of a loan row (GET /v1/lending/...). */
export interface LendingLoanWire {
  loanId: string;
  borrower: string;
  lender: string | null;
  principalMinor: number;
  interestBps: number;
  termDays: number;
  currency: string;
  state: LendingLoanState;
  createdAt: string;
  fundedAt: string | null;
  dueAt: string | null;
  repaidAt: string | null;
  defaultedAt: string | null;
  forgivenAt: string | null;
  expiredAt: string | null;
  cancelledAt: string | null;
}

/** The wire shape of one repayment. */
export interface LendingRepaymentWire {
  repaymentId: string;
  loanId: string;
  holdId: string;
  amountMinor: number;
  state: LendingRepaymentState;
  createdAt: string;
  settledAt: string | null;
  disputedAt: string | null;
}

/**
 * The wire shape of one loan event. `eventId` is a bigserial — it
 * crosses the wire as a string (node-pg int8). `toState` is a loan
 * state or one of the row-level markers (repayment_held,
 * repayment_disputed, repayment_refunded).
 */
export interface LendingEventWire {
  eventId: string;
  actor: string | null;
  fromState: string | null;
  toState: string;
  at: string;
}

const UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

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

/** A wire loan the client cannot read is dropped, never repaired. */
export function parseLendingLoanWire(body: unknown): LendingLoanWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 16) return null;
  const {
    loanId, borrower, lender, principalMinor, interestBps, termDays,
    currency, state, createdAt, fundedAt, dueAt, repaidAt, defaultedAt,
    forgivenAt, expiredAt, cancelledAt,
  } = body;
  if (!isUuid(loanId) || !isUuid(borrower)) return null;
  if (lender !== null && !isUuid(lender)) return null;
  if (!isMinor(principalMinor) || principalMinor === 0
      || (principalMinor as number) > LENDING_MAX_PRINCIPAL_MINOR) {
    return null;
  }
  if (typeof interestBps !== "number" || !Number.isSafeInteger(interestBps)
      || interestBps < 0 || interestBps > LENDING_MAX_INTEREST_BPS) {
    return null;
  }
  if (typeof termDays !== "number" || !Number.isSafeInteger(termDays)
      || termDays < LENDING_MIN_TERM_DAYS
      || termDays > LENDING_MAX_TERM_DAYS) {
    return null;
  }
  if (currency !== LENDING_CURRENCY) return null;
  if (typeof state !== "string"
      || !(LENDING_LOAN_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(fundedAt) || !isIsoOrNull(dueAt)
      || !isIsoOrNull(repaidAt) || !isIsoOrNull(defaultedAt)
      || !isIsoOrNull(forgivenAt) || !isIsoOrNull(expiredAt)
      || !isIsoOrNull(cancelledAt)) {
    return null;
  }
  return {
    loanId, borrower, lender: lender as string | null,
    principalMinor: principalMinor as number,
    interestBps: interestBps as number, termDays: termDays as number,
    currency, state: state as LendingLoanState, createdAt,
    fundedAt, dueAt, repaidAt, defaultedAt, forgivenAt, expiredAt,
    cancelledAt,
  };
}

/** A wire repayment the client cannot read is dropped, never repaired. */
export function parseLendingRepaymentWire(
  body: unknown,
): LendingRepaymentWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 8) return null;
  const {
    repaymentId, loanId, holdId, amountMinor, state, createdAt,
    settledAt, disputedAt,
  } = body;
  if (!isUuid(repaymentId) || !isUuid(loanId) || !isUuid(holdId)) {
    return null;
  }
  if (!isMinor(amountMinor) || amountMinor === 0) return null;
  if (typeof state !== "string"
      || !(LENDING_REPAYMENT_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(settledAt) || !isIsoOrNull(disputedAt)) return null;
  return {
    repaymentId, loanId, holdId, amountMinor: amountMinor as number,
    state: state as LendingRepaymentState, createdAt, settledAt,
    disputedAt,
  };
}

/** An event wire the client cannot read is dropped, never repaired. */
export function parseLendingEventWire(body: unknown): LendingEventWire | null {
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

export interface LoanRequestDraft {
  principalMinor: number;
  interestBps: number;
  termDays: number;
}

export type LoanRequestRefusal =
  "invalid_principal" | "invalid_interest" | "invalid_term";

/**
 * The refusals the client can know before the wire: the bounds of
 * AMD-LND-01. Eligibility (KYC + adult) and funding standing are
 * server-side.
 */
export function buildLoanRequestDraft(
  principalMinor: number,
  interestBps: number,
  termDays: number,
): { ok: true; draft: LoanRequestDraft } | { ok: false; refusal: LoanRequestRefusal } {
  if (!Number.isSafeInteger(principalMinor) || principalMinor < 1
      || principalMinor > LENDING_MAX_PRINCIPAL_MINOR) {
    return { ok: false, refusal: "invalid_principal" };
  }
  if (!Number.isSafeInteger(interestBps) || interestBps < 0
      || interestBps > LENDING_MAX_INTEREST_BPS) {
    return { ok: false, refusal: "invalid_interest" };
  }
  if (!Number.isSafeInteger(termDays) || termDays < LENDING_MIN_TERM_DAYS
      || termDays > LENDING_MAX_TERM_DAYS) {
    return { ok: false, refusal: "invalid_term" };
  }
  return { ok: true, draft: { principalMinor, interestBps, termDays } };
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

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦50,000.00 — no locale APIs. */
export function formatLendingAmount(
  amountMinor: number,
  currency: string = LENDING_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Deterministic interest display: 1000 bps -> "10%", 250 bps -> "2.5%". */
export function lendingInterestLabel(interestBps: number): string {
  const pct = interestBps / 100;
  const text = Number.isInteger(pct) ? String(pct) : pct.toFixed(2).replace(/0+$/, "").replace(/\.$/, "");
  return `${text}%`;
}

/** Short state badge for a loan card. */
export function lendingLoanBadge(state: LendingLoanState): string {
  switch (state) {
    case "open": return "Open — awaiting a lender";
    case "active": return "Active — repayment due";
    case "repaid": return "Repaid";
    case "defaulted": return "Defaulted";
    case "forgiven": return "Forgiven";
    case "expired": return "Expired — unfunded";
    case "cancelled": return "Cancelled";
  }
}

/** Short state badge for a repayment row. */
export function lendingRepaymentBadge(state: LendingRepaymentState): string {
  switch (state) {
    case "held": return "Repaid — held";
    case "settled": return "Settled";
    case "refunded": return "Refunded";
    case "disputed": return "In dispute";
  }
}

/**
 * The schedule label for an active loan: whole days until due, or the
 * grace days left once past due (AMD-LND-05). Deterministic — the
 * caller passes now.
 */
export function lendingScheduleLabel(
  state: LendingLoanState,
  dueAt: string | null,
  nowMs: number,
): string | null {
  if (state !== "active" || dueAt === null) return null;
  const due = Date.parse(dueAt);
  if (!Number.isFinite(due)) return null;
  const dayMs = 86_400_000;
  if (nowMs <= due) {
    const days = Math.ceil((due - nowMs) / dayMs);
    return `Due in ${days} day${days === 1 ? "" : "s"}`;
  }
  const graceEnd = due + LENDING_GRACE_DAYS * dayMs;
  if (nowMs <= graceEnd) {
    const days = Math.ceil((graceEnd - nowMs) / dayMs);
    return `Grace — ${days} day${days === 1 ? "" : "s"} left`;
  }
  return "Past grace — defaults on the next sweep";
}

/** The live repayment of a loan (held or disputed), when one exists. */
export function liveLendingRepayment(
  repayments: ReadonlyArray<Pick<LendingRepaymentWire, "state">>,
): boolean {
  return repayments.some((r) => r.state === "held" || r.state === "disputed");
}

/** The viewer's role on a loan, or null when they are outside it. */
export function lendingRole(
  loan: Pick<LendingLoanWire, "borrower" | "lender">,
  viewerId: string,
): "borrower" | "lender" | null {
  if (loan.borrower === viewerId) return "borrower";
  if (loan.lender === viewerId) return "lender";
  return null;
}

/** The fund action exists only on an open request the viewer did not post. */
export function canFundLoan(
  loan: Pick<LendingLoanWire, "state" | "borrower">,
  viewerId: string,
): boolean {
  return loan.state === "open" && loan.borrower !== viewerId;
}

/** The cancel action exists only for the borrower while unfunded. */
export function canCancelLoanRequest(
  loan: Pick<LendingLoanWire, "state" | "borrower">,
  viewerId: string,
): boolean {
  return loan.state === "open" && loan.borrower === viewerId;
}

/** The repay action exists only for the borrower of an active loan with
 * no live repayment. */
export function canRepayLoan(
  loan: Pick<LendingLoanWire, "state" | "borrower">,
  hasLiveRepayment: boolean,
  viewerId: string,
): boolean {
  return loan.state === "active" && loan.borrower === viewerId
    && !hasLiveRepayment;
}

/** The confirm action exists only for the lender over a held repayment. */
export function canConfirmRepayment(
  loan: Pick<LendingLoanWire, "state" | "lender">,
  repayment: Pick<LendingRepaymentWire, "state"> | null,
  viewerId: string,
): boolean {
  return loan.state === "active" && loan.lender === viewerId
    && repayment !== null && repayment.state === "held";
}

/** The dispute action exists only for the borrower over a held repayment. */
export function canDisputeRepayment(
  loan: Pick<LendingLoanWire, "state" | "borrower">,
  repayment: Pick<LendingRepaymentWire, "state"> | null,
  viewerId: string,
): boolean {
  return loan.state === "active" && loan.borrower === viewerId
    && repayment !== null && repayment.state === "held";
}

/** The forgive action exists only for the lender of an active or
 * defaulted loan with no live repayment. */
export function canForgiveLoan(
  loan: Pick<LendingLoanWire, "state" | "lender">,
  hasLiveRepayment: boolean,
  viewerId: string,
): boolean {
  return (loan.state === "active" || loan.state === "defaulted")
    && loan.lender === viewerId && !hasLiveRepayment;
}

/**
 * The render model for a loan card: the structured rows a surface
 * shows, in order.
 */
export function lendingItems(
  loan: Pick<LendingLoanWire, "state" | "principalMinor" | "interestBps" | "termDays">,
): Array<{ label: string; value: string }> {
  return [
    { label: "Principal", value: formatLendingAmount(loan.principalMinor) },
    { label: "Interest", value: lendingInterestLabel(loan.interestBps) },
    {
      label: "Repays",
      value: formatLendingAmount(
        lendingRepaymentMinor(loan.principalMinor, loan.interestBps),
      ),
    },
    { label: "Term", value: `${loan.termDays} days` },
    { label: "State", value: lendingLoanBadge(loan.state) },
  ];
}
