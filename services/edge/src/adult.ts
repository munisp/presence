/**
 * Adult (SRS Addendum 001 — AMD-ADT-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0052_adult.sql
 * by tests/test_batch82.py — a change here without a matching migration
 * change fails the suite.
 *
 * Dating-adjacent adult services — the LAST of the twelve expansion
 * verticals, the second default-OFF opt-in after investments, and the
 * strictest surface on the platform. A verified adult member who has
 * explicitly enabled the vertical lists as a provider — a governed
 * category, a rate and a slot length, and NO free text of any kind —
 * another verified, opted-in adult member books a slot: the FULL rate
 * moves into an AMD-INN-03 single-milestone escrow inside the booking
 * call (the escrow IS the session), the provider confirms the booking,
 * and the client completes it after the session; the single release
 * completes the escrow and the session together. A dispute freezes the
 * escrow for platform moderation — the AMD-ESC-01 four-eyes gate
 * applies unchanged above the pinned threshold — and the lifecycle
 * clocks decline a ghosted booking whose slot has passed and escalate
 * a confirmed session with no completion 72 hours past its slot. The
 * surface is privacy-hardened by schema (AMD-VXT-03 carried one step
 * further than health): no headline, no description, no notes — the
 * only content of a booking is a timestamp, and nothing here feeds
 * matching, discovery or the interest graph. The catalogue row marks
 * adult requires_kyc AND requires_adult with default_enabled false:
 * the definers re-prove KYC, age AND the explicit opt-in on BOTH
 * sides at booking, the directory itself is RLS-invisible to
 * non-opted-in members, and value moves exclusively through the
 * AMD-INN-03 escrow and the AMD-PAY-11 ledger — no new value
 * machinery.
 */

/** AMD-ADT-01: a rate is bounded — a session, not a retainer. */
export const PROVIDER_MAX_RATE_MINOR = 2_000_000;
/** AMD-ADT-01: a slot runs 30..240 minutes. */
export const SLOT_MIN_MINUTES = 30;
export const SLOT_MAX_MINUTES = 240;
/** AMD-ADT-02: a slot books at least one hour ahead. */
export const BOOKING_MIN_LEAD_SECONDS = 3_600;
/** AMD-ADT-02: a slot books at most thirty days out. */
export const BOOKING_MAX_LEAD_SECONDS = 2_592_000;
/** AMD-ADT-05: a confirmed session escalates 72 h past its slot. */
export const SESSION_STALE_SECONDS = 259_200;
/** AMD-ADT-01: NGN is the launch currency (AMD-PAY-10). */
export const PROVIDER_CURRENCY = "NGN";

/** AMD-ADT-01: the governed category vocabulary. */
export const CATEGORIES = [
  "companionship", "massage_wellness", "entertainment", "other",
] as const;
export type Category = (typeof CATEGORIES)[number];

/** AMD-ADT-01: the provider state machine. */
export const PROVIDER_STATES = ["active", "inactive"] as const;
export type ProviderState = (typeof PROVIDER_STATES)[number];

/** AMD-ADT-02: the session state machine. */
export const SESSION_STATES = [
  "requested", "confirmed", "completed", "declined", "cancelled",
  "disputed",
] as const;
export type SessionState = (typeof SESSION_STATES)[number];

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface CreateProviderDraft {
  category: Category;
  rateMinor: number;
  slotMinutes: number;
}

/**
 * AMD-ADT-01: {category, rateMinor, slotMinutes} only — there is NO
 * free text on the entire adult surface; the definer re-checks every
 * bound.
 */
export function parseCreateProviderBody(
  body: unknown,
): CreateProviderDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 3) return null;
  const { category, rateMinor, slotMinutes } = body;
  if (typeof category !== "string"
      || !(CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (typeof rateMinor !== "number"
      || !Number.isSafeInteger(rateMinor)
      || rateMinor < 1
      || rateMinor > PROVIDER_MAX_RATE_MINOR) {
    return null;
  }
  if (typeof slotMinutes !== "number"
      || !Number.isSafeInteger(slotMinutes)
      || slotMinutes < SLOT_MIN_MINUTES
      || slotMinutes > SLOT_MAX_MINUTES) {
    return null;
  }
  return {
    category: category as Category,
    rateMinor,
    slotMinutes,
  };
}

/**
 * AMD-ADT-02: {slotStart} only — the booking carries NO free text; a
 * timestamp is the whole request (AMD-VXT-03). The definer re-checks
 * the booking window.
 */
export function parseBookSessionBody(
  body: unknown,
): { slotStart: string } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  const { slotStart } = body;
  if (typeof slotStart !== "string" || slotStart.length < 1
      || slotStart.length > 40 || Number.isNaN(Date.parse(slotStart))) {
    return null;
  }
  return { slotStart };
}

/** AMD-ADT-04: {decision} only — moderation's resolution. */
export function parseSessionResolutionBody(
  body: unknown,
): { decision: "refund" | "release" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "refund" && body.decision !== "release") return null;
  return { decision: body.decision };
}
