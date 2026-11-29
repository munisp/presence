/**
 * Gig work (SRS Addendum 001 — AMD-JOB-01..06): client contract.
 *
 * A verified member posts a gig — a title, a category, a fixed pay and
 * a needed-by time — another verified member accepts it (the POSTER's
 * pay moves into an AMD-PAY-12 hold as work escrow at the moment of
 * acceptance), the worker marks the engagement done, and on completion
 * every engaged engagement pays out to its worker atomically. A
 * cancellation refunds every live engagement in the same atomic
 * statement; a disputed engagement survives completion and waits for
 * platform moderation to refund or release deterministically. The
 * catalogue marks jobs requires_kyc but NOT requires_adult: the gate
 * enforces the member's own choice and the definers re-prove KYC
 * standing at use.
 *
 * The constants and transition tables mirror services/edge/src/jobs.ts,
 * which mirrors db/migrations/0047_jobs.sql; the client test
 * cross-pins all three. The client never decides a transition or an
 * eligibility outcome — it mirrors them so a card can explain its own
 * state; the definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
 */

/** AMD-JOB-01: a gig's pay rides the AMD-PAY-05 ceiling. */
export const JOB_MAX_PAY_MINOR = 5_000_000;
/** AMD-JOB-01: a gig is needed at most 90 days out. */
export const JOB_MAX_LEAD_DAYS = 90;
/** AMD-JOB-06: an open job auto-cancels 30 days after its needed-by. */
export const JOB_AUTOCANCEL_DAYS = 30;
/** AMD-JOB-01: NGN is the launch currency (AMD-PAY-10). */
export const JOB_CURRENCY = "NGN";

/** AMD-JOB-01: the gig categories. */
export const JOB_CATEGORIES = [
  "delivery", "errand", "tutoring", "repairs", "cleaning", "other",
] as const;
export type JobCategory = (typeof JOB_CATEGORIES)[number];

/** AMD-JOB-01: the listing state machine. */
export const JOB_LISTING_STATES = [
  "open", "completed", "cancelled",
] as const;
export type JobListingState = (typeof JOB_LISTING_STATES)[number];

/** AMD-JOB-02: the engagement state machine. */
export const JOB_ENGAGEMENT_STATES = [
  "engaged", "paid", "refunded", "disputed",
] as const;
export type JobEngagementState = (typeof JOB_ENGAGEMENT_STATES)[number];

/**
 * AMD-JOB-01/02: every legal transition — byte-identical to the guard
 * transition tables in the migration.
 */
export const JOB_LISTING_TRANSITIONS: ReadonlyArray<
  readonly [JobListingState, JobListingState]
> = [
  ["open", "completed"],
  ["open", "cancelled"],
];

export const JOB_ENGAGEMENT_TRANSITIONS: ReadonlyArray<
  readonly [JobEngagementState, JobEngagementState]
> = [
  ["engaged", "paid"],
  ["engaged", "refunded"],
  ["engaged", "disputed"],
  ["disputed", "paid"],
  ["disputed", "refunded"],
];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of a job listing row (GET /v1/jobs/...). */
export interface JobListingWire {
  jobId: string;
  poster: string;
  title: string;
  category: JobCategory;
  payMinor: number;
  neededBy: string;
  currency: string;
  state: JobListingState;
  createdAt: string;
  completedAt: string | null;
  cancelledAt: string | null;
}

/** The wire shape of one engagement. */
export interface JobEngagementWire {
  engagementId: string;
  jobId: string;
  worker: string;
  payMinor: number;
  holdId: string | null;
  state: JobEngagementState;
  createdAt: string;
  doneAt: string | null;
  disputedAt: string | null;
  resolvedAt: string | null;
}

/**
 * The wire shape of one job-log entry. `entryId` is a bigserial — it
 * crosses the wire as a string (node-pg int8). `toState` is a listing
 * state or one of the row-level markers (engagement_accepted,
 * engagement_marked_done, engagement_disputed, engagement_refunded,
 * engagement_released).
 */
export interface JobLogWire {
  entryId: string;
  jobId: string;
  engagementId: string | null;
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
export function parseJobListingWire(
  body: unknown,
): JobListingWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 11) return null;
  const {
    jobId, poster, title, category, payMinor, neededBy, currency, state,
    createdAt, completedAt, cancelledAt,
  } = body;
  if (!isUuid(jobId) || !isUuid(poster)) return null;
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return null;
  }
  if (typeof category !== "string"
      || !(JOB_CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (!isMinor(payMinor) || payMinor === 0
      || (payMinor as number) > JOB_MAX_PAY_MINOR) {
    return null;
  }
  if (typeof neededBy !== "string") return null;
  if (currency !== JOB_CURRENCY) return null;
  if (typeof state !== "string"
      || !(JOB_LISTING_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(completedAt) || !isIsoOrNull(cancelledAt)) return null;
  return {
    jobId, poster, title, category: category as JobCategory,
    payMinor: payMinor as number, neededBy, currency,
    state: state as JobListingState, createdAt, completedAt, cancelledAt,
  };
}

/** A wire engagement the client cannot read is dropped, never repaired. */
export function parseJobEngagementWire(
  body: unknown,
): JobEngagementWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 10) return null;
  const {
    engagementId, jobId, worker, payMinor, holdId, state, createdAt,
    doneAt, disputedAt, resolvedAt,
  } = body;
  if (!isUuid(engagementId) || !isUuid(jobId) || !isUuid(worker)) {
    return null;
  }
  if (holdId !== null && !isUuid(holdId)) return null;
  if (!isMinor(payMinor) || payMinor === 0
      || (payMinor as number) > JOB_MAX_PAY_MINOR) {
    return null;
  }
  if (typeof state !== "string"
      || !(JOB_ENGAGEMENT_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(doneAt) || !isIsoOrNull(disputedAt)
      || !isIsoOrNull(resolvedAt)) {
    return null;
  }
  return {
    engagementId, jobId, worker, payMinor: payMinor as number,
    holdId: holdId as string | null, state: state as JobEngagementState,
    createdAt, doneAt, disputedAt, resolvedAt,
  };
}

/** A log entry the client cannot read is dropped, never repaired. */
export function parseJobLogWire(
  body: unknown,
): JobLogWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const { entryId, jobId, engagementId, actor, fromState, toState, at } = body;
  if (typeof entryId !== "string" || !/^[0-9]+$/.test(entryId)) return null;
  if (!isUuid(jobId)) return null;
  if (engagementId !== null && !isUuid(engagementId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && typeof fromState !== "string") return null;
  if (typeof toState !== "string" || toState.length < 1
      || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return {
    entryId, jobId, engagementId: engagementId as string | null,
    actor: actor as string | null, fromState, toState: toState as string,
    at,
  };
}

// ---------------------------------------------------------------------------
// Drafting — the client-known refusals
// ---------------------------------------------------------------------------

export interface CreateJobDraft {
  title: string;
  category: JobCategory;
  payMinor: number;
  neededBy: string;
}

export type CreateJobRefusal =
  "invalid_title" | "invalid_category" | "invalid_pay"
  | "invalid_needed_by";

/**
 * The refusals the client can know before the wire: the bounds of
 * AMD-JOB-01. Eligibility (KYC) is server-side; the definer also
 * rejects a needed-by in the past or more than JOB_MAX_LEAD_DAYS out.
 */
export function buildCreateJobDraft(
  title: string,
  category: string,
  payMinor: number,
  neededBy: string,
): { ok: true; draft: CreateJobDraft } | { ok: false; refusal: CreateJobRefusal } {
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return { ok: false, refusal: "invalid_title" };
  }
  if (!(JOB_CATEGORIES as readonly string[]).includes(category)) {
    return { ok: false, refusal: "invalid_category" };
  }
  if (!Number.isSafeInteger(payMinor) || payMinor < 1
      || payMinor > JOB_MAX_PAY_MINOR) {
    return { ok: false, refusal: "invalid_pay" };
  }
  if (typeof neededBy !== "string" || Number.isNaN(Date.parse(neededBy))) {
    return { ok: false, refusal: "invalid_needed_by" };
  }
  return {
    ok: true,
    draft: {
      title,
      category: category as JobCategory,
      payMinor,
      neededBy,
    },
  };
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦50,000.00 — no locale APIs. */
export function formatJobAmount(
  amountMinor: number,
  currency: string = JOB_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short display label for a gig category. */
export function jobCategoryLabel(category: JobCategory): string {
  switch (category) {
    case "delivery": return "Delivery";
    case "errand": return "Errand";
    case "tutoring": return "Tutoring";
    case "repairs": return "Repairs";
    case "cleaning": return "Cleaning";
    case "other": return "Other";
  }
}

/** Short state badge for a listing card. */
export function jobListingBadge(state: JobListingState): string {
  switch (state) {
    case "open": return "Open — accepting workers";
    case "completed": return "Completed — paid out";
    case "cancelled": return "Cancelled — refunded";
  }
}

/** Short state badge for an engagement row. */
export function jobEngagementBadge(state: JobEngagementState): string {
  switch (state) {
    case "engaged": return "Engaged — pay escrowed";
    case "paid": return "Paid to the worker";
    case "refunded": return "Refunded to the poster";
    case "disputed": return "In dispute";
  }
}

/**
 * The countdown label for an open listing: whole days until the
 * needed-by. Deterministic — the caller passes now.
 */
export function jobNeededByLabel(
  state: JobListingState,
  neededBy: string,
  nowMs: number,
): string | null {
  if (state !== "open") return null;
  const needed = Date.parse(neededBy);
  if (!Number.isFinite(needed)) return null;
  const dayMs = 86_400_000;
  if (nowMs < needed) {
    const days = Math.ceil((needed - nowMs) / dayMs);
    return `Needed in ${days} day${days === 1 ? "" : "s"}`;
  }
  return "Needed-by passed — completes or cancels at the poster's hand";
}

/** The viewer's role on a listing, or null when they are outside it. */
export function jobRole(
  listing: Pick<JobListingWire, "poster">,
  engagements: ReadonlyArray<Pick<JobEngagementWire, "worker">>,
  viewerId: string,
): "poster" | "worker" | null {
  if (listing.poster === viewerId) return "poster";
  if (engagements.some((g) => g.worker === viewerId)) return "worker";
  return null;
}

/** The accept action exists only on an open listing the viewer did not
 * post, with no live engagement yet (v1 is single-worker). */
export function canAcceptJob(
  listing: Pick<JobListingWire, "state" | "poster">,
  jobTaken: boolean,
  viewerId: string,
): boolean {
  return listing.state === "open" && listing.poster !== viewerId
    && !jobTaken;
}

/** The cancel action exists only for the poster while open. */
export function canCancelJob(
  listing: Pick<JobListingWire, "state" | "poster">,
  viewerId: string,
): boolean {
  return listing.state === "open" && listing.poster === viewerId;
}

/** The complete action exists only for the poster while open, once
 * every live engaged engagement is done-stamped. */
export function canCompleteJob(
  listing: Pick<JobListingWire, "state" | "poster">,
  engagements: ReadonlyArray<Pick<JobEngagementWire, "state" | "doneAt">>,
  viewerId: string,
): boolean {
  if (listing.state !== "open" || listing.poster !== viewerId) {
    return false;
  }
  return engagements.every(
    (g) => g.state !== "engaged" || g.doneAt !== null,
  );
}

/** The mark-done action exists only for the worker over an engaged
 * engagement not yet stamped, while the job is open. */
export function canMarkJobDone(
  listing: Pick<JobListingWire, "state">,
  engagement: Pick<JobEngagementWire, "state" | "worker" | "doneAt">,
  viewerId: string,
): boolean {
  return listing.state === "open" && engagement.state === "engaged"
    && engagement.worker === viewerId && engagement.doneAt === null;
}

/** The dispute action exists for EITHER party over an engaged
 * engagement. */
export function canDisputeJob(
  listing: Pick<JobListingWire, "poster">,
  engagement: Pick<JobEngagementWire, "state" | "worker">,
  viewerId: string,
): boolean {
  return engagement.state === "engaged"
    && (engagement.worker === viewerId || listing.poster === viewerId);
}

/**
 * The render model for a listing card: the structured rows a surface
 * shows, in order.
 */
export function jobItems(
  listing: Pick<
    JobListingWire,
    "state" | "title" | "category" | "payMinor" | "neededBy"
  >,
): Array<{ label: string; value: string }> {
  return [
    { label: "Gig", value: listing.title },
    { label: "Category", value: jobCategoryLabel(listing.category) },
    { label: "Pay", value: formatJobAmount(listing.payMinor) },
    { label: "Needed by", value: listing.neededBy },
    { label: "State", value: jobListingBadge(listing.state) },
  ];
}
