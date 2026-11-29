/**
 * Education (SRS Addendum 001 — AMD-EDU-01..06).
 *
 * Pinned constants cross-checked against db/migrations/0050_education.sql
 * by tests/test_batch80.py — a change here without a matching migration
 * change fails the suite.
 *
 * A verified member lists a course — a title, a category, a total
 * price, a milestone count and a seat capacity — another verified
 * member enrolls: the FULL price moves into an AMD-INN-03 milestone
 * escrow inside the enrolling call (the escrow IS the enrollment), the
 * tutor starts delivery, and the learner confirms one milestone at a
 * time; the last release completes the escrow and the enrollment
 * together. A dispute freezes the escrow for platform moderation — the
 * AMD-ESC-01 four-eyes gate applies unchanged above the pinned
 * threshold — and the lifecycle clocks refund a ghosted enrollment at
 * 168 h and escalate stalled delivery at 30 days. The catalogue row
 * marks education requires_kyc but NOT requires_adult: the definers
 * re-prove KYC standing at use, the vertical gate enforces the member's
 * own choice, and value moves exclusively through the AMD-INN-03 escrow
 * and the AMD-PAY-11 ledger — no new value machinery.
 */

/** AMD-EDU-01: a course price rides the AMD-PAY-05 ceiling. */
export const COURSE_MAX_PRICE_MINOR = 5_000_000;
/** AMD-EDU-01: 1..12 milestones per course (the escrow array bound). */
export const COURSE_MIN_MILESTONES = 1;
export const COURSE_MAX_MILESTONES = 12;
/** AMD-EDU-01: a course seats 1..500. */
export const COURSE_MIN_CAPACITY = 1;
export const COURSE_MAX_CAPACITY = 500;
/** AMD-EDU-05: an unstarted enrollment auto-refunds after 168 h. */
export const ENROLLMENT_START_TTL_SECONDS = 604_800;
/** AMD-EDU-05: an in-progress enrollment escalates to disputed at 30 d. */
export const ENROLLMENT_STALE_SECONDS = 2_592_000;
/** AMD-EDU-01: NGN is the launch currency (AMD-PAY-10). */
export const COURSE_CURRENCY = "NGN";

/** AMD-EDU-01: the course categories. */
export const COURSE_CATEGORIES = [
  "tutoring", "short_course", "exam_prep", "language", "professional",
  "other",
] as const;
export type CourseCategory = (typeof COURSE_CATEGORIES)[number];

/** AMD-EDU-01: the course state machine. */
export const COURSE_STATES = ["open", "closed"] as const;
export type CourseState = (typeof COURSE_STATES)[number];

/** AMD-EDU-02: the enrollment state machine. */
export const ENROLLMENT_STATES = [
  "accepted", "in_progress", "completed", "cancelled", "disputed",
] as const;
export type EnrollmentState = (typeof ENROLLMENT_STATES)[number];

function isRecord(body: unknown): body is Record<string, unknown> {
  return typeof body === "object" && body !== null && !Array.isArray(body);
}

export interface CreateCourseDraft {
  title: string;
  category: CourseCategory;
  priceMinor: number;
  milestones: number;
  capacity: number;
}

/**
 * AMD-EDU-01: {title, category, priceMinor, milestones, capacity} only
 * — the milestone count is the payment cadence the learner sees before
 * enrolling; the definer re-checks every bound.
 */
export function parseCreateCourseBody(
  body: unknown,
): CreateCourseDraft | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 5) return null;
  const { title, category, priceMinor, milestones, capacity } = body;
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return null;
  }
  if (typeof category !== "string"
      || !(COURSE_CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (typeof priceMinor !== "number"
      || !Number.isSafeInteger(priceMinor)
      || priceMinor < 1
      || priceMinor > COURSE_MAX_PRICE_MINOR) {
    return null;
  }
  if (typeof milestones !== "number"
      || !Number.isSafeInteger(milestones)
      || milestones < COURSE_MIN_MILESTONES
      || milestones > COURSE_MAX_MILESTONES) {
    return null;
  }
  if (typeof capacity !== "number"
      || !Number.isSafeInteger(capacity)
      || capacity < COURSE_MIN_CAPACITY
      || capacity > COURSE_MAX_CAPACITY) {
    return null;
  }
  return {
    title,
    category: category as CourseCategory,
    priceMinor,
    milestones,
    capacity,
  };
}

/** AMD-EDU-04: {decision} only — moderation's resolution. */
export function parseEnrollmentResolutionBody(
  body: unknown,
): { decision: "refund" | "release" } | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 1) return null;
  if (body.decision !== "refund" && body.decision !== "release") return null;
  return { decision: body.decision };
}
