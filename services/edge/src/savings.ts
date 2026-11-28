/**
 * Rotating savings circles (SRS Addendum 001 — AMD-SAV-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0042_savings.sql
 * by tests/test_batch72.py — a change here without a matching migration
 * change fails the suite.
 *
 * A savings circle is a structured record and nothing else: a per-round
 * contribution, a cadence, a slot capacity, and a roster. There is no
 * name, no description, no free-text field anywhere — the wire shape has
 * no field that could carry one (FR-87/FR-96/SEC-37 unchanged). Value
 * moves exclusively through the AMD-PAY-12 hold and the AMD-PAY-11 ledger
 * inside the AMD-PAY-15 settlement gate — no new value machinery.
 */

/** AMD-SAV-01: the per-round contribution rides the AMD-PAY-05 ceiling. */
export const SAVINGS_MAX_CONTRIBUTION_MINOR = 5_000_000;
/** AMD-SAV-01: the roster holds 2..24 slots. */
export const SAVINGS_MIN_CAPACITY = 2;
export const SAVINGS_MAX_CAPACITY = 24;
/** AMD-SAV-05: an unfilled open circle auto-cancels after 168 h. */
export const SAVINGS_START_TTL_SECONDS = 604_800;
/** AMD-SAV-05: an unsettled round escalates after its cadence window. */
export const SAVINGS_WEEKLY_ROUND_SECONDS = 604_800;
export const SAVINGS_MONTHLY_ROUND_SECONDS = 2_678_400;
/** AMD-SAV-01: NGN is the launch currency (AMD-PAY-10). */
export const SAVINGS_CURRENCY = "NGN";

/** AMD-SAV-01: the two cadences, closed. */
export const SAVINGS_CADENCES = ["weekly", "monthly"] as const;
export type SavingsCadence = (typeof SAVINGS_CADENCES)[number];

/** AMD-SAV-01: the circle state machine. */
export const SAVINGS_CIRCLE_STATES = [
  "open", "active", "completed", "cancelled", "disputed",
] as const;
export type SavingsCircleState = (typeof SAVINGS_CIRCLE_STATES)[number];

const UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface SavingsCircleDraft {
  contributionMinor: number;
  cadence: SavingsCadence;
  capacity: number;
}

/** AMD-SAV-01: {contributionMinor, cadence, capacity} only. */
export function parseSavingsCreateBody(body: unknown): SavingsCircleDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 3) return null;
  const { contributionMinor, cadence, capacity } = body;
  if (typeof contributionMinor !== "number"
      || !Number.isSafeInteger(contributionMinor)
      || contributionMinor <= 0
      || contributionMinor > SAVINGS_MAX_CONTRIBUTION_MINOR) {
    return null;
  }
  if (typeof cadence !== "string"
      || !(SAVINGS_CADENCES as readonly string[]).includes(cadence)) {
    return null;
  }
  if (typeof capacity !== "number" || !Number.isSafeInteger(capacity)
      || capacity < SAVINGS_MIN_CAPACITY
      || capacity > SAVINGS_MAX_CAPACITY) {
    return null;
  }
  return {
    contributionMinor,
    cadence: cadence as SavingsCadence,
    capacity,
  };
}

/** AMD-SAV-04: {decision} only — the moderation resolution. */
export function parseSavingsResolutionBody(
  body: unknown,
): { decision: "refund" | "release" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "refund" && body.decision !== "release") return null;
  return { decision: body.decision };
}
