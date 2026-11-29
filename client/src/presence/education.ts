/**
 * Education (SRS Addendum 001 — AMD-EDU-01..06): client contract.
 *
 * A verified member lists a course — a title, a category, a total
 * price, a milestone count and a seat capacity — another
 * verified member enrolls: the FULL price moves into an AMD-INN-03
 * milestone escrow inside the enrolling call (the escrow IS the
 * enrollment), the tutor starts delivery, and the learner confirms one
 * milestone at a time; the last release completes the escrow and the
 * enrollment together. A dispute freezes the escrow for platform
 * moderation; the lifecycle clocks refund a ghosted enrollment at
 * 168 h and escalate stalled delivery at 30 days. The catalogue marks
 * education requires_kyc but NOT requires_adult: the gate enforces the
 * member's own choice and the definers re-prove KYC standing at use.
 *
 * The constants and transition tables mirror
 * services/edge/src/education.ts, which mirrors
 * db/migrations/0050_education.sql; the client test cross-pins all
 * three. The client never decides a transition or an eligibility
 * outcome — it mirrors them so a card can explain its own state; the
 * definer is the only authority.
 *
 * Framework-free by design: pure TypeScript, no imports, so the unit
 * tests run under plain node --test.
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

/**
 * AMD-EDU-01/02: every legal transition — byte-identical to the guard
 * transition tables in the migration.
 */
export const COURSE_TRANSITIONS: ReadonlyArray<
  readonly [CourseState, CourseState]
> = [
  ["open", "closed"],
];

export const ENROLLMENT_TRANSITIONS: ReadonlyArray<
  readonly [EnrollmentState, EnrollmentState]
> = [
  ["accepted", "in_progress"],
  ["accepted", "cancelled"],
  ["accepted", "disputed"],
  ["in_progress", "completed"],
  ["in_progress", "disputed"],
  ["disputed", "completed"],
  ["disputed", "cancelled"],
];

// ---------------------------------------------------------------------------
// Wire shapes (fail closed)
// ---------------------------------------------------------------------------

/** The wire shape of a course row (GET /v1/education/courses/...). */
export interface CourseWire {
  courseId: string;
  tutor: string;
  title: string;
  category: CourseCategory;
  priceMinor: number;
  milestones: number;
  capacity: number;
  currency: string;
  state: CourseState;
  createdAt: string;
  closedAt: string | null;
}

/** The wire shape of one enrollment. */
export interface EnrollmentWire {
  enrollmentId: string;
  courseId: string;
  learner: string;
  agreedMinor: number;
  milestones: number;
  escrowId: string;
  state: EnrollmentState;
  createdAt: string;
  startedAt: string | null;
  disputedAt: string | null;
  completedAt: string | null;
  cancelledAt: string | null;
}

/**
 * The wire shape of one edu-log entry. `entryId` is a bigserial — it
 * crosses the wire as a string (node-pg int8). `toState` is a course or
 * enrollment state or "milestone_confirmed" (the log records milestone
 * releases inside in_progress).
 */
export interface EduLogWire {
  entryId: string;
  courseId: string;
  enrollmentId: string | null;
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

/** A wire course the client cannot read is dropped, never repaired. */
export function parseCourseWire(body: unknown): CourseWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 11) return null;
  const {
    courseId, tutor, title, category, priceMinor, milestones, capacity,
    currency, state, createdAt, closedAt,
  } = body;
  if (!isUuid(courseId) || !isUuid(tutor)) return null;
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return null;
  }
  if (typeof category !== "string"
      || !(COURSE_CATEGORIES as readonly string[]).includes(category)) {
    return null;
  }
  if (!isMinor(priceMinor) || priceMinor === 0
      || (priceMinor as number) > COURSE_MAX_PRICE_MINOR) {
    return null;
  }
  if (typeof milestones !== "number" || !Number.isSafeInteger(milestones)
      || milestones < COURSE_MIN_MILESTONES
      || milestones > COURSE_MAX_MILESTONES) {
    return null;
  }
  if (typeof capacity !== "number" || !Number.isSafeInteger(capacity)
      || capacity < COURSE_MIN_CAPACITY
      || capacity > COURSE_MAX_CAPACITY) {
    return null;
  }
  if (currency !== COURSE_CURRENCY) return null;
  if (typeof state !== "string"
      || !(COURSE_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(closedAt)) return null;
  return {
    courseId, tutor, title, category: category as CourseCategory,
    priceMinor: priceMinor as number, milestones, capacity, currency,
    state: state as CourseState, createdAt, closedAt,
  };
}

/** A wire enrollment the client cannot read is dropped, never repaired. */
export function parseEnrollmentWire(body: unknown): EnrollmentWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 12) return null;
  const {
    enrollmentId, courseId, learner, agreedMinor, milestones, escrowId,
    state, createdAt, startedAt, disputedAt, completedAt, cancelledAt,
  } = body;
  if (!isUuid(enrollmentId) || !isUuid(courseId) || !isUuid(escrowId)) {
    return null;
  }
  if (!isUuid(learner)) return null;
  if (!isMinor(agreedMinor) || agreedMinor === 0
      || (agreedMinor as number) > COURSE_MAX_PRICE_MINOR) {
    return null;
  }
  if (typeof milestones !== "number" || !Number.isSafeInteger(milestones)
      || milestones < COURSE_MIN_MILESTONES
      || milestones > COURSE_MAX_MILESTONES) {
    return null;
  }
  if (typeof state !== "string"
      || !(ENROLLMENT_STATES as readonly string[]).includes(state)) {
    return null;
  }
  if (typeof createdAt !== "string") return null;
  if (!isIsoOrNull(startedAt) || !isIsoOrNull(disputedAt)
      || !isIsoOrNull(completedAt) || !isIsoOrNull(cancelledAt)) {
    return null;
  }
  return {
    enrollmentId, courseId, learner, agreedMinor: agreedMinor as number,
    milestones, escrowId, state: state as EnrollmentState, createdAt,
    startedAt, disputedAt, completedAt, cancelledAt,
  };
}

/** A log entry the client cannot read is dropped, never repaired. */
export function parseEduLogWire(body: unknown): EduLogWire | null {
  if (!isRecord(body)) return null;
  const keys = Object.keys(body);
  if (keys.length !== 7) return null;
  const { entryId, courseId, enrollmentId, actor, fromState, toState, at } = body;
  if (typeof entryId !== "string" || !/^[0-9]+$/.test(entryId)) return null;
  if (!isUuid(courseId)) return null;
  if (enrollmentId !== null && !isUuid(enrollmentId)) return null;
  if (actor !== null && !isUuid(actor)) return null;
  if (fromState !== null && typeof fromState !== "string") return null;
  if (typeof toState !== "string" || toState.length < 1
      || toState.length > 32) {
    return null;
  }
  if (typeof at !== "string") return null;
  return {
    entryId, courseId, enrollmentId: enrollmentId as string | null,
    actor: actor as string | null, fromState, toState: toState as string,
    at,
  };
}

// ---------------------------------------------------------------------------
// Drafting — the client-known refusals
// ---------------------------------------------------------------------------

export interface CreateCourseDraft {
  title: string;
  category: CourseCategory;
  priceMinor: number;
  milestones: number;
  capacity: number;
}

export type CreateCourseRefusal =
  "invalid_title" | "invalid_category" | "invalid_price"
  | "invalid_milestones" | "invalid_capacity";

/**
 * The refusals the client can know before the wire: the bounds of
 * AMD-EDU-01. Eligibility (KYC) is server-side; the definer re-checks
 * every bound.
 */
export function buildCreateCourseDraft(
  title: string,
  category: string,
  priceMinor: number,
  milestones: number,
  capacity: number,
): { ok: true; draft: CreateCourseDraft } | { ok: false; refusal: CreateCourseRefusal } {
  if (typeof title !== "string" || title.length < 1 || title.length > 120) {
    return { ok: false, refusal: "invalid_title" };
  }
  if (!(COURSE_CATEGORIES as readonly string[]).includes(category)) {
    return { ok: false, refusal: "invalid_category" };
  }
  if (!Number.isSafeInteger(priceMinor) || priceMinor < 1
      || priceMinor > COURSE_MAX_PRICE_MINOR) {
    return { ok: false, refusal: "invalid_price" };
  }
  if (!Number.isSafeInteger(milestones)
      || milestones < COURSE_MIN_MILESTONES
      || milestones > COURSE_MAX_MILESTONES) {
    return { ok: false, refusal: "invalid_milestones" };
  }
  if (!Number.isSafeInteger(capacity) || capacity < COURSE_MIN_CAPACITY
      || capacity > COURSE_MAX_CAPACITY) {
    return { ok: false, refusal: "invalid_capacity" };
  }
  return {
    ok: true,
    draft: {
      title,
      category: category as CourseCategory,
      priceMinor,
      milestones,
      capacity,
    },
  };
}

/**
 * The milestone schedule the definer builds: an even split, the last
 * milestone absorbing the remainder, so the parts always sum to the
 * agreed total. Byte-identical to the enroll_course loop.
 */
export function courseMilestoneAmounts(
  priceMinor: number,
  milestones: number,
): number[] {
  if (!Number.isSafeInteger(priceMinor) || priceMinor <= 0
      || priceMinor > COURSE_MAX_PRICE_MINOR
      || !Number.isSafeInteger(milestones)
      || milestones < COURSE_MIN_MILESTONES
      || milestones > COURSE_MAX_MILESTONES) {
    return [];
  }
  const base = Math.floor(priceMinor / milestones);
  const out: number[] = [];
  for (let i = 1; i <= milestones; i += 1) {
    out.push(i === milestones ? priceMinor - base * (milestones - 1) : base);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Formatting, badges, action rules
// ---------------------------------------------------------------------------

/** Deterministic NGN formatting: ₦50,000.00 — no locale APIs. */
export function formatCourseAmount(
  amountMinor: number,
  currency: string = COURSE_CURRENCY,
): string {
  const sign = amountMinor < 0 ? "-" : "";
  const abs = Math.abs(amountMinor);
  const naira = Math.floor(abs / 100);
  const kobo = String(abs % 100).padStart(2, "0");
  const grouped = String(naira).replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return `${sign}₦${grouped}.${kobo}`;
}

/** Short display label for a course category. */
export function courseCategoryLabel(category: CourseCategory): string {
  switch (category) {
    case "tutoring": return "Tutoring";
    case "short_course": return "Short course";
    case "exam_prep": return "Exam prep";
    case "language": return "Language";
    case "professional": return "Professional";
    case "other": return "Other";
  }
}

/** Short state badge for a course card. */
export function courseBadge(state: CourseState): string {
  switch (state) {
    case "open": return "Open — enrolling";
    case "closed": return "Closed — no new seats";
  }
}

/** Short state badge for an enrollment row. */
export function enrollmentBadge(state: EnrollmentState): string {
  switch (state) {
    case "accepted": return "Enrolled — waiting for the tutor";
    case "in_progress": return "In progress";
    case "completed": return "Completed";
    case "cancelled": return "Cancelled";
    case "disputed": return "In dispute";
  }
}

/** The viewer's role on a course, or null when they are outside it. */
export function courseRole(
  course: Pick<CourseWire, "tutor">,
  viewerId: string,
): "tutor" | null {
  return course.tutor === viewerId ? "tutor" : null;
}

/** The viewer's role on an enrollment, or null when not a party. */
export function enrollmentRole(
  enrollment: Pick<EnrollmentWire, "learner">,
  course: Pick<CourseWire, "tutor">,
  viewerId: string,
): "learner" | "tutor" | null {
  if (enrollment.learner === viewerId) return "learner";
  if (course.tutor === viewerId) return "tutor";
  return null;
}

/**
 * The next milestone awaiting confirmation, derived from the log: the
 * count of milestone_confirmed entries plus one, or null when every
 * milestone is released. The enrollment row alone does not carry
 * per-milestone state (it lives in the escrow). A completed
 * enrollment's final release arrived as the "completed" entry, not a
 * milestone_confirmed — the state check covers that.
 */
export function nextEnrollmentMilestone(
  enrollment: Pick<EnrollmentWire, "milestones" | "state">,
  log: ReadonlyArray<Pick<EduLogWire, "enrollmentId" | "toState">>,
  enrollmentId: string,
): number | null {
  if (enrollment.state === "completed" || enrollment.state === "cancelled") {
    return null;
  }
  const confirmed = log.filter(
    (e) => e.enrollmentId === enrollmentId
      && e.toState === "milestone_confirmed",
  ).length;
  if (confirmed >= enrollment.milestones) return null;
  return confirmed + 1;
}

/** The close action exists only for the tutor while open. */
export function canCloseCourse(
  course: Pick<CourseWire, "state" | "tutor">,
  viewerId: string,
): boolean {
  return course.state === "open" && course.tutor === viewerId;
}

/** The enroll action exists only on an open course the viewer did not
 * list and holds no live enrollment for. */
export function canEnroll(
  course: Pick<CourseWire, "state" | "tutor">,
  viewerLiveEnrollment: boolean,
  viewerId: string,
): boolean {
  return course.state === "open" && course.tutor !== viewerId
    && !viewerLiveEnrollment;
}

/** The start action exists only on an accepted enrollment the viewer tutors. */
export function canStartEnrollment(
  enrollment: Pick<EnrollmentWire, "state">,
  viewerIsTutor: boolean,
): boolean {
  return enrollment.state === "accepted" && viewerIsTutor;
}

/** The confirm action exists only on an in-progress enrollment the
 * viewer enrolled in, while a milestone remains. */
export function canConfirmEnrollmentMilestone(
  enrollment: Pick<EnrollmentWire, "state">,
  viewerIsLearner: boolean,
  next: number | null,
): boolean {
  return enrollment.state === "in_progress" && viewerIsLearner
    && next !== null;
}

/** Either party may dispute a live enrollment; nobody may dispute a
 * closed one. */
export function canDisputeEnrollment(
  enrollment: Pick<EnrollmentWire, "state">,
  viewerIsParty: boolean,
): boolean {
  return (enrollment.state === "accepted"
    || enrollment.state === "in_progress") && viewerIsParty;
}

/**
 * The render model for a course card: the structured rows a surface
 * shows, in order.
 */
export function courseItems(
  course: Pick<
    CourseWire,
    "state" | "title" | "category" | "priceMinor" | "milestones" | "capacity"
  >,
  seatCount: number,
): Array<{ label: string; value: string }> {
  return [
    { label: "Course", value: course.title },
    { label: "Category", value: courseCategoryLabel(course.category) },
    { label: "Price", value: formatCourseAmount(course.priceMinor) },
    { label: "Payment", value: `${course.milestones} milestone${course.milestones === 1 ? "" : "s"}` },
    { label: "Seats", value: `${seatCount} of ${course.capacity} taken` },
    { label: "State", value: courseBadge(course.state) },
  ];
}

/**
 * The render model for an enrollment card: the structured rows a
 * surface shows, in order.
 */
export function enrollmentItems(
  enrollment: Pick<EnrollmentWire, "state" | "agreedMinor" | "milestones">,
  role: "learner" | "tutor",
  log: ReadonlyArray<Pick<EduLogWire, "enrollmentId" | "toState">>,
  enrollmentId: string,
): Array<{ label: string; value: string }> {
  const items: Array<{ label: string; value: string }> = [
    { label: "State", value: enrollmentBadge(enrollment.state) },
    { label: role === "learner" ? "You pay" : "You earn",
      value: formatCourseAmount(enrollment.agreedMinor) },
  ];
  const confirmed = log.filter(
    (e) => e.enrollmentId === enrollmentId
      && e.toState === "milestone_confirmed",
  ).length;
  const done = enrollment.state === "completed"
    ? enrollment.milestones
    : confirmed;
  items.push({ label: "Milestones", value: `${done} of ${enrollment.milestones} released` });
  return items;
}
