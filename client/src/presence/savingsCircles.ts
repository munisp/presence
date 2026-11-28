/**
 * Rotating savings circles (SRS Addendum 001 — AMD-SAV-01..06): client
 * contract.
 *
 * A savings circle (ajo/esusu) is a fixed roster contributing the same
 * amount every round; each round the whole pot pays to one member in slot
 * order until every member has received exactly once. There is no name, no
 * description, no free-text field anywhere — the wire shape has no field
 * that could carry one (FR-87/FR-96/SEC-37 unchanged).
 *
 * The constants and transition tables mirror services/edge/src/savings.ts,
 * which mirrors db/migrations/0042_savings.sql; the client test cross-pins
 * all three. The client never decides a transition or an eligibility
 * outcome — it mirrors them so a card can explain its own state; the
 * definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/** AMD-SAV-01: the membership state machine (append-only roster). */
export const SAVINGS_MEMBER_STATES = ["active", "defaulted"] as const;
export type SavingsMemberState = (typeof SAVINGS_MEMBER_STATES)[number];

/** AMD-SAV-02: the contribution state machine. */
export const SAVINGS_CONTRIBUTION_STATES = [
  "held", "settled", "refunded",
] as const;
export type SavingsContributionState =
  (typeof SAVINGS_CONTRIBUTION_STATES)[number];

/**
 * AMD-SAV-01: every legal circle transition — byte-identical to the
 * savings_circles_guard transition table in the migration.
 */
export const SAVINGS_CIRCLE_TRANSITIONS: ReadonlyArray<
  readonly [SavingsCircleState, SavingsCircleState]
> = [
  ["open", "active"],
  ["open", "cancelled"],
  ["active", "completed"],
  ["active", "disputed"],
  ["disputed", "active"],
  ["disputed", "cancelled"],
  ["disputed", "completed"],
];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of a circle row (GET /v1/savings/circles[...]). */
export interface SavingsCircleWire {
  circleId: string;
  creator: string;
  contributionMinor: number;
  currency: string;
  cadence: SavingsCadence;
  capacity: number;
  memberCount: number;
  currentRound: number | null;
  roundOpenedAt: string | null;
  state: SavingsCircleState;
  createdAt: string;
  startedAt: string | null;
  completedAt: string | null;
  cancelledAt: string | null;
  disputedAt: string | null;
}

/** The wire shape of one roster row. */
export interface SavingsMembershipWire {
  member: string;
  slot: number;
  state: SavingsMemberState;
  joinedAt: string;
}

/** The wire shape of one contribution. */
export interface SavingsContributionWire {
  contributionId: string;
  roundNo: number;
  member: string;
  amountMinor: number;
  holdId: string;
  state: SavingsContributionState;
  createdAt: string;
  settledAt: string | null;
}

/**
 * The wire shape of one circle event. `eventId` is a bigserial — it
 * crosses the wire as a string (node-pg int8). `toState` is a circle
 * state or one of the member-level markers (member_joined, contributed,
 * round_settled).
 */
export interface SavingsEventWire {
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

/**
 * A wire circle the client cannot read is dropped, never repaired: an
 * unknown state or a shape with a free-text field is tampering, not data.
 */
export function parseSavingsCircleWire(body: unknown): SavingsCircleWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 15) return null;
  const {
    circleId, creator, contributionMinor, currency, cadence, capacity,
    memberCount, currentRound, roundOpenedAt, state, createdAt, startedAt,
    completedAt, cancelledAt, disputedAt,
  } = body;
  if (!isUuid(circleId) || !isUuid(creator)) return null;
  if (!isMinor(contributionMinor) || contributionMinor === 0
      || (contributionMinor as number) > SAVINGS_MAX_CONTRIBUTION_MINOR) {
    return null;
  }
  if (currency !== SAVINGS_CURRENCY) return null;
  if (typeof cadence !== "string"
      || !(SAVINGS_CADENCES as readonly string[]).includes(cadence)) {
    return null;
  }
  if (typeof capacity !== "number" || !Number.isSafeInteger(capacity)
      || capacity < SAVINGS_MIN_CAPACITY
      || capacity > SAVINGS_MAX_CAPACITY) return null;
  if (typeof memberCount !== "number" || !Number.isSafeInteger(memberCount)
      || memberCount < 1 || memberCount > capacity) return null;
  if (currentRound !== null
      && (typeof currentRound !== "number"
          || !Number.isSafeInteger(currentRound)
          || currentRound < 1 || currentRound > memberCount)) return null;
  if (!isIsoOrNull(roundOpenedAt)) return null;
  if (typeof state !== "string"
      || !(SAVINGS_CIRCLE_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(startedAt) || !isIsoOrNull(completedAt)
      || !isIsoOrNull(cancelledAt) || !isIsoOrNull(disputedAt)) return null;
  return {
    circleId, creator,
    contributionMinor: contributionMinor as number, currency,
    cadence: cadence as SavingsCadence, capacity, memberCount,
    currentRound, roundOpenedAt,
    state: state as SavingsCircleState,
    createdAt, startedAt, completedAt, cancelledAt, disputedAt,
  };
}

/** A wire roster row the client cannot read is dropped, never repaired. */
export function parseSavingsMembershipWire(
  body: unknown,
): SavingsMembershipWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 4) return null;
  const { member, slot, state, joinedAt } = body;
  if (!isUuid(member)) return null;
  if (typeof slot !== "number" || !Number.isSafeInteger(slot)
      || slot < 1 || slot > SAVINGS_MAX_CAPACITY) return null;
  if (typeof state !== "string"
      || !(SAVINGS_MEMBER_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof joinedAt !== "string") return null;
  return { member, slot, state: state as SavingsMemberState, joinedAt };
}

/** A wire contribution the client cannot read is dropped, never repaired. */
export function parseSavingsContributionWire(
  body: unknown,
): SavingsContributionWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 8) return null;
  const {
    contributionId, roundNo, member, amountMinor, holdId, state,
    createdAt, settledAt,
  } = body;
  if (!isUuid(contributionId) || !isUuid(member) || !isUuid(holdId)) {
    return null;
  }
  if (typeof roundNo !== "number" || !Number.isSafeInteger(roundNo)
      || roundNo < 1) return null;
  if (!isMinor(amountMinor) || amountMinor === 0
      || (amountMinor as number) > SAVINGS_MAX_CONTRIBUTION_MINOR) {
    return null;
  }
  if (typeof state !== "string"
      || !(SAVINGS_CONTRIBUTION_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(settledAt)) return null;
  return {
    contributionId, roundNo, member,
    amountMinor: amountMinor as number, holdId,
    state: state as SavingsContributionState,
    createdAt, settledAt,
  };
}

/** An event wire the client cannot read is dropped, never repaired. */
export function parseSavingsEventWire(body: unknown): SavingsEventWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 5) return null;
  const { eventId, actor, fromState, toState, at } = body;
  if (typeof eventId !== "string" || !/^[0-9]+$/.test(eventId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && (typeof fromState !== "string"
      || !(SAVINGS_CIRCLE_STATES as readonly string[]).includes(fromState))) {
    return null;
  }
  if (typeof toState !== "string" || toState.length < 1 || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return { eventId, actor, fromState, toState: toState as string, at };
}

// ---------------------------------------------------------------------------
// Rotation helpers — the deterministic ajo/esusu maths (AMD-SAV-03)
// ---------------------------------------------------------------------------

/** The pot one round pays out: contribution × the full roster size. */
export function potMinor(contributionMinor: number, capacity: number): number {
  if (!Number.isSafeInteger(contributionMinor) || contributionMinor <= 0
      || contributionMinor > SAVINGS_MAX_CONTRIBUTION_MINOR
      || !Number.isSafeInteger(capacity)
      || capacity < SAVINGS_MIN_CAPACITY
      || capacity > SAVINGS_MAX_CAPACITY) {
    return 0;
  }
  return contributionMinor * capacity;
}

/** The slot a round pays to — payout order IS round order. */
export function payoutSlotForRound(round: number): number {
  if (!Number.isSafeInteger(round) || round < 1
      || round > SAVINGS_MAX_CAPACITY) {
    return 0;
  }
  return round;
}

/** The round the viewer's slot pays out in (their "receive" turn). */
export function receiveRoundForSlot(slot: number): number {
  if (!Number.isSafeInteger(slot) || slot < 1
      || slot > SAVINGS_MAX_CAPACITY) {
    return 0;
  }
  return slot;
}

/** The member who receives a round, from the roster. */
export function recipientForRound(
  members: ReadonlyArray<Pick<SavingsMembershipWire, "member" | "slot">>,
  round: number,
): string | null {
  const hit = members.find((m) => m.slot === round);
  return hit ? hit.member : null;
}

/** AMD-SAV-05: the stall window for a cadence, in seconds. */
export function roundWindowSeconds(cadence: SavingsCadence): number {
  return cadence === "weekly"
    ? SAVINGS_WEEKLY_ROUND_SECONDS
    : SAVINGS_MONTHLY_ROUND_SECONDS;
}

// ---------------------------------------------------------------------------
// Circle drafting (AMD-SAV-01) — the client-known refusals
// ---------------------------------------------------------------------------

export interface SavingsCircleDraft {
  contributionMinor: number;
  cadence: SavingsCadence;
  capacity: number;
}

export type SavingsCreateRefusal =
  | "invalid_amount"
  | "invalid_cadence"
  | "invalid_capacity";

/**
 * The refusals the client can know before the wire: the contribution rides
 * the AMD-PAY-05 ceiling, the cadence is one of the two, the capacity fits
 * the roster bounds. KYC and wallet standing are server-side — the client
 * cannot know them.
 */
export function buildSavingsCircleDraft(
  contributionMinor: number,
  cadence: string,
  capacity: number,
): { ok: true; draft: SavingsCircleDraft } | { ok: false; refusal: SavingsCreateRefusal } {
  if (!Number.isSafeInteger(contributionMinor) || contributionMinor <= 0
      || contributionMinor > SAVINGS_MAX_CONTRIBUTION_MINOR) {
    return { ok: false, refusal: "invalid_amount" };
  }
  if (!(SAVINGS_CADENCES as readonly string[]).includes(cadence)) {
    return { ok: false, refusal: "invalid_cadence" };
  }
  if (!Number.isSafeInteger(capacity) || capacity < SAVINGS_MIN_CAPACITY
      || capacity > SAVINGS_MAX_CAPACITY) {
    return { ok: false, refusal: "invalid_capacity" };
  }
  return {
    ok: true,
    draft: {
      contributionMinor,
      cadence: cadence as SavingsCadence,
      capacity,
    },
  };
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦50,000.00 — no locale APIs. */
export function formatSavingsAmount(
  amountMinor: number,
  currency: string = SAVINGS_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short state badge for a circle card. */
export function savingsCircleBadge(state: SavingsCircleState): string {
  switch (state) {
    case "open": return "Open — members can join";
    case "active": return "Running";
    case "completed": return "Completed";
    case "cancelled": return "Cancelled";
    case "disputed": return "In dispute";
  }
}

/** The viewer's role on a circle, or null when they are not a member. */
export function savingsRole(
  circle: Pick<SavingsCircleWire, "creator">,
  viewerId: string,
): "creator" | "member" | null {
  return circle.creator === viewerId ? "creator" : "member";
}

/** The viewer's roster row, or null when they are not on it. */
export function viewerMembership(
  members: ReadonlyArray<Pick<SavingsMembershipWire, "member" | "slot" | "state">>,
  viewerId: string,
): { slot: number; state: SavingsMemberState } | null {
  const hit = members.find((m) => m.member === viewerId);
  return hit ? { slot: hit.slot, state: hit.state } : null;
}

/** The join action exists only on an open circle the viewer is outside. */
export function canJoinSavings(
  state: SavingsCircleState,
  viewerIsMember: boolean,
  memberCount: number,
  capacity: number,
): boolean {
  return state === "open" && !viewerIsMember && memberCount < capacity;
}

/** The start action exists only on a full open circle the viewer created. */
export function canStartSavings(
  state: SavingsCircleState,
  viewerIsCreator: boolean,
  memberCount: number,
  capacity: number,
): boolean {
  return state === "open" && viewerIsCreator && memberCount === capacity;
}

/** The contribute action exists only on an active circle for an active
 * member who has not yet put in for the current round. */
export function canContributeSavings(
  state: SavingsCircleState,
  membership: { state: SavingsMemberState } | null,
  alreadyContributed: boolean,
): boolean {
  return state === "active" && membership !== null
    && membership.state === "active" && !alreadyContributed;
}

/** The settle action exists on an active circle for any active member once
 * every active member holds a contribution for the current round. */
export function canSettleSavings(
  state: SavingsCircleState,
  membership: { state: SavingsMemberState } | null,
  heldThisRound: number,
  activeMembers: number,
): boolean {
  return state === "active" && membership !== null
    && membership.state === "active"
    && heldThisRound >= activeMembers && activeMembers > 0;
}

/** Any member may dispute an active circle; nobody may dispute a closed one. */
export function canDisputeSavings(
  state: SavingsCircleState,
  viewerIsMember: boolean,
): boolean {
  return state === "active" && viewerIsMember;
}

/**
 * The render model for a circle card: the structured rows a surface
 * shows, in order. No free text exists to render (FR-96/SEC-37).
 */
export function savingsCircleItems(
  circle: Pick<SavingsCircleWire, "state" | "contributionMinor" | "capacity"
                | "memberCount" | "currentRound" | "cadence">,
): Array<{ label: string; value: string }> {
  const items: Array<{ label: string; value: string }> = [
    { label: "State", value: savingsCircleBadge(circle.state) },
    { label: "Each round", value: formatSavingsAmount(circle.contributionMinor) },
    { label: "Pot", value: formatSavingsAmount(
        potMinor(circle.contributionMinor, circle.capacity)) },
    { label: "Roster", value: `${circle.memberCount} of ${circle.capacity} members` },
    { label: "Cadence", value: circle.cadence === "weekly" ? "Weekly" : "Monthly" },
  ];
  if (circle.state === "active" && circle.currentRound !== null) {
    items.push({
      label: "Round",
      value: `${circle.currentRound} of ${circle.memberCount}`,
    });
  }
  return items;
}
