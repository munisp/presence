/**
 * Estate and compound management (SRS Addendum 001 — AMD-EST-01..06):
 * client contract.
 *
 * An estate is a resident community run by a manager: dues collection,
 * one-time visitor passes, facility bookings and resident notices share
 * one roster. Names, unit labels, visitor labels, facility names and
 * notice bodies are bounded plain text — rendered as text only, never
 * markup.
 *
 * The constants and transition tables mirror services/edge/src/estates.ts,
 * which mirrors db/migrations/0043_estates.sql; the client test cross-pins
 * all three. The client never decides a transition or an eligibility
 * outcome — it mirrors them so a card can explain its own state; the
 * definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/** AMD-EST-02: the due period state machine. */
export const ESTATE_PERIOD_STATES = ["open", "closed"] as const;
export type EstatePeriodState = (typeof ESTATE_PERIOD_STATES)[number];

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

/** AMD-EST-04: the facility state machine. */
export const ESTATE_FACILITY_STATES = ["open", "closed"] as const;
export type EstateFacilityState = (typeof ESTATE_FACILITY_STATES)[number];

/** AMD-EST-04: the booking state machine. */
export const ESTATE_BOOKING_STATES = [
  "booked", "cancelled", "completed",
] as const;
export type EstateBookingState = (typeof ESTATE_BOOKING_STATES)[number];

/** AMD-EST-05: the notice state machine. */
export const ESTATE_NOTICE_STATES = ["live", "withdrawn"] as const;
export type EstateNoticeState = (typeof ESTATE_NOTICE_STATES)[number];

/**
 * AMD-EST-01..05: every legal transition — byte-identical to the guard
 * transition tables in the migration.
 */
export const ESTATE_TRANSITIONS: ReadonlyArray<
  readonly [EstateState, EstateState]
> = [["open", "closed"]];

export const ESTATE_MEMBER_TRANSITIONS: ReadonlyArray<
  readonly [EstateMemberState, EstateMemberState]
> = [["active", "removed"], ["removed", "active"]];

export const ESTATE_PERIOD_TRANSITIONS: ReadonlyArray<
  readonly [EstatePeriodState, EstatePeriodState]
> = [["open", "closed"]];

export const ESTATE_PAYMENT_TRANSITIONS: ReadonlyArray<
  readonly [EstatePaymentState, EstatePaymentState]
> = [
  ["held", "settled"],
  ["held", "refunded"],
  ["held", "disputed"],
  ["disputed", "settled"],
  ["disputed", "refunded"],
];

export const ESTATE_PASS_TRANSITIONS: ReadonlyArray<
  readonly [EstatePassState, EstatePassState]
> = [["active", "used"], ["active", "revoked"], ["active", "expired"]];

export const ESTATE_FACILITY_TRANSITIONS: ReadonlyArray<
  readonly [EstateFacilityState, EstateFacilityState]
> = [["open", "closed"]];

export const ESTATE_BOOKING_TRANSITIONS: ReadonlyArray<
  readonly [EstateBookingState, EstateBookingState]
> = [["booked", "cancelled"], ["booked", "completed"]];

export const ESTATE_NOTICE_TRANSITIONS: ReadonlyArray<
  readonly [EstateNoticeState, EstateNoticeState]
> = [["live", "withdrawn"]];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of an estate row (GET /v1/estates[...]). */
export interface EstateWire {
  estateId: string;
  manager: string;
  name: string;
  memberCount: number;
  state: EstateState;
  createdAt: string;
  closedAt: string | null;
}

/** The wire shape of one roster row. */
export interface EstateMembershipWire {
  member: string;
  unitLabel: string | null;
  state: EstateMemberState;
  joinedAt: string;
  removedAt: string | null;
}

/** The wire shape of one due period. */
export interface EstateDuePeriodWire {
  periodId: string;
  estateId: string;
  label: string;
  amountMinor: number;
  currency: string;
  state: EstatePeriodState;
  createdAt: string;
  closedAt: string | null;
}

/** The wire shape of one due payment. */
export interface EstateDuePaymentWire {
  paymentId: string;
  periodId: string;
  member: string;
  amountMinor: number;
  holdId: string;
  state: EstatePaymentState;
  createdAt: string;
  settledAt: string | null;
  disputedAt: string | null;
}

/**
 * The wire shape of one visitor pass. The code digest NEVER crosses the
 * wire — the code returns exactly once, at creation.
 */
export interface EstatePassWire {
  passId: string;
  estateId: string;
  resident: string;
  visitorLabel: string;
  validFrom: string;
  validTo: string;
  state: EstatePassState;
  createdAt: string;
  usedAt: string | null;
  revokedAt: string | null;
}

/** The wire shape of one facility. */
export interface EstateFacilityWire {
  facilityId: string;
  estateId: string;
  name: string;
  capacity: number;
  state: EstateFacilityState;
  createdAt: string;
  closedAt: string | null;
}

/** The wire shape of one facility booking. */
export interface EstateBookingWire {
  bookingId: string;
  facilityId: string;
  member: string;
  slotDate: string;
  state: EstateBookingState;
  createdAt: string;
  cancelledAt: string | null;
}

/** The wire shape of one notice. */
export interface EstateNoticeWire {
  noticeId: string;
  estateId: string;
  author: string;
  body: string;
  state: EstateNoticeState;
  createdAt: string;
  withdrawnAt: string | null;
}

/**
 * The wire shape of one estate event. `eventId` is a bigserial — it
 * crosses the wire as a string (node-pg int8). `toState` is an estate
 * state or one of the row-level markers (member_joined, due_paid,
 * pass_used, ...).
 */
export interface EstateEventWire {
  eventId: string;
  actor: string | null;
  fromState: string | null;
  toState: string;
  at: string;
}

const UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
const DATE_RE = /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/;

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

function isBoundedText(value: unknown, max: number): value is string {
  return typeof value === "string" && value.length >= 1
    && value.length <= max;
}

/** A wire estate the client cannot read is dropped, never repaired. */
export function parseEstateWire(body: unknown): EstateWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const { estateId, manager, name, memberCount, state, createdAt, closedAt } = body;
  if (!isUuid(estateId) || !isUuid(manager)) return null;
  if (!isBoundedText(name, ESTATE_NAME_MAX_LENGTH)) return null;
  if (typeof memberCount !== "number" || !Number.isSafeInteger(memberCount)
      || memberCount < 0) return null;
  if (typeof state !== "string"
      || !(ESTATE_STATES as readonly string[]).includes(state)) return null;
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(closedAt)) return null;
  return {
    estateId, manager, name, memberCount,
    state: state as EstateState, createdAt, closedAt,
  };
}

/** A wire roster row the client cannot read is dropped, never repaired. */
export function parseEstateMembershipWire(
  body: unknown,
): EstateMembershipWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 5) return null;
  const { member, unitLabel, state, joinedAt, removedAt } = body;
  if (!isUuid(member)) return null;
  if (unitLabel !== null
      && !isBoundedText(unitLabel, ESTATE_UNIT_LABEL_MAX_LENGTH)) return null;
  if (typeof state !== "string"
      || !(ESTATE_MEMBER_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof joinedAt !== "string") return null;
  if (!isIsoOrNull(removedAt)) return null;
  return {
    member, unitLabel, state: state as EstateMemberState, joinedAt, removedAt,
  };
}

/** A wire due period the client cannot read is dropped, never repaired. */
export function parseEstateDuePeriodWire(
  body: unknown,
): EstateDuePeriodWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 8) return null;
  const {
    periodId, estateId, label, amountMinor, currency, state, createdAt,
    closedAt,
  } = body;
  if (!isUuid(periodId) || !isUuid(estateId)) return null;
  if (!isBoundedText(label, ESTATE_DUE_LABEL_MAX_LENGTH)) return null;
  if (!isMinor(amountMinor) || amountMinor === 0
      || (amountMinor as number) > ESTATE_MAX_DUE_MINOR) return null;
  if (currency !== ESTATE_CURRENCY) return null;
  if (typeof state !== "string"
      || !(ESTATE_PERIOD_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(closedAt)) return null;
  return {
    periodId, estateId, label, amountMinor: amountMinor as number, currency,
    state: state as EstatePeriodState, createdAt, closedAt,
  };
}

/** A wire due payment the client cannot read is dropped, never repaired. */
export function parseEstateDuePaymentWire(
  body: unknown,
): EstateDuePaymentWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 9) return null;
  const {
    paymentId, periodId, member, amountMinor, holdId, state, createdAt,
    settledAt, disputedAt,
  } = body;
  if (!isUuid(paymentId) || !isUuid(periodId) || !isUuid(member)
      || !isUuid(holdId)) return null;
  if (!isMinor(amountMinor) || amountMinor === 0
      || (amountMinor as number) > ESTATE_MAX_DUE_MINOR) return null;
  if (typeof state !== "string"
      || !(ESTATE_PAYMENT_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(settledAt) || !isIsoOrNull(disputedAt)) return null;
  return {
    paymentId, periodId, member, amountMinor: amountMinor as number, holdId,
    state: state as EstatePaymentState, createdAt, settledAt, disputedAt,
  };
}

/** A wire pass the client cannot read is dropped, never repaired. */
export function parseEstatePassWire(body: unknown): EstatePassWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 10) return null;
  const {
    passId, estateId, resident, visitorLabel, validFrom, validTo, state,
    createdAt, usedAt, revokedAt,
  } = body;
  if (!isUuid(passId) || !isUuid(estateId) || !isUuid(resident)) return null;
  if (!isBoundedText(visitorLabel, ESTATE_VISITOR_LABEL_MAX_LENGTH)) {
    return null;
  }
  if (typeof validFrom !== "string" || typeof validTo !== "string") {
    return null;
  }
  if (typeof state !== "string"
      || !(ESTATE_PASS_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(usedAt) || !isIsoOrNull(revokedAt)) return null;
  return {
    passId, estateId, resident, visitorLabel, validFrom, validTo,
    state: state as EstatePassState, createdAt, usedAt, revokedAt,
  };
}

/** A wire facility the client cannot read is dropped, never repaired. */
export function parseEstateFacilityWire(
  body: unknown,
): EstateFacilityWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const { facilityId, estateId, name, capacity, state, createdAt, closedAt } = body;
  if (!isUuid(facilityId) || !isUuid(estateId)) return null;
  if (!isBoundedText(name, ESTATE_FACILITY_NAME_MAX_LENGTH)) return null;
  if (typeof capacity !== "number" || !Number.isSafeInteger(capacity)
      || capacity < 1 || capacity > ESTATE_MAX_FACILITY_CAPACITY) return null;
  if (typeof state !== "string"
      || !(ESTATE_FACILITY_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(closedAt)) return null;
  return {
    facilityId, estateId, name, capacity,
    state: state as EstateFacilityState, createdAt, closedAt,
  };
}

/** A wire booking the client cannot read is dropped, never repaired. */
export function parseEstateBookingWire(
  body: unknown,
): EstateBookingWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const {
    bookingId, facilityId, member, slotDate, state, createdAt, cancelledAt,
  } = body;
  if (!isUuid(bookingId) || !isUuid(facilityId) || !isUuid(member)) {
    return null;
  }
  if (typeof slotDate !== "string" || !DATE_RE.test(slotDate)) return null;
  if (typeof state !== "string"
      || !(ESTATE_BOOKING_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(cancelledAt)) return null;
  return {
    bookingId, facilityId, member, slotDate,
    state: state as EstateBookingState, createdAt, cancelledAt,
  };
}

/** A wire notice the client cannot read is dropped, never repaired. */
export function parseEstateNoticeWire(body: unknown): EstateNoticeWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const { noticeId, estateId, author, body: text, state, createdAt, withdrawnAt } = body;
  if (!isUuid(noticeId) || !isUuid(estateId) || !isUuid(author)) return null;
  if (!isBoundedText(text, ESTATE_NOTICE_BODY_MAX_LENGTH)) return null;
  if (typeof state !== "string"
      || !(ESTATE_NOTICE_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(withdrawnAt)) return null;
  return {
    noticeId, estateId, author, body: text,
    state: state as EstateNoticeState, createdAt, withdrawnAt,
  };
}

/** An event wire the client cannot read is dropped, never repaired. */
export function parseEstateEventWire(body: unknown): EstateEventWire | null {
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

export interface EstatePassDraft {
  visitorLabel: string;
  validFrom: string;
  validTo: string;
}

export type EstatePassRefusal = "invalid_label" | "invalid_window";

/**
 * The refusals the client can know before the wire: the label is bounded
 * and the window is a positive span of at most 72 hours that ends in the
 * future. Membership and estate standing are server-side.
 */
export function buildEstatePassDraft(
  visitorLabel: string,
  validFromIso: string,
  validToIso: string,
  nowMs: number,
): { ok: true; draft: EstatePassDraft } | { ok: false; refusal: EstatePassRefusal } {
  if (!isBoundedText(visitorLabel, ESTATE_VISITOR_LABEL_MAX_LENGTH)) {
    return { ok: false, refusal: "invalid_label" };
  }
  const from = Date.parse(validFromIso);
  const to = Date.parse(validToIso);
  if (!Number.isFinite(from) || !Number.isFinite(to) || to <= from
      || to > from + ESTATE_PASS_MAX_WINDOW_SECONDS * 1000
      || to <= nowMs) {
    return { ok: false, refusal: "invalid_window" };
  }
  return {
    ok: true,
    draft: { visitorLabel, validFrom: validFromIso, validTo: validToIso },
  };
}

/** The due-period refusal the client can know: the amount rides the cap. */
export function buildEstateDueAmount(
  amountMinor: number,
): { ok: true; amountMinor: number } | { ok: false; refusal: "invalid_amount" } {
  if (!Number.isSafeInteger(amountMinor) || amountMinor <= 0
      || amountMinor > ESTATE_MAX_DUE_MINOR) {
    return { ok: false, refusal: "invalid_amount" };
  }
  return { ok: true, amountMinor };
}

/** AMD-EST-04: the furthest bookable day from a YYYY-MM-DD today. */
export function furthestBookableDate(todayIso: string): string {
  const base = Date.parse(`${todayIso}T00:00:00Z`);
  if (!Number.isFinite(base)) return todayIso;
  const target = new Date(base + ESTATE_MAX_BOOKING_DAYS_AHEAD * 86_400_000);
  return target.toISOString().slice(0, 10);
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦50,000.00 — no locale APIs. */
export function formatEstateAmount(
  amountMinor: number,
  currency: string = ESTATE_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short state badge for an estate card. */
export function estateBadge(state: EstateState): string {
  switch (state) {
    case "open": return "Open — residents can join";
    case "closed": return "Closed";
  }
}

/** Short state badge for a due payment row. */
export function estatePaymentBadge(state: EstatePaymentState): string {
  switch (state) {
    case "held": return "Paid — held";
    case "settled": return "Settled";
    case "refunded": return "Refunded";
    case "disputed": return "In dispute";
  }
}

/** Short state badge for a visitor pass. */
export function estatePassBadge(state: EstatePassState): string {
  switch (state) {
    case "active": return "Active";
    case "used": return "Used";
    case "revoked": return "Revoked";
    case "expired": return "Expired";
  }
}

/** Short state badge for a facility booking. */
export function estateBookingBadge(state: EstateBookingState): string {
  switch (state) {
    case "booked": return "Booked";
    case "cancelled": return "Cancelled";
    case "completed": return "Completed";
  }
}

/** The viewer's role on an estate, or null when they are outside it. */
export function estateRole(
  estate: Pick<EstateWire, "manager">,
  membership: Pick<EstateMembershipWire, "state"> | null,
  viewerId: string,
): "manager" | "resident" | null {
  if (estate.manager === viewerId) return "manager";
  if (membership !== null) return "resident";
  return null;
}

/** The viewer's roster row, or null when they are not on it. */
export function viewerEstateMembership(
  members: ReadonlyArray<Pick<EstateMembershipWire, "member" | "state" | "unitLabel">>,
  viewerId: string,
): { state: EstateMemberState; unitLabel: string | null } | null {
  const hit = members.find((m) => m.member === viewerId);
  return hit ? { state: hit.state, unitLabel: hit.unitLabel } : null;
}

/** The join action exists only on an open estate the viewer is outside. */
export function canJoinEstate(
  state: EstateState,
  viewerIsActiveMember: boolean,
): boolean {
  return state === "open" && !viewerIsActiveMember;
}

/** The pay action exists only on an open period for an active member who
 * has no payment yet. */
export function canPayEstateDue(
  periodState: EstatePeriodState,
  membership: { state: EstateMemberState } | null,
  alreadyPaid: boolean,
): boolean {
  return periodState === "open" && membership !== null
    && membership.state === "active" && !alreadyPaid;
}

/** The collect action exists only for the manager on an open period that
 * holds at least one payment. */
export function canCollectEstateDue(
  viewerIsManager: boolean,
  periodState: EstatePeriodState,
  heldCount: number,
): boolean {
  return viewerIsManager && periodState === "open" && heldCount > 0;
}

/** The dispute action exists only on the viewer's own held payment. */
export function canDisputeEstateDue(
  payment: Pick<EstateDuePaymentWire, "state" | "member">,
  viewerId: string,
): boolean {
  return payment.state === "held" && payment.member === viewerId;
}

/** The pass action exists only for an active member of an open estate. */
export function canMintEstatePass(
  state: EstateState,
  membership: { state: EstateMemberState } | null,
): boolean {
  return state === "open" && membership !== null
    && membership.state === "active";
}

/** The book action exists only for an active member on an open facility. */
export function canBookEstateFacility(
  estateState: EstateState,
  facilityState: EstateFacilityState,
  membership: { state: EstateMemberState } | null,
): boolean {
  return estateState === "open" && facilityState === "open"
    && membership !== null && membership.state === "active";
}

/**
 * The render model for an estate card: the structured rows a surface
 * shows, in order.
 */
export function estateItems(
  estate: Pick<EstateWire, "state" | "memberCount" | "name">,
): Array<{ label: string; value: string }> {
  return [
    { label: "Estate", value: estate.name },
    { label: "State", value: estateBadge(estate.state) },
    { label: "Residents", value: String(estate.memberCount) },
  ];
}
