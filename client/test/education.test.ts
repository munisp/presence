/** AMD-EDU-01..06: education — formatting, badges, wire parsers, draft
 * refusals, milestone splits, action rules, transition and constant
 * cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  buildCreateCourseDraft,
  canCloseCourse,
  canConfirmEnrollmentMilestone,
  canDisputeEnrollment,
  canEnroll,
  canStartEnrollment,
  COURSE_CATEGORIES,
  COURSE_CURRENCY,
  COURSE_MAX_CAPACITY,
  COURSE_MAX_MILESTONES,
  COURSE_MAX_PRICE_MINOR,
  COURSE_MIN_CAPACITY,
  COURSE_MIN_MILESTONES,
  COURSE_STATES,
  COURSE_TRANSITIONS,
  ENROLLMENT_START_TTL_SECONDS,
  ENROLLMENT_STALE_SECONDS,
  ENROLLMENT_STATES,
  ENROLLMENT_TRANSITIONS,
  courseBadge,
  courseCategoryLabel,
  courseItems,
  courseMilestoneAmounts,
  courseRole,
  enrollmentBadge,
  enrollmentItems,
  enrollmentRole,
  formatCourseAmount,
  nextEnrollmentMilestone,
  parseCourseWire,
  parseEduLogWire,
  parseEnrollmentWire,
} from "../src/presence/education.js";

const COURSE_ID = "11111111-1111-4111-8111-111111111111";
const TUTOR_ID = "44444444-4444-4444-8444-444444444444";
const LEARNER_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const ESCROW_ID = "77777777-7777-4777-8777-777777777777";
const ENROLLMENT_ID = "99999999-9999-4999-8999-999999999999";

const COURSE_WIRE = {
  courseId: COURSE_ID,
  tutor: TUTOR_ID,
  title: "WAEC Mathematics Prep",
  category: "exam_prep" as const,
  priceMinor: 500_000,
  milestones: 4,
  capacity: 30,
  currency: "NGN",
  state: "open" as const,
  createdAt: "2026-11-26T10:00:00Z",
  closedAt: null,
};

const ENROLLMENT_WIRE = {
  enrollmentId: ENROLLMENT_ID,
  courseId: COURSE_ID,
  learner: LEARNER_ID,
  agreedMinor: 500_000,
  milestones: 4,
  escrowId: ESCROW_ID,
  state: "accepted" as const,
  createdAt: "2026-11-27T10:00:00Z",
  startedAt: null,
  disputedAt: null,
  completedAt: null,
  cancelledAt: null,
};

const LOG_WIRE = {
  entryId: "42",
  courseId: COURSE_ID,
  enrollmentId: ENROLLMENT_ID,
  actor: LEARNER_ID,
  fromState: null,
  toState: "accepted",
  at: "2026-11-27T10:00:00Z",
};

test("education constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/education.ts", "utf8");
  assert.match(edge, /COURSE_MAX_PRICE_MINOR = 5_000_000/);
  assert.match(edge, /COURSE_MIN_MILESTONES = 1/);
  assert.match(edge, /COURSE_MAX_MILESTONES = 12/);
  assert.match(edge, /COURSE_MIN_CAPACITY = 1/);
  assert.match(edge, /COURSE_MAX_CAPACITY = 500/);
  assert.match(edge, /ENROLLMENT_START_TTL_SECONDS = 604_800/);
  assert.match(edge, /ENROLLMENT_STALE_SECONDS = 2_592_000/);
  assert.match(edge, /COURSE_CURRENCY = "NGN"/);
  assert.equal(COURSE_MAX_PRICE_MINOR, 5_000_000);
  assert.equal(COURSE_MIN_MILESTONES, 1);
  assert.equal(COURSE_MAX_MILESTONES, 12);
  assert.equal(COURSE_MIN_CAPACITY, 1);
  assert.equal(COURSE_MAX_CAPACITY, 500);
  assert.equal(ENROLLMENT_START_TTL_SECONDS, 604_800);
  assert.equal(ENROLLMENT_STALE_SECONDS, 2_592_000);
  assert.equal(COURSE_CURRENCY, "NGN");
});

test("education constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0050_education.sql", "utf8");
  assert.match(migration, /CHECK \(char_length\(title\) BETWEEN 1 AND 120\)/);
  assert.match(migration, /CHECK \(price_minor BETWEEN 1 AND 5000000\)/);
  assert.match(migration, /CHECK \(milestones BETWEEN 1 AND 12\)/);
  assert.match(migration, /CHECK \(capacity BETWEEN 1 AND 500\)/);
  assert.match(migration, /interval '168 hours'/);
  assert.match(migration, /interval '30 days'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
});

test("course and enrollment state machines mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0050_education.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(state IN \('open', 'closed'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(state IN \('accepted', 'in_progress', 'completed',\s*'cancelled', 'disputed'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(category IN\s*\('tutoring', 'short_course', 'exam_prep',\s*'language', 'professional', 'other'\)\)/,
  );
  assert.deepEqual(COURSE_STATES, ["open", "closed"]);
  assert.deepEqual(ENROLLMENT_STATES, [
    "accepted", "in_progress", "completed", "cancelled", "disputed",
  ]);
  assert.deepEqual(COURSE_CATEGORIES, [
    "tutoring", "short_course", "exam_prep", "language", "professional",
    "other",
  ]);
  assert.deepEqual(COURSE_TRANSITIONS, [
    ["open", "closed"],
  ]);
  assert.deepEqual(ENROLLMENT_TRANSITIONS, [
    ["accepted", "in_progress"],
    ["accepted", "cancelled"],
    ["accepted", "disputed"],
    ["in_progress", "completed"],
    ["in_progress", "disputed"],
    ["disputed", "completed"],
    ["disputed", "cancelled"],
  ]);
});

test("parseCourseWire accepts the wire shape and drops junk", () => {
  const parsed = parseCourseWire(COURSE_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "open");
  assert.equal(parsed.tutor, TUTOR_ID);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, extra: 1 }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, title: "" }), null);
  assert.equal(
    parseCourseWire({ ...COURSE_WIRE, title: "x".repeat(121) }),
    null,
  );
  assert.equal(parseCourseWire({ ...COURSE_WIRE, currency: "USD" }), null);
  assert.equal(
    parseCourseWire({ ...COURSE_WIRE, priceMinor: 5_000_001 }),
    null,
  );
  assert.equal(parseCourseWire({ ...COURSE_WIRE, priceMinor: 0 }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, milestones: 0 }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, milestones: 13 }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, capacity: 0 }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, capacity: 501 }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, category: "rave" }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, state: "deleted" }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, closedAt: 7 }), null);
  assert.equal(parseCourseWire({ ...COURSE_WIRE, tutor: "not-a-uuid" }), null);
});

test("parseEnrollmentWire accepts the wire shape and drops junk", () => {
  const parsed = parseEnrollmentWire(ENROLLMENT_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "accepted");
  assert.equal(parsed.learner, LEARNER_ID);
  assert.equal(parseEnrollmentWire({ ...ENROLLMENT_WIRE, extra: 1 }), null);
  assert.equal(
    parseEnrollmentWire({ ...ENROLLMENT_WIRE, agreedMinor: 0 }),
    null,
  );
  assert.equal(
    parseEnrollmentWire({ ...ENROLLMENT_WIRE, agreedMinor: 5_000_001 }),
    null,
  );
  assert.equal(
    parseEnrollmentWire({ ...ENROLLMENT_WIRE, milestones: 13 }),
    null,
  );
  assert.equal(
    parseEnrollmentWire({ ...ENROLLMENT_WIRE, state: "held" }),
    null,
  );
  assert.equal(
    parseEnrollmentWire({ ...ENROLLMENT_WIRE, escrowId: "junk" }),
    null,
  );
  assert.equal(
    parseEnrollmentWire({ ...ENROLLMENT_WIRE, startedAt: 0 }),
    null,
  );
});

test("parseEduLogWire accepts markers and drops junk", () => {
  const parsed = parseEduLogWire(LOG_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.toState, "accepted");
  assert.equal(
    parseEduLogWire({ ...LOG_WIRE, toState: "milestone_confirmed" })?.toState,
    "milestone_confirmed",
  );
  assert.equal(parseEduLogWire({ ...LOG_WIRE, enrollmentId: null })?.enrollmentId, null);
  assert.equal(parseEduLogWire({ ...LOG_WIRE, entryId: "x" }), null);
  assert.equal(parseEduLogWire({ ...LOG_WIRE, actor: "junk" }), null);
  assert.equal(parseEduLogWire({ ...LOG_WIRE, toState: "" }), null);
  assert.equal(parseEduLogWire({ ...LOG_WIRE, extra: 1 }), null);
});

test("buildCreateCourseDraft mirrors the AMD-EDU-01 bounds", () => {
  const ok = buildCreateCourseDraft(
    "WAEC Mathematics Prep", "exam_prep", 500_000, 4, 30,
  );
  assert.equal(ok.ok, true);
  assert.deepEqual(buildCreateCourseDraft("", "exam_prep", 500_000, 4, 30), {
    ok: false,
    refusal: "invalid_title",
  });
  assert.deepEqual(
    buildCreateCourseDraft("x".repeat(121), "exam_prep", 500_000, 4, 30),
    { ok: false, refusal: "invalid_title" },
  );
  assert.deepEqual(buildCreateCourseDraft("T", "rave", 500_000, 4, 30), {
    ok: false,
    refusal: "invalid_category",
  });
  assert.deepEqual(buildCreateCourseDraft("T", "exam_prep", 0, 4, 30), {
    ok: false,
    refusal: "invalid_price",
  });
  assert.deepEqual(buildCreateCourseDraft("T", "exam_prep", 5_000_001, 4, 30), {
    ok: false,
    refusal: "invalid_price",
  });
  assert.deepEqual(buildCreateCourseDraft("T", "exam_prep", 500_000, 0, 30), {
    ok: false,
    refusal: "invalid_milestones",
  });
  assert.deepEqual(buildCreateCourseDraft("T", "exam_prep", 500_000, 13, 30), {
    ok: false,
    refusal: "invalid_milestones",
  });
  assert.deepEqual(buildCreateCourseDraft("T", "exam_prep", 500_000, 4, 0), {
    ok: false,
    refusal: "invalid_capacity",
  });
  assert.deepEqual(buildCreateCourseDraft("T", "exam_prep", 500_000, 4, 501), {
    ok: false,
    refusal: "invalid_capacity",
  });
});

test("courseMilestoneAmounts splits evenly, remainder on the last", () => {
  assert.deepEqual(courseMilestoneAmounts(500_000, 4), [
    125_000, 125_000, 125_000, 125_000,
  ]);
  assert.deepEqual(courseMilestoneAmounts(100_001, 3), [
    33_333, 33_333, 33_335,
  ]);
  assert.deepEqual(courseMilestoneAmounts(500_000, 1), [500_000]);
  assert.deepEqual(courseMilestoneAmounts(0, 4), []);
  assert.deepEqual(courseMilestoneAmounts(500_000, 13), []);
  assert.deepEqual(courseMilestoneAmounts(5_000_001, 4), []);
  const parts = courseMilestoneAmounts(777_777, 7);
  assert.equal(parts.reduce((a, b) => a + b, 0), 777_777);
});

test("formatCourseAmount and labels are deterministic", () => {
  assert.equal(formatCourseAmount(500_000), "₦5,000.00");
  assert.equal(formatCourseAmount(0), "₦0.00");
  assert.equal(formatCourseAmount(1), "₦0.01");
  assert.equal(formatCourseAmount(-2_500_050), "-₦25,000.50");
  assert.equal(courseCategoryLabel("exam_prep"), "Exam prep");
  assert.equal(courseCategoryLabel("short_course"), "Short course");
  assert.equal(courseCategoryLabel("tutoring"), "Tutoring");
  assert.equal(courseCategoryLabel("language"), "Language");
  assert.equal(courseCategoryLabel("professional"), "Professional");
  assert.equal(courseCategoryLabel("other"), "Other");
});

test("badges cover every state", () => {
  for (const state of COURSE_STATES) {
    assert.ok(courseBadge(state).length > 0, state);
  }
  for (const state of ENROLLMENT_STATES) {
    assert.ok(enrollmentBadge(state).length > 0, state);
  }
  assert.equal(courseBadge("open"), "Open — enrolling");
  assert.equal(enrollmentBadge("accepted"), "Enrolled — waiting for the tutor");
});

test("nextEnrollmentMilestone derives from the log", () => {
  const none = nextEnrollmentMilestone(ENROLLMENT_WIRE, [], ENROLLMENT_ID);
  assert.equal(none, 1);
  const one = nextEnrollmentMilestone(ENROLLMENT_WIRE, [
    { ...LOG_WIRE, toState: "milestone_confirmed" },
  ], ENROLLMENT_ID);
  assert.equal(one, 2);
  // Entries for another enrollment never count.
  const other = nextEnrollmentMilestone(ENROLLMENT_WIRE, [
    { ...LOG_WIRE, enrollmentId: COURSE_ID, toState: "milestone_confirmed" },
  ], ENROLLMENT_ID);
  assert.equal(other, 1);
  const done = nextEnrollmentMilestone(
    { ...ENROLLMENT_WIRE, state: "completed" as const },
    [],
    ENROLLMENT_ID,
  );
  assert.equal(done, null);
});

test("action rules mirror the definer roles", () => {
  assert.equal(courseRole(COURSE_WIRE, TUTOR_ID), "tutor");
  assert.equal(courseRole(COURSE_WIRE, LEARNER_ID), null);
  assert.equal(
    enrollmentRole(ENROLLMENT_WIRE, COURSE_WIRE, LEARNER_ID),
    "learner",
  );
  assert.equal(enrollmentRole(ENROLLMENT_WIRE, COURSE_WIRE, TUTOR_ID), "tutor");
  assert.equal(enrollmentRole(ENROLLMENT_WIRE, COURSE_WIRE, THIRD_ID), null);
  assert.equal(canCloseCourse(COURSE_WIRE, TUTOR_ID), true);
  assert.equal(canCloseCourse(COURSE_WIRE, LEARNER_ID), false);
  assert.equal(
    canCloseCourse({ ...COURSE_WIRE, state: "closed" as const }, TUTOR_ID),
    false,
  );
  assert.equal(canEnroll(COURSE_WIRE, false, LEARNER_ID), true);
  assert.equal(canEnroll(COURSE_WIRE, false, TUTOR_ID), false);
  assert.equal(canEnroll(COURSE_WIRE, true, LEARNER_ID), false);
  assert.equal(
    canEnroll({ ...COURSE_WIRE, state: "closed" as const }, false, LEARNER_ID),
    false,
  );
  assert.equal(canStartEnrollment(ENROLLMENT_WIRE, true), true);
  assert.equal(canStartEnrollment(ENROLLMENT_WIRE, false), false);
  assert.equal(
    canStartEnrollment(
      { ...ENROLLMENT_WIRE, state: "in_progress" as const },
      true,
    ),
    false,
  );
  assert.equal(
    canConfirmEnrollmentMilestone(
      { ...ENROLLMENT_WIRE, state: "in_progress" as const },
      true,
      1,
    ),
    true,
  );
  assert.equal(
    canConfirmEnrollmentMilestone(
      { ...ENROLLMENT_WIRE, state: "in_progress" as const },
      false,
      1,
    ),
    false,
  );
  assert.equal(
    canConfirmEnrollmentMilestone(
      { ...ENROLLMENT_WIRE, state: "in_progress" as const },
      true,
      null,
    ),
    false,
  );
  assert.equal(canDisputeEnrollment(ENROLLMENT_WIRE, true), true);
  assert.equal(canDisputeEnrollment(ENROLLMENT_WIRE, false), false);
  assert.equal(
    canDisputeEnrollment(
      { ...ENROLLMENT_WIRE, state: "completed" as const },
      true,
    ),
    false,
  );
});

test("courseItems and enrollmentItems render the card rows in order", () => {
  const courseRows = courseItems(COURSE_WIRE, 12);
  assert.deepEqual(courseRows, [
    { label: "Course", value: "WAEC Mathematics Prep" },
    { label: "Category", value: "Exam prep" },
    { label: "Price", value: "₦5,000.00" },
    { label: "Payment", value: "4 milestones" },
    { label: "Seats", value: "12 of 30 taken" },
    { label: "State", value: "Open — enrolling" },
  ]);
  const learnerRows = enrollmentItems(
    ENROLLMENT_WIRE,
    "learner",
    [{ ...LOG_WIRE, toState: "milestone_confirmed" }],
    ENROLLMENT_ID,
  );
  assert.deepEqual(learnerRows, [
    { label: "State", value: "Enrolled — waiting for the tutor" },
    { label: "You pay", value: "₦5,000.00" },
    { label: "Milestones", value: "1 of 4 released" },
  ]);
  const tutorRows = enrollmentItems(
    { ...ENROLLMENT_WIRE, state: "completed" as const },
    "tutor",
    [],
    ENROLLMENT_ID,
  );
  assert.deepEqual(tutorRows, [
    { label: "State", value: "Completed" },
    { label: "You earn", value: "₦5,000.00" },
    { label: "Milestones", value: "4 of 4 released" },
  ]);
});

test("education copy keys exist", () => {
  const keys = [
    "ui.education.title",
    "ui.education.create",
    "ui.education.open",
    "ui.education.my-courses",
    "ui.education.my-enrollments",
    "ui.education.enroll",
    "ui.education.close",
    "ui.education.start",
    "ui.education.confirm",
    "ui.education.dispute",
    "ui.education.kyc-required",
    "ui.education.escrow",
    "ui.education.state.open",
    "ui.education.state.closed",
    "ui.education.enrollment.state.accepted",
    "ui.education.enrollment.state.in_progress",
    "ui.education.enrollment.state.completed",
    "ui.education.enrollment.state.cancelled",
    "ui.education.enrollment.state.disputed",
    "ui.education.category.tutoring",
    "ui.education.category.short_course",
    "ui.education.category.exam_prep",
    "ui.education.category.language",
    "ui.education.category.professional",
    "ui.education.category.other",
  ];
  for (const key of keys) {
    assert.ok(
      (ENGLISH_COPY as Record<string, string>)[key]?.length > 0,
      key,
    );
  }
});
