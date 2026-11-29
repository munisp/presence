/**
 * Health (SRS Addendum 001 — AMD-HEA-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0051_health.sql
 * by tests/test_batch81.py — a change here without a matching migration
 * change fails the suite.
 *
 * A verified adult member lists as a clinician — a headline, a
 * governed specialty, a consultation fee and a slot length — another
 * verified adult member books a slot: the FULL fee moves into an
 * AMD-INN-03 single-milestone escrow inside the booking call (the
 * escrow IS the appointment), the clinician confirms the booking, and
 * the patient completes it after the visit; the single release
 * completes the escrow and the appointment together. A dispute
 * freezes the escrow for platform moderation — the AMD-ESC-01
 * four-eyes gate applies unchanged above the pinned threshold — and
 * the lifecycle clocks decline a ghosted booking whose slot has
 * passed and escalate a confirmed appointment with no completion 72
 * hours past its slot. The surface is privacy-hardened by schema
 * (AMD-VXT-03): no medical records, no consultation content, no
 * reason, no notes — the only content of a booking is a timestamp,
 * and nothing here feeds matching, discovery or the interest graph.
 * The catalogue row marks health requires_kyc AND requires_adult:
 * the definers re-prove both standings on BOTH sides at booking, the
 * vertical gate enforces the member's own choice, and value moves
 * exclusively through the AMD-INN-03 escrow and the AMD-PAY-11
 * ledger — no new value machinery.
 */

/** AMD-HEA-01: a consultation fee is bounded — a visit, not a procedure. */
export const PROVIDER_MAX_FEE_MINOR = 2_000_000;
/** AMD-HEA-01: a slot runs 15..120 minutes. */
export const SLOT_MIN_MINUTES = 15;
export const SLOT_MAX_MINUTES = 120;
/** AMD-HEA-02: a slot books at least one hour ahead. */
export const BOOKING_MIN_LEAD_SECONDS = 3_600;
/** AMD-HEA-02: a slot books at most thirty days out. */
export const BOOKING_MAX_LEAD_SECONDS = 2_592_000;
/** AMD-HEA-05: a confirmed appointment escalates 72 h past its slot. */
export const APPOINTMENT_STALE_SECONDS = 259_200;
/** AMD-HEA-01: NGN is the launch currency (AMD-PAY-10). */
export const PROVIDER_CURRENCY = "NGN";

/** AMD-HEA-01: the governed specialty vocabulary. */
export const SPECIALTIES = [
  "general_practice", "mental_health", "sexual_health", "dermatology",
  "nutrition", "physiotherapy", "other",
] as const;
export type Specialty = (typeof SPECIALTIES)[number];

/** AMD-HEA-01: the provider state machine. */
export const PROVIDER_STATES = ["active", "inactive"] as const;
export type ProviderState = (typeof PROVIDER_STATES)[number];

/** AMD-HEA-02: the appointment state machine. */
export const APPOINTMENT_STATES = [
  "requested", "confirmed", "completed", "declined", "cancelled",
  "disputed",
] as const;
export type AppointmentState = (typeof APPOINTMENT_STATES)[number];

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface CreateProviderDraft {
  headline: string;
  specialty: Specialty;
  feeMinor: number;
  slotMinutes: number;
}

/**
 * AMD-HEA-01: {headline, specialty, feeMinor, slotMinutes} only — the
 * headline is the ONLY free text on the entire health surface; the
 * definer re-checks every bound.
 */
export function parseCreateProviderBody(
  body: unknown,
): CreateProviderDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 4) return null;
  const { headline, specialty, feeMinor, slotMinutes } = body;
  if (typeof headline !== "string"
      || headline.length < 1 || headline.length > 120) {
    return null;
  }
  if (typeof specialty !== "string"
      || !(SPECIALTIES as readonly string[]).includes(specialty)) {
    return null;
  }
  if (typeof feeMinor !== "number"
      || !Number.isSafeInteger(feeMinor)
      || feeMinor < 1
      || feeMinor > PROVIDER_MAX_FEE_MINOR) {
    return null;
  }
  if (typeof slotMinutes !== "number"
      || !Number.isSafeInteger(slotMinutes)
      || slotMinutes < SLOT_MIN_MINUTES
      || slotMinutes > SLOT_MAX_MINUTES) {
    return null;
  }
  return {
    headline,
    specialty: specialty as Specialty,
    feeMinor,
    slotMinutes,
  };
}

/**
 * AMD-HEA-02: {slotStart} only — the booking carries NO free text; a
 * timestamp is the whole request (AMD-VXT-03). The definer re-checks
 * the booking window.
 */
export function parseBookAppointmentBody(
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

/** AMD-HEA-04: {decision} only — moderation's resolution. */
export function parseAppointmentResolutionBody(
  body: unknown,
): { decision: "refund" | "release" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "refund" && body.decision !== "release") return null;
  return { decision: body.decision };
}
