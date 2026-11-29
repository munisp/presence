/**
 * Gig work (SRS Addendum 001 — AMD-JOB-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0047_jobs.sql
 * by tests/test_batch77.py — a change here without a matching migration
 * change fails the suite.
 *
 * A verified member posts a gig — a title, a category, a fixed pay and
 * a needed-by time — another verified member accepts it (the POSTER's
 * pay moves into an AMD-PAY-12 hold as work escrow at the moment of
 * acceptance), the worker marks the engagement done, and on completion
 * every engaged engagement pays out to its worker atomically inside
 * the AMD-PAY-15 settlement gate. A cancellation refunds every live
 * engagement in the same atomic statement; a disputed engagement
 * survives completion and waits for platform moderation to refund or
 * release deterministically. The catalogue row marks jobs requires_kyc
 * but NOT requires_adult: the definers re-prove KYC standing at use,
 * the vertical gate enforces the member's own choice, and value moves
 * exclusively through the hold and the AMD-PAY-11 ledger — no new
 * value machinery.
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

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface CreateJobDraft {
  title: string;
  category: JobCategory;
  payMinor: number;
  neededBy: string;
}

/**
 * AMD-JOB-01: {title, category, payMinor, neededBy} only — neededBy is
 * an ISO timestamp; the definer rejects a needed-by in the past or more
 * than JOB_MAX_LEAD_DAYS out.
 */
export function parseCreateJobBody(
  body: unknown,
): CreateJobDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 4) return null;
  const { title, category, payMinor, neededBy } = body;
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return null;
  }
  if (typeof category !== "string"
      || !(JOB_CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (typeof payMinor !== "number"
      || !Number.isSafeInteger(payMinor)
      || payMinor < 1
      || payMinor > JOB_MAX_PAY_MINOR) {
    return null;
  }
  if (typeof neededBy !== "string" || Number.isNaN(Date.parse(neededBy))) {
    return null;
  }
  return {
    title,
    category: category as JobCategory,
    payMinor,
    neededBy,
  };
}

/** AMD-JOB-05: {decision} only — moderation's resolution. */
export function parseJobResolutionBody(
  body: unknown,
): { decision: "refund" | "release" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "refund" && body.decision !== "release") return null;
  return { decision: body.decision };
}
