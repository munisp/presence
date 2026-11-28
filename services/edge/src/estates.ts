/**
 * Estate and compound management (SRS Addendum 001 — AMD-EST-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0043_estates.sql
 * by tests/test_batch73.py — a change here without a matching migration
 * change fails the suite.
 *
 * An estate is a resident community run by a manager: dues, visitor
 * passes, facility bookings and notices share one roster. Names, unit
 * labels, visitor labels, facility names and notice bodies are bounded
 * plain text — rendered as text only, never markup. Value moves
 * exclusively through the AMD-PAY-12 hold and the AMD-PAY-11 ledger
 * inside the AMD-PAY-15 settlement gate — no new value machinery.
 */

/** AMD-EST-02: a due amount rides the AMD-PAY-05 ceiling. */
export const ESTATE_MAX_DUE_MINOR = 5_000_000;
/** AMD-EST-03: a visitor pass lives at most 72 hours. */
export const ESTATE_PASS_MAX_WINDOW_SECONDS = 259_200;
/** AMD-EST-03: the pass code is 8 chars from an unambiguous alphabet. */
export const ESTATE_PASS_CODE_LENGTH = 8;
/** AMD-EST-04: bookings open at most 30 days out. */
export const ESTATE_MAX_BOOKING_DAYS_AHEAD = 30;
/** AMD-EST-04: a facility admits 1..500 bookings per day. */
export const ESTATE_MAX_FACILITY_CAPACITY = 500;
/** AMD-EST-01/03/04/05: bounded plain-text field lengths. */
export const ESTATE_NAME_MAX_LENGTH = 120;
export const ESTATE_UNIT_LABEL_MAX_LENGTH = 64;
export const ESTATE_VISITOR_LABEL_MAX_LENGTH = 120;
export const ESTATE_FACILITY_NAME_MAX_LENGTH = 120;
export const ESTATE_NOTICE_BODY_MAX_LENGTH = 2000;
export const ESTATE_DUE_LABEL_MAX_LENGTH = 32;
/** AMD-EST-02: NGN is the launch currency (AMD-PAY-10). */
export const ESTATE_CURRENCY = "NGN";

/** AMD-EST-01: the estate state machine (one-way). */
export const ESTATE_STATES = ["open", "closed"] as const;
export type EstateState = (typeof ESTATE_STATES)[number];

/** AMD-EST-01: the membership state machine. */
export const ESTATE_MEMBER_STATES = ["active", "removed"] as const;
export type EstateMemberState = (typeof ESTATE_MEMBER_STATES)[number];

/** AMD-EST-02: the due payment state machine. */
export const ESTATE_PAYMENT_STATES = [
  "held", "settled", "refunded", "disputed",
] as const;
export type EstatePaymentState = (typeof ESTATE_PAYMENT_STATES)[number];

/** AMD-EST-03: the pass state machine. */
export const ESTATE_PASS_STATES = [
  "active", "used", "revoked", "expired",
] as const;
export type EstatePassState = (typeof ESTATE_PASS_STATES)[number];

/** AMD-EST-04: the booking state machine. */
export const ESTATE_BOOKING_STATES = [
  "booked", "cancelled", "completed",
] as const;
export type EstateBookingState = (typeof ESTATE_BOOKING_STATES)[number];

const DATE_RE = /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/;
const ISO_RE = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T/;
const PASS_CODE_RE = /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{8}$/;

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

function isBoundedText(value: unknown, max: number): value is string {
  return typeof value === "string" && value.length >= 1
    && value.length <= max;
}

export interface EstateDraft {
  name: string;
}

/** AMD-EST-01: {name} only — bounded plain text. */
export function parseEstateCreateBody(body: unknown): EstateDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (!isBoundedText(body.name, ESTATE_NAME_MAX_LENGTH)) return null;
  return { name: body.name };
}

/** AMD-EST-01: {unitLabel} only — null is not accepted over the wire. */
export function parseEstateJoinBody(
  body: unknown,
): { unitLabel: string } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (!isBoundedText(body.unitLabel, ESTATE_UNIT_LABEL_MAX_LENGTH)) {
    return null;
  }
  return { unitLabel: body.unitLabel };
}

export interface EstateDuePeriodDraft {
  label: string;
  amountMinor: number;
}

/** AMD-EST-02: {label, amountMinor} only. */
export function parseEstateDuePeriodBody(
  body: unknown,
): EstateDuePeriodDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 2) return null;
  const { label, amountMinor } = body;
  if (!isBoundedText(label, ESTATE_DUE_LABEL_MAX_LENGTH)) return null;
  if (typeof amountMinor !== "number"
      || !Number.isSafeInteger(amountMinor)
      || amountMinor <= 0
      || amountMinor > ESTATE_MAX_DUE_MINOR) {
    return null;
  }
  return { label, amountMinor };
}

/** AMD-EST-02: {decision} only — the manager's resolution. */
export function parseEstateDueResolutionBody(
  body: unknown,
): { decision: "refund" | "release" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "refund" && body.decision !== "release") return null;
  return { decision: body.decision };
}

export interface EstatePassDraft {
  visitorLabel: string;
  validFrom: string;
  validTo: string;
}

/** AMD-EST-03: {visitorLabel, validFrom, validTo} only — ISO instants. */
export function parseEstatePassCreateBody(
  body: unknown,
): EstatePassDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 3) return null;
  const { visitorLabel, validFrom, validTo } = body;
  if (!isBoundedText(visitorLabel, ESTATE_VISITOR_LABEL_MAX_LENGTH)) {
    return null;
  }
  if (typeof validFrom !== "string" || !ISO_RE.test(validFrom)
      || typeof validTo !== "string" || !ISO_RE.test(validTo)) {
    return null;
  }
  const from = Date.parse(validFrom);
  const to = Date.parse(validTo);
  if (!Number.isFinite(from) || !Number.isFinite(to)
      || to <= from
      || to > from + ESTATE_PASS_MAX_WINDOW_SECONDS * 1000) {
    return null;
  }
  return { visitorLabel, validFrom, validTo };
}

/** AMD-EST-03: {code} only — the 8-character gate code. */
export function parseEstatePassValidateBody(
  body: unknown,
): { code: string } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (typeof body.code !== "string" || !PASS_CODE_RE.test(body.code)) {
    return null;
  }
  return { code: body.code };
}

export interface EstateFacilityDraft {
  name: string;
  capacity: number;
}

/** AMD-EST-04: {name, capacity} only. */
export function parseEstateFacilityCreateBody(
  body: unknown,
): EstateFacilityDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 2) return null;
  const { name, capacity } = body;
  if (!isBoundedText(name, ESTATE_FACILITY_NAME_MAX_LENGTH)) return null;
  if (typeof capacity !== "number" || !Number.isSafeInteger(capacity)
      || capacity < 1 || capacity > ESTATE_MAX_FACILITY_CAPACITY) {
    return null;
  }
  return { name, capacity };
}

/** AMD-EST-04: {slotDate} only — a YYYY-MM-DD day. */
export function parseEstateBookingBody(
  body: unknown,
): { slotDate: string } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (typeof body.slotDate !== "string" || !DATE_RE.test(body.slotDate)) {
    return null;
  }
  return { slotDate: body.slotDate };
}

/** AMD-EST-05: {body} only — bounded plain text. */
export function parseEstateNoticeBody(
  body: unknown,
): { body: string } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (!isBoundedText(body.body, ESTATE_NOTICE_BODY_MAX_LENGTH)) return null;
  return { body: body.body };
}
