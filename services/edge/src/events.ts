/**
 * Ticketed gatherings (SRS Addendum 001 — AMD-EVT-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0046_events.sql
 * by tests/test_batch76.py — a change here without a matching migration
 * change fails the suite.
 *
 * A verified member lists a ticketed event — a title, a category, a
 * ticket price, a capacity and a start time — another verified member
 * buys a ticket (the price moves into an AMD-PAY-12 hold as ticket
 * escrow), the organizer checks the attendee in at the door, and on
 * completion every held ticket pays out to the organizer atomically
 * inside the AMD-PAY-15 settlement gate. A cancellation refunds every
 * live ticket in the same atomic statement; a disputed ticket survives
 * completion and waits for platform moderation to refund or release
 * deterministically. The catalogue row marks events requires_kyc but
 * NOT requires_adult: the definers re-prove KYC standing at use, the
 * vertical gate enforces the member's own choice, and value moves
 * exclusively through the hold and the AMD-PAY-11 ledger — no new
 * value machinery.
 */

/** AMD-EVT-01: a ticket price rides the AMD-PAY-05 ceiling. */
export const EVENT_MAX_PRICE_MINOR = 5_000_000;
/** AMD-EVT-01: a gathering seats 1..10,000. */
export const EVENT_MIN_CAPACITY = 1;
export const EVENT_MAX_CAPACITY = 10_000;
/** AMD-EVT-01: an event starts at most 365 days out. */
export const EVENT_MAX_LEAD_DAYS = 365;
/** AMD-EVT-06: an open event auto-cancels 30 days after its start. */
export const EVENT_AUTOCANCEL_DAYS = 30;
/** AMD-EVT-01: NGN is the launch currency (AMD-PAY-10). */
export const EVENT_CURRENCY = "NGN";

/** AMD-EVT-01: the gathering categories. */
export const EVENT_CATEGORIES = [
  "concert", "meetup", "sports", "theatre", "conference", "other",
] as const;
export type EventCategory = (typeof EVENT_CATEGORIES)[number];

/** AMD-EVT-01: the listing state machine. */
export const EVENT_LISTING_STATES = [
  "open", "completed", "cancelled",
] as const;
export type EventListingState = (typeof EVENT_LISTING_STATES)[number];

/** AMD-EVT-03: the ticket state machine. */
export const EVENT_TICKET_STATES = [
  "held", "settled", "refunded", "disputed",
] as const;
export type EventTicketState = (typeof EVENT_TICKET_STATES)[number];

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface CreateEventDraft {
  title: string;
  category: EventCategory;
  ticketPriceMinor: number;
  capacity: number;
  startsAt: string;
}

/**
 * AMD-EVT-01: {title, category, ticketPriceMinor, capacity, startsAt}
 * only — startsAt is an ISO timestamp; the definer rejects a start in
 * the past or more than EVENT_MAX_LEAD_DAYS out.
 */
export function parseCreateEventBody(
  body: unknown,
): CreateEventDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 5) return null;
  const { title, category, ticketPriceMinor, capacity, startsAt } = body;
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return null;
  }
  if (typeof category !== "string"
      || !(EVENT_CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (typeof ticketPriceMinor !== "number"
      || !Number.isSafeInteger(ticketPriceMinor)
      || ticketPriceMinor < 1
      || ticketPriceMinor > EVENT_MAX_PRICE_MINOR) {
    return null;
  }
  if (typeof capacity !== "number"
      || !Number.isSafeInteger(capacity)
      || capacity < EVENT_MIN_CAPACITY
      || capacity > EVENT_MAX_CAPACITY) {
    return null;
  }
  if (typeof startsAt !== "string" || Number.isNaN(Date.parse(startsAt))) {
    return null;
  }
  return {
    title,
    category: category as EventCategory,
    ticketPriceMinor,
    capacity,
    startsAt,
  };
}

/** AMD-EVT-05: {decision} only — moderation's resolution. */
export function parseEventResolutionBody(
  body: unknown,
): { decision: "refund" | "release" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "refund" && body.decision !== "release") return null;
  return { decision: body.decision };
}
