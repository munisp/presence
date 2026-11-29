/**
 * Adult (SRS Addendum 001 — AMD-ADT-01..06): client contract.
 *
 * Dating-adjacent adult services — the second default-OFF opt-in and
 * the strictest surface on the platform. A verified, opted-in adult
 * member lists as a provider — a governed category, a rate and a slot
 * length, and NO free text of any kind — another verified, opted-in
 * adult member books a slot: the FULL rate moves into an AMD-INN-03
 * single-milestone escrow inside the booking call (the escrow IS the
 * session), the provider confirms the booking, and the client
 * completes it after the session; the single release completes the
 * escrow and the session together. A dispute freezes the escrow for
 * platform moderation; the lifecycle clocks decline a ghosted booking
 * whose slot has passed and escalate a confirmed session 72 hours
 * past its slot. The surface is privacy-hardened by schema
 * (AMD-VXT-03): no headline, no description, no notes — the only
 * content of a booking is a timestamp. The catalogue marks adult
 * requires_kyc AND requires_adult with default_enabled false: the
 * definers re-prove KYC, age AND the explicit opt-in on BOTH sides at
 * booking, and the directory is RLS-invisible to non-opted-in
 * members.
 *
 * The constants and transition tables mirror
 * services/edge/src/adult.ts, which mirrors
 * db/migrations/0052_adult.sql; the client test cross-pins all
 * three. The client never decides a transition or an eligibility
 * outcome — it mirrors them so a card can explain its own state; the
 * definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/**
 * AMD-ADT-01/02: every legal transition — byte-identical to the guard
 * transition tables in the migration.
 */
export const PROVIDER_TRANSITIONS: ReadonlyArray<
  readonly [ProviderState, ProviderState]
> = [
  ["active", "inactive"],
];

export const SESSION_TRANSITIONS: ReadonlyArray<
  readonly [SessionState, SessionState]
> = [
  ["requested", "confirmed"],
  ["requested", "declined"],
  ["requested", "disputed"],
  ["confirmed", "completed"],
  ["confirmed", "disputed"],
  ["disputed", "completed"],
  ["disputed", "cancelled"],
];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of a provider row (GET /v1/adult/providers/...). */
export interface ProviderWire {
  providerId: string;
  provider: string;
  category: Category;
  rateMinor: number;
  slotMinutes: number;
  currency: string;
  state: ProviderState;
  createdAt: string;
  deactivatedAt: string | null;
}

/** The wire shape of one session. */
export interface SessionWire {
  sessionId: string;
  providerId: string;
  client: string;
  agreedMinor: number;
  slotStart: string;
  slotMinutes: number;
  escrowId: string;
  state: SessionState;
  createdAt: string;
  confirmedAt: string | null;
  declinedAt: string | null;
  disputedAt: string | null;
  completedAt: string | null;
  cancelledAt: string | null;
}

/**
 * The wire shape of one adult-log entry. `entryId` is a bigserial —
 * it crosses the wire as a string (node-pg int8).
 */
export interface AdultLogWire {
  entryId: string;
  providerId: string;
  sessionId: string | null;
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

/** A wire provider the client cannot read is dropped, never repaired. */
export function parseProviderWire(body: unknown): ProviderWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 9) return null;
  const {
    providerId, provider, category, rateMinor, slotMinutes,
    currency, state, createdAt, deactivatedAt,
  } = body;
  if (!isUuid(providerId) || !isUuid(provider)) return null;
  if (typeof category !== "string"
      || !(CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (!isMinor(rateMinor) || rateMinor === 0
      || (rateMinor as number) > PROVIDER_MAX_RATE_MINOR) {
    return null;
  }
  if (typeof slotMinutes !== "number" || !Number.isSafeInteger(slotMinutes)
      || slotMinutes < SLOT_MIN_MINUTES
      || slotMinutes > SLOT_MAX_MINUTES) {
    return null;
  }
  if (currency !== PROVIDER_CURRENCY) return null;
  if (typeof state !== "string"
      || !(PROVIDER_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(deactivatedAt)) return null;
  return {
    providerId, provider, category: category as Category,
    rateMinor: rateMinor as number, slotMinutes, currency,
    state: state as ProviderState, createdAt, deactivatedAt,
  };
}

/** A wire session the client cannot read is dropped, never repaired. */
export function parseSessionWire(body: unknown): SessionWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 14) return null;
  const {
    sessionId, providerId, client, agreedMinor, slotStart,
    slotMinutes, escrowId, state, createdAt, confirmedAt, declinedAt,
    disputedAt, completedAt, cancelledAt,
  } = body;
  if (!isUuid(sessionId) || !isUuid(providerId) || !isUuid(escrowId)) {
    return null;
  }
  if (!isUuid(client)) return null;
  if (!isMinor(agreedMinor) || agreedMinor === 0
      || (agreedMinor as number) > PROVIDER_MAX_RATE_MINOR) {
    return null;
  }
  if (typeof slotStart !== "string") return null;
  if (typeof slotMinutes !== "number" || !Number.isSafeInteger(slotMinutes)
      || slotMinutes < SLOT_MIN_MINUTES
      || slotMinutes > SLOT_MAX_MINUTES) {
    return null;
  }
  if (typeof state !== "string"
      || !(SESSION_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(confirmedAt) || !isIsoOrNull(declinedAt)
      || !isIsoOrNull(disputedAt) || !isIsoOrNull(completedAt)
      || !isIsoOrNull(cancelledAt)) {
    return null;
  }
  return {
    sessionId, providerId, client, agreedMinor: agreedMinor as number,
    slotStart, slotMinutes, escrowId, state: state as SessionState,
    createdAt, confirmedAt, declinedAt, disputedAt, completedAt,
    cancelledAt,
  };
}

/** A log entry the client cannot read is dropped, never repaired. */
export function parseAdultLogWire(body: unknown): AdultLogWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const { entryId, providerId, sessionId, actor, fromState, toState, at } = body;
  if (typeof entryId !== "string" || !/^[0-9]+$/.test(entryId)) return null;
  if (!isUuid(providerId)) return null;
  if (sessionId !== null && !isUuid(sessionId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && typeof fromState !== "string") return null;
  if (typeof toState !== "string" || toState.length < 1
      || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return {
    entryId, providerId, sessionId: sessionId as string | null,
    actor: actor as string | null, fromState, toState: toState as string,
    at,
  };
}

// ---------------------------------------------------------------------------
// Drafting — the client-known refusals
// ---------------------------------------------------------------------------

export interface CreateProviderDraft {
  category: Category;
  rateMinor: number;
  slotMinutes: number;
}

export type CreateProviderRefusal =
  "invalid_category" | "invalid_rate" | "invalid_slot_minutes";

/**
 * The refusals the client can know before the wire: the bounds of
 * AMD-ADT-01. Eligibility (KYC, age and the opt-in) is server-side;
 * the definer re-checks every bound.
 */
export function buildCreateProviderDraft(
  category: string,
  rateMinor: number,
  slotMinutes: number,
): { ok: true; draft: CreateProviderDraft } | { ok: false; refusal: CreateProviderRefusal } {
  if (!(CATEGORIES as readonly string[]).includes(category)) {
    return { ok: false, refusal: "invalid_category" };
  }
  if (!Number.isSafeInteger(rateMinor) || rateMinor < 1
      || rateMinor > PROVIDER_MAX_RATE_MINOR) {
    return { ok: false, refusal: "invalid_rate" };
  }
  if (!Number.isSafeInteger(slotMinutes)
      || slotMinutes < SLOT_MIN_MINUTES
      || slotMinutes > SLOT_MAX_MINUTES) {
    return { ok: false, refusal: "invalid_slot_minutes" };
  }
  return {
    ok: true,
    draft: {
      category: category as Category,
      rateMinor,
      slotMinutes,
    },
  };
}

export type BookSessionRefusal = "invalid_slot";

/**
 * The booking window the client can know before the wire (AMD-ADT-02):
 * a slot at least one hour ahead and at most thirty days out. The
 * definer re-checks against its own clock.
 */
export function buildBookSessionDraft(
  slotStart: string,
  nowEpochSeconds: number,
): { ok: true; draft: { slotStart: string } } | { ok: false; refusal: BookSessionRefusal } {
  const epoch = Date.parse(slotStart);
  if (typeof slotStart !== "string" || Number.isNaN(epoch)) {
    return { ok: false, refusal: "invalid_slot" };
  }
  const lead = Math.floor(epoch / 1000) - nowEpochSeconds;
  if (lead < BOOKING_MIN_LEAD_SECONDS || lead > BOOKING_MAX_LEAD_SECONDS) {
    return { ok: false, refusal: "invalid_slot" };
  }
  return { ok: true, draft: { slotStart } };
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦5,000.00 — no locale APIs. */
export function formatAdultAmount(
  amountMinor: number,
  currency: string = PROVIDER_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short display label for a category. */
export function categoryLabel(category: Category): string {
  switch (category) {
    case "companionship": return "Companionship";
    case "massage_wellness": return "Massage & wellness";
    case "entertainment": return "Entertainment";
    case "other": return "Other";
  }
}

/** Short state badge for a provider card. */
export function providerBadge(state: ProviderState): string {
  switch (state) {
    case "active": return "Taking bookings";
    case "inactive": return "Not taking bookings";
  }
}

/** Short state badge for a session row. */
export function sessionBadge(state: SessionState): string {
  switch (state) {
    case "requested": return "Requested — waiting for the provider";
    case "confirmed": return "Confirmed";
    case "completed": return "Completed";
    case "declined": return "Declined — refunded";
    case "cancelled": return "Cancelled — refunded";
    case "disputed": return "In dispute";
  }
}

/** The viewer's role on a listing, or null when they are outside it. */
export function providerRole(
  provider: Pick<ProviderWire, "provider">,
  viewerId: string,
): "provider" | null {
  return provider.provider === viewerId ? "provider" : null;
}

/** The viewer's role on a session, or null when not a party. */
export function sessionRole(
  session: Pick<SessionWire, "client">,
  provider: Pick<ProviderWire, "provider">,
  viewerId: string,
): "client" | "provider" | null {
  if (session.client === viewerId) return "client";
  if (provider.provider === viewerId) return "provider";
  return null;
}

/** The deactivate action exists only for the provider while active. */
export function canDeactivateProvider(
  provider: Pick<ProviderWire, "state" | "provider">,
  viewerId: string,
): boolean {
  return provider.state === "active" && provider.provider === viewerId;
}

/** The book action exists only on an active listing the viewer did not
 * list and holds no live booking for. */
export function canBook(
  provider: Pick<ProviderWire, "state" | "provider">,
  viewerLiveSession: boolean,
  viewerId: string,
): boolean {
  return provider.state === "active" && provider.provider !== viewerId
    && !viewerLiveSession;
}

/** The confirm action exists only on a requested session the viewer
 * holds the listing for. */
export function canConfirmSession(
  session: Pick<SessionWire, "state">,
  viewerIsProvider: boolean,
): boolean {
  return session.state === "requested" && viewerIsProvider;
}

/** The decline action exists only on a requested session the viewer
 * holds the listing for. */
export function canDeclineSession(
  session: Pick<SessionWire, "state">,
  viewerIsProvider: boolean,
): boolean {
  return session.state === "requested" && viewerIsProvider;
}

/** The complete action exists only on a confirmed session the viewer
 * booked. */
export function canCompleteSession(
  session: Pick<SessionWire, "state">,
  viewerIsClient: boolean,
): boolean {
  return session.state === "confirmed" && viewerIsClient;
}

/** Either party may dispute a live session; nobody may dispute a
 * closed one. */
export function canDisputeSession(
  session: Pick<SessionWire, "state">,
  viewerIsParty: boolean,
): boolean {
  return (session.state === "requested"
    || session.state === "confirmed") && viewerIsParty;
}

/**
 * The render model for a provider card: the structured rows a surface
 * shows, in order.
 */
export function providerItems(
  provider: Pick<
    ProviderWire,
    "state" | "category" | "rateMinor" | "slotMinutes"
  >,
): Array<{ label: string; value: string }> {
  return [
    { label: "Category", value: categoryLabel(provider.category) },
    { label: "Rate", value: formatAdultAmount(provider.rateMinor) },
    { label: "Slot", value: `${provider.slotMinutes} minutes` },
    { label: "State", value: providerBadge(provider.state) },
  ];
}

/**
 * The render model for a session card: the structured rows a surface
 * shows, in order.
 */
export function sessionItems(
  session: Pick<
    SessionWire, "state" | "agreedMinor" | "slotStart" | "slotMinutes"
  >,
  role: "client" | "provider",
): Array<{ label: string; value: string }> {
  return [
    { label: "State", value: sessionBadge(session.state) },
    { label: role === "client" ? "You pay" : "You earn",
      value: formatAdultAmount(session.agreedMinor) },
    { label: "Slot", value: `${session.slotStart} (${session.slotMinutes} min)` },
  ];
}
