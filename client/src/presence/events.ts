/**
 * Ticketed gatherings (SRS Addendum 001 — AMD-EVT-01..06):
 * client contract.
 *
 * A verified member lists a ticketed event — a title, a category, a
 * ticket price, a capacity and a start time — another verified member
 * buys a ticket (the price moves into an AMD-PAY-12 hold as ticket
 * escrow), the organizer checks the attendee in at the door, and on
 * completion every held ticket pays out to the organizer atomically.
 * A cancellation refunds every live ticket in the same atomic
 * statement; a disputed ticket survives completion and waits for
 * platform moderation to refund or release deterministically. The
 * catalogue marks events requires_kyc but NOT requires_adult: the
 * gate enforces the member's own choice and the definers re-prove
 * KYC standing at use.
 *
 * The constants and transition tables mirror services/edge/src/events.ts,
 * which mirrors db/migrations/0046_events.sql; the client test
 * cross-pins all three. The client never decides a transition or an
 * eligibility outcome — it mirrors them so a card can explain its own
 * state; the definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/**
 * AMD-EVT-01/03: every legal transition — byte-identical to the guard
 * transition tables in the migration.
 */
export const EVENT_LISTING_TRANSITIONS: ReadonlyArray<
  readonly [EventListingState, EventListingState]
> = [
  ["open", "completed"],
  ["open", "cancelled"],
];

export const EVENT_TICKET_TRANSITIONS: ReadonlyArray<
  readonly [EventTicketState, EventTicketState]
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

/** The wire shape of an event listing row (GET /v1/events/...). */
export interface EventListingWire {
  eventId: string;
  organizer: string;
  title: string;
  category: EventCategory;
  ticketPriceMinor: number;
  capacity: number;
  startsAt: string;
  currency: string;
  state: EventListingState;
  createdAt: string;
  completedAt: string | null;
  cancelledAt: string | null;
}

/** The wire shape of one ticket. */
export interface EventTicketWire {
  ticketId: string;
  eventId: string;
  attendee: string;
  priceMinor: number;
  holdId: string | null;
  state: EventTicketState;
  createdAt: string;
  checkedInAt: string | null;
  disputedAt: string | null;
  resolvedAt: string | null;
}

/**
 * The wire shape of one event-log entry. `entryId` is a bigserial —
 * it crosses the wire as a string (node-pg int8). `toState` is a
 * listing state or one of the row-level markers (ticket_purchased,
 * checked_in, ticket_disputed, ticket_refunded, ticket_released).
 */
export interface EventLogWire {
  entryId: string;
  eventId: string;
  ticketId: string | null;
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

/** A wire listing the client cannot read is dropped, never repaired. */
export function parseEventListingWire(
  body: unknown,
): EventListingWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 12) return null;
  const {
    eventId, organizer, title, category, ticketPriceMinor, capacity,
    startsAt, currency, state, createdAt, completedAt, cancelledAt,
  } = body;
  if (!isUuid(eventId) || !isUuid(organizer)) return null;
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return null;
  }
  if (typeof category !== "string"
      || !(EVENT_CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (!isMinor(ticketPriceMinor) || ticketPriceMinor === 0
      || (ticketPriceMinor as number) > EVENT_MAX_PRICE_MINOR) {
    return null;
  }
  if (typeof capacity !== "number" || !Number.isSafeInteger(capacity)
      || capacity < EVENT_MIN_CAPACITY || capacity > EVENT_MAX_CAPACITY) {
    return null;
  }
  if (typeof startsAt !== "string") return null;
  if (currency !== EVENT_CURRENCY) return null;
  if (typeof state !== "string"
      || !(EVENT_LISTING_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(completedAt) || !isIsoOrNull(cancelledAt)) return null;
  return {
    eventId, organizer, title, category: category as EventCategory,
    ticketPriceMinor: ticketPriceMinor as number, capacity, startsAt,
    currency, state: state as EventListingState, createdAt,
    completedAt, cancelledAt,
  };
}

/** A wire ticket the client cannot read is dropped, never repaired. */
export function parseEventTicketWire(
  body: unknown,
): EventTicketWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 10) return null;
  const {
    ticketId, eventId, attendee, priceMinor, holdId, state, createdAt,
    checkedInAt, disputedAt, resolvedAt,
  } = body;
  if (!isUuid(ticketId) || !isUuid(eventId) || !isUuid(attendee)) {
    return null;
  }
  if (holdId !== null && !isUuid(holdId)) return null;
  if (!isMinor(priceMinor) || priceMinor === 0
      || (priceMinor as number) > EVENT_MAX_PRICE_MINOR) {
    return null;
  }
  if (typeof state !== "string"
      || !(EVENT_TICKET_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(checkedInAt) || !isIsoOrNull(disputedAt)
      || !isIsoOrNull(resolvedAt)) {
    return null;
  }
  return {
    ticketId, eventId, attendee, priceMinor: priceMinor as number,
    holdId: holdId as string | null, state: state as EventTicketState,
    createdAt, checkedInAt, disputedAt, resolvedAt,
  };
}

/** A log entry the client cannot read is dropped, never repaired. */
export function parseEventLogWire(
  body: unknown,
): EventLogWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const { entryId, eventId, ticketId, actor, fromState, toState, at } = body;
  if (typeof entryId !== "string" || !/^[0-9]+$/.test(entryId)) return null;
  if (!isUuid(eventId)) return null;
  if (ticketId !== null && !isUuid(ticketId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && typeof fromState !== "string") return null;
  if (typeof toState !== "string" || toState.length < 1
      || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return {
    entryId, eventId, ticketId: ticketId as string | null,
    actor: actor as string | null, fromState, toState: toState as string,
    at,
  };
}

// ---------------------------------------------------------------------------
// Drafting — the client-known refusals
// ---------------------------------------------------------------------------

export interface CreateEventDraft {
  title: string;
  category: EventCategory;
  ticketPriceMinor: number;
  capacity: number;
  startsAt: string;
}

export type CreateEventRefusal =
  "invalid_title" | "invalid_category" | "invalid_price"
  | "invalid_capacity" | "invalid_starts_at";

/**
 * The refusals the client can know before the wire: the bounds of
 * AMD-EVT-01. Eligibility (KYC) is server-side; the definer also
 * rejects a start in the past or more than EVENT_MAX_LEAD_DAYS out.
 */
export function buildCreateEventDraft(
  title: string,
  category: string,
  ticketPriceMinor: number,
  capacity: number,
  startsAt: string,
): { ok: true; draft: CreateEventDraft } | { ok: false; refusal: CreateEventRefusal } {
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return { ok: false, refusal: "invalid_title" };
  }
  if (!(EVENT_CATEGORIES as readonly string[]).includes(category)) {
    return { ok: false, refusal: "invalid_category" };
  }
  if (!Number.isSafeInteger(ticketPriceMinor) || ticketPriceMinor < 1
      || ticketPriceMinor > EVENT_MAX_PRICE_MINOR) {
    return { ok: false, refusal: "invalid_price" };
  }
  if (!Number.isSafeInteger(capacity) || capacity < EVENT_MIN_CAPACITY
      || capacity > EVENT_MAX_CAPACITY) {
    return { ok: false, refusal: "invalid_capacity" };
  }
  if (typeof startsAt !== "string" || Number.isNaN(Date.parse(startsAt))) {
    return { ok: false, refusal: "invalid_starts_at" };
  }
  return {
    ok: true,
    draft: {
      title,
      category: category as EventCategory,
      ticketPriceMinor,
      capacity,
      startsAt,
    },
  };
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦50,000.00 — no locale APIs. */
export function formatEventAmount(
  amountMinor: number,
  currency: string = EVENT_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short display label for a gathering category. */
export function eventCategoryLabel(category: EventCategory): string {
  switch (category) {
    case "concert": return "Concert";
    case "meetup": return "Meetup";
    case "sports": return "Sports";
    case "theatre": return "Theatre";
    case "conference": return "Conference";
    case "other": return "Other";
  }
}

/** Short state badge for a listing card. */
export function eventListingBadge(state: EventListingState): string {
  switch (state) {
    case "open": return "Open — tickets on sale";
    case "completed": return "Completed — paid out";
    case "cancelled": return "Cancelled — refunded";
  }
}

/** Short state badge for a ticket row. */
export function eventTicketBadge(state: EventTicketState): string {
  switch (state) {
    case "held": return "Held — escrowed";
    case "settled": return "Settled — paid to the organizer";
    case "refunded": return "Refunded";
    case "disputed": return "In dispute";
  }
}

/**
 * The countdown label for an open listing: whole days until the start.
 * Deterministic — the caller passes now.
 */
export function eventStartLabel(
  state: EventListingState,
  startsAt: string,
  nowMs: number,
): string | null {
  if (state !== "open") return null;
  const starts = Date.parse(startsAt);
  if (!Number.isFinite(starts)) return null;
  const dayMs = 86_400_000;
  if (nowMs < starts) {
    const days = Math.ceil((starts - nowMs) / dayMs);
    return `Starts in ${days} day${days === 1 ? "" : "s"}`;
  }
  return "Started — completes at the organizer's hand";
}

/** The viewer's role on a listing, or null when they are outside it. */
export function eventRole(
  listing: Pick<EventListingWire, "organizer">,
  tickets: ReadonlyArray<Pick<EventTicketWire, "attendee">>,
  viewerId: string,
): "organizer" | "attendee" | null {
  if (listing.organizer === viewerId) return "organizer";
  if (tickets.some((t) => t.attendee === viewerId)) return "attendee";
  return null;
}

/** The buy action exists only on an open listing the viewer did not
 * organize and holds no live ticket for. */
export function canBuyTicket(
  listing: Pick<EventListingWire, "state" | "organizer">,
  viewerLiveTicket: boolean,
  viewerId: string,
): boolean {
  return listing.state === "open" && listing.organizer !== viewerId
    && !viewerLiveTicket;
}

/** The cancel action exists only for the organizer while open. */
export function canCancelEvent(
  listing: Pick<EventListingWire, "state" | "organizer">,
  viewerId: string,
): boolean {
  return listing.state === "open" && listing.organizer === viewerId;
}

/** The complete action exists only for the organizer while open, after
 * the start. Deterministic — the caller passes now. */
export function canCompleteEvent(
  listing: Pick<EventListingWire, "state" | "organizer" | "startsAt">,
  viewerId: string,
  nowMs: number,
): boolean {
  if (listing.state !== "open" || listing.organizer !== viewerId) {
    return false;
  }
  const starts = Date.parse(listing.startsAt);
  if (!Number.isFinite(starts)) return false;
  return nowMs >= starts;
}

/** The check-in action exists only for the organizer over a held
 * ticket not yet stamped. */
export function canCheckInTicket(
  listing: Pick<EventListingWire, "state" | "organizer">,
  ticket: Pick<EventTicketWire, "state" | "checkedInAt">,
  viewerId: string,
): boolean {
  return listing.state === "open" && listing.organizer === viewerId
    && ticket.state === "held" && ticket.checkedInAt === null;
}

/** The dispute action exists only for the attendee over a held ticket. */
export function canDisputeTicket(
  ticket: Pick<EventTicketWire, "state" | "attendee">,
  viewerId: string,
): boolean {
  return ticket.state === "held" && ticket.attendee === viewerId;
}

/**
 * The render model for a listing card: the structured rows a surface
 * shows, in order.
 */
export function eventItems(
  listing: Pick<
    EventListingWire,
    "state" | "title" | "category" | "ticketPriceMinor" | "capacity"
  >,
  soldCount: number,
): Array<{ label: string; value: string }> {
  return [
    { label: "Event", value: listing.title },
    { label: "Category", value: eventCategoryLabel(listing.category) },
    { label: "Ticket", value: formatEventAmount(listing.ticketPriceMinor) },
    { label: "Capacity", value: `${soldCount} of ${listing.capacity} sold` },
    { label: "State", value: eventListingBadge(listing.state) },
  ];
}
