/**
 * Health (SRS Addendum 001 — AMD-HEA-01..06): client contract.
 *
 * A verified adult member lists as a clinician — a headline, a
 * governed specialty, a consultation fee and a slot length — another
 * verified adult member books a slot: the FULL fee moves into an
 * AMD-INN-03 single-milestone escrow inside the booking call (the
 * escrow IS the appointment), the clinician confirms the booking, and
 * the patient completes it after the visit; the single release
 * completes the escrow and the appointment together. A dispute
 * freezes the escrow for platform moderation; the lifecycle clocks
 * decline a ghosted booking whose slot has passed and escalate a
 * confirmed appointment 72 hours past its slot. The surface is
 * privacy-hardened by schema (AMD-VXT-03): no medical records, no
 * consultation content, no reason, no notes — the only content of a
 * booking is a timestamp. The catalogue marks health requires_kyc AND
 * requires_adult: the gate enforces the member's own choice and the
 * definers re-prove both standings on BOTH sides at booking.
 *
 * The constants and transition tables mirror
 * services/edge/src/health.ts, which mirrors
 * db/migrations/0051_health.sql; the client test cross-pins all
 * three. The client never decides a transition or an eligibility
 * outcome — it mirrors them so a card can explain its own state; the
 * definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/**
 * AMD-HEA-01/02: every legal transition — byte-identical to the guard
 * transition tables in the migration.
 */
export const PROVIDER_TRANSITIONS: ReadonlyArray<
  readonly [ProviderState, ProviderState]
> = [
  ["active", "inactive"],
];

export const APPOINTMENT_TRANSITIONS: ReadonlyArray<
  readonly [AppointmentState, AppointmentState]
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

/** The wire shape of a provider row (GET /v1/health/providers/...). */
export interface ProviderWire {
  providerId: string;
  clinician: string;
  headline: string;
  specialty: Specialty;
  feeMinor: number;
  slotMinutes: number;
  currency: string;
  state: ProviderState;
  createdAt: string;
  deactivatedAt: string | null;
}

/** The wire shape of one appointment. */
export interface AppointmentWire {
  appointmentId: string;
  providerId: string;
  patient: string;
  agreedMinor: number;
  slotStart: string;
  slotMinutes: number;
  escrowId: string;
  state: AppointmentState;
  createdAt: string;
  confirmedAt: string | null;
  declinedAt: string | null;
  disputedAt: string | null;
  completedAt: string | null;
  cancelledAt: string | null;
}

/**
 * The wire shape of one health-log entry. `entryId` is a bigserial —
 * it crosses the wire as a string (node-pg int8).
 */
export interface HealthLogWire {
  entryId: string;
  providerId: string;
  appointmentId: string | null;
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
  if (keys.length !== 10) return null;
  const {
    providerId, clinician, headline, specialty, feeMinor, slotMinutes,
    currency, state, createdAt, deactivatedAt,
  } = body;
  if (!isUuid(providerId) || !isUuid(clinician)) return null;
  if (typeof headline !== "string" || headline.length < 1
      || headline.length > 120) {
    return null;
  }
  if (typeof specialty !== "string"
      || !(SPECIALTIES as readonly string[]).includes(specialty)) {
    return null;
  }
  if (!isMinor(feeMinor) || feeMinor === 0
      || (feeMinor as number) > PROVIDER_MAX_FEE_MINOR) {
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
    providerId, clinician, headline, specialty: specialty as Specialty,
    feeMinor: feeMinor as number, slotMinutes, currency,
    state: state as ProviderState, createdAt, deactivatedAt,
  };
}

/** A wire appointment the client cannot read is dropped, never repaired. */
export function parseAppointmentWire(body: unknown): AppointmentWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 14) return null;
  const {
    appointmentId, providerId, patient, agreedMinor, slotStart,
    slotMinutes, escrowId, state, createdAt, confirmedAt, declinedAt,
    disputedAt, completedAt, cancelledAt,
  } = body;
  if (!isUuid(appointmentId) || !isUuid(providerId) || !isUuid(escrowId)) {
    return null;
  }
  if (!isUuid(patient)) return null;
  if (!isMinor(agreedMinor) || agreedMinor === 0
      || (agreedMinor as number) > PROVIDER_MAX_FEE_MINOR) {
    return null;
  }
  if (typeof slotStart !== "string") return null;
  if (typeof slotMinutes !== "number" || !Number.isSafeInteger(slotMinutes)
      || slotMinutes < SLOT_MIN_MINUTES
      || slotMinutes > SLOT_MAX_MINUTES) {
    return null;
  }
  if (typeof state !== "string"
      || !(APPOINTMENT_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(confirmedAt) || !isIsoOrNull(declinedAt)
      || !isIsoOrNull(disputedAt) || !isIsoOrNull(completedAt)
      || !isIsoOrNull(cancelledAt)) {
    return null;
  }
  return {
    appointmentId, providerId, patient, agreedMinor: agreedMinor as number,
    slotStart, slotMinutes, escrowId, state: state as AppointmentState,
    createdAt, confirmedAt, declinedAt, disputedAt, completedAt,
    cancelledAt,
  };
}

/** A log entry the client cannot read is dropped, never repaired. */
export function parseHealthLogWire(body: unknown): HealthLogWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const { entryId, providerId, appointmentId, actor, fromState, toState, at } = body;
  if (typeof entryId !== "string" || !/^[0-9]+$/.test(entryId)) return null;
  if (!isUuid(providerId)) return null;
  if (appointmentId !== null && !isUuid(appointmentId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && typeof fromState !== "string") return null;
  if (typeof toState !== "string" || toState.length < 1
      || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return {
    entryId, providerId, appointmentId: appointmentId as string | null,
    actor: actor as string | null, fromState, toState: toState as string,
    at,
  };
}

// ---------------------------------------------------------------------------
// Drafting — the client-known refusals
// ---------------------------------------------------------------------------

export interface CreateProviderDraft {
  headline: string;
  specialty: Specialty;
  feeMinor: number;
  slotMinutes: number;
}

export type CreateProviderRefusal =
  "invalid_headline" | "invalid_specialty" | "invalid_fee"
  | "invalid_slot_minutes";

/**
 * The refusals the client can know before the wire: the bounds of
 * AMD-HEA-01. Eligibility (KYC and age) is server-side; the definer
 * re-checks every bound.
 */
export function buildCreateProviderDraft(
  headline: string,
  specialty: string,
  feeMinor: number,
  slotMinutes: number,
): { ok: true; draft: CreateProviderDraft } | { ok: false; refusal: CreateProviderRefusal } {
  if (typeof headline !== "string" || headline.length < 1
      || headline.length > 120) {
    return { ok: false, refusal: "invalid_headline" };
  }
  if (!(SPECIALTIES as readonly string[]).includes(specialty)) {
    return { ok: false, refusal: "invalid_specialty" };
  }
  if (!Number.isSafeInteger(feeMinor) || feeMinor < 1
      || feeMinor > PROVIDER_MAX_FEE_MINOR) {
    return { ok: false, refusal: "invalid_fee" };
  }
  if (!Number.isSafeInteger(slotMinutes)
      || slotMinutes < SLOT_MIN_MINUTES
      || slotMinutes > SLOT_MAX_MINUTES) {
    return { ok: false, refusal: "invalid_slot_minutes" };
  }
  return {
    ok: true,
    draft: {
      headline,
      specialty: specialty as Specialty,
      feeMinor,
      slotMinutes,
    },
  };
}

export type BookAppointmentRefusal = "invalid_slot";

/**
 * The booking window the client can know before the wire (AMD-HEA-02):
 * a slot at least one hour ahead and at most thirty days out. The
 * definer re-checks against its own clock.
 */
export function buildBookAppointmentDraft(
  slotStart: string,
  nowEpochSeconds: number,
): { ok: true; draft: { slotStart: string } } | { ok: false; refusal: BookAppointmentRefusal } {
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
export function formatHealthAmount(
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

/** Short display label for a specialty. */
export function specialtyLabel(specialty: Specialty): string {
  switch (specialty) {
    case "general_practice": return "General practice";
    case "mental_health": return "Mental health";
    case "sexual_health": return "Sexual health";
    case "dermatology": return "Dermatology";
    case "nutrition": return "Nutrition";
    case "physiotherapy": return "Physiotherapy";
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

/** Short state badge for an appointment row. */
export function appointmentBadge(state: AppointmentState): string {
  switch (state) {
    case "requested": return "Requested — waiting for the clinician";
    case "confirmed": return "Confirmed";
    case "completed": return "Completed";
    case "declined": return "Declined — refunded";
    case "cancelled": return "Cancelled — refunded";
    case "disputed": return "In dispute";
  }
}

/** The viewer's role on a listing, or null when they are outside it. */
export function providerRole(
  provider: Pick<ProviderWire, "clinician">,
  viewerId: string,
): "clinician" | null {
  return provider.clinician === viewerId ? "clinician" : null;
}

/** The viewer's role on an appointment, or null when not a party. */
export function appointmentRole(
  appointment: Pick<AppointmentWire, "patient">,
  provider: Pick<ProviderWire, "clinician">,
  viewerId: string,
): "patient" | "clinician" | null {
  if (appointment.patient === viewerId) return "patient";
  if (provider.clinician === viewerId) return "clinician";
  return null;
}

/** The deactivate action exists only for the clinician while active. */
export function canDeactivateProvider(
  provider: Pick<ProviderWire, "state" | "clinician">,
  viewerId: string,
): boolean {
  return provider.state === "active" && provider.clinician === viewerId;
}

/** The book action exists only on an active listing the viewer did not
 * list and holds no live booking for. */
export function canBook(
  provider: Pick<ProviderWire, "state" | "clinician">,
  viewerLiveAppointment: boolean,
  viewerId: string,
): boolean {
  return provider.state === "active" && provider.clinician !== viewerId
    && !viewerLiveAppointment;
}

/** The confirm action exists only on a requested appointment the
 * viewer holds the listing for. */
export function canConfirmAppointment(
  appointment: Pick<AppointmentWire, "state">,
  viewerIsClinician: boolean,
): boolean {
  return appointment.state === "requested" && viewerIsClinician;
}

/** The decline action exists only on a requested appointment the
 * viewer holds the listing for. */
export function canDeclineAppointment(
  appointment: Pick<AppointmentWire, "state">,
  viewerIsClinician: boolean,
): boolean {
  return appointment.state === "requested" && viewerIsClinician;
}

/** The complete action exists only on a confirmed appointment the
 * viewer booked. */
export function canCompleteAppointment(
  appointment: Pick<AppointmentWire, "state">,
  viewerIsPatient: boolean,
): boolean {
  return appointment.state === "confirmed" && viewerIsPatient;
}

/** Either party may dispute a live appointment; nobody may dispute a
 * closed one. */
export function canDisputeAppointment(
  appointment: Pick<AppointmentWire, "state">,
  viewerIsParty: boolean,
): boolean {
  return (appointment.state === "requested"
    || appointment.state === "confirmed") && viewerIsParty;
}

/**
 * The render model for a provider card: the structured rows a surface
 * shows, in order.
 */
export function providerItems(
  provider: Pick<
    ProviderWire,
    "state" | "headline" | "specialty" | "feeMinor" | "slotMinutes"
  >,
): Array<{ label: string; value: string }> {
  return [
    { label: "Clinician", value: provider.headline },
    { label: "Specialty", value: specialtyLabel(provider.specialty) },
    { label: "Fee", value: formatHealthAmount(provider.feeMinor) },
    { label: "Slot", value: `${provider.slotMinutes} minutes` },
    { label: "State", value: providerBadge(provider.state) },
  ];
}

/**
 * The render model for an appointment card: the structured rows a
 * surface shows, in order.
 */
export function appointmentItems(
  appointment: Pick<
    AppointmentWire, "state" | "agreedMinor" | "slotStart" | "slotMinutes"
  >,
  role: "patient" | "clinician",
): Array<{ label: string; value: string }> {
  return [
    { label: "State", value: appointmentBadge(appointment.state) },
    { label: role === "patient" ? "You pay" : "You earn",
      value: formatHealthAmount(appointment.agreedMinor) },
    { label: "Slot", value: `${appointment.slotStart} (${appointment.slotMinutes} min)` },
  ];
}
