/** AMD-JOB-01..06: gig work — formatting, badges, wire parsers, draft
 * refusals, countdown labels, action rules, transition and constant
 * cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  buildCreateJobDraft,
  canAcceptJob,
  canCancelJob,
  canCompleteJob,
  canDisputeJob,
  canMarkJobDone,
  JOB_AUTOCANCEL_DAYS,
  JOB_CATEGORIES,
  JOB_CURRENCY,
  JOB_ENGAGEMENT_STATES,
  JOB_ENGAGEMENT_TRANSITIONS,
  JOB_LISTING_STATES,
  JOB_LISTING_TRANSITIONS,
  JOB_MAX_LEAD_DAYS,
  JOB_MAX_PAY_MINOR,
  jobCategoryLabel,
  jobEngagementBadge,
  jobItems,
  jobListingBadge,
  jobNeededByLabel,
  jobRole,
  formatJobAmount,
  parseJobEngagementWire,
  parseJobListingWire,
  parseJobLogWire,
} from "../src/presence/jobs.js";

const JOB_ID = "11111111-1111-4111-8111-111111111111";
const POSTER_ID = "44444444-4444-4444-8444-444444444444";
const WORKER_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const HOLD_ID = "77777777-7777-4777-8777-777777777777";
const ENGAGEMENT_ID = "99999999-9999-4999-8999-999999999999";

const LISTING_WIRE = {
  jobId: JOB_ID,
  poster: POSTER_ID,
  title: "Deliver a parcel to Yaba",
  category: "delivery" as const,
  payMinor: 250_000,
  neededBy: "2026-12-05T17:00:00Z",
  currency: "NGN",
  state: "open" as const,
  createdAt: "2026-11-29T10:00:00Z",
  completedAt: null,
  cancelledAt: null,
};

const ENGAGEMENT_WIRE = {
  engagementId: ENGAGEMENT_ID,
  jobId: JOB_ID,
  worker: WORKER_ID,
  payMinor: 250_000,
  holdId: HOLD_ID,
  state: "engaged" as const,
  createdAt: "2026-11-29T11:00:00Z",
  doneAt: null,
  disputedAt: null,
  resolvedAt: null,
};

const LOG_WIRE = {
  entryId: "42",
  jobId: JOB_ID,
  engagementId: ENGAGEMENT_ID,
  actor: WORKER_ID,
  fromState: null,
  toState: "engagement_accepted",
  at: "2026-11-29T11:00:00Z",
};

test("jobs constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/jobs.ts", "utf8");
  assert.match(edge, /JOB_MAX_PAY_MINOR = 5_000_000/);
  assert.match(edge, /JOB_MAX_LEAD_DAYS = 90/);
  assert.match(edge, /JOB_AUTOCANCEL_DAYS = 30/);
  assert.match(edge, /JOB_CURRENCY = "NGN"/);
  assert.equal(JOB_MAX_PAY_MINOR, 5_000_000);
  assert.equal(JOB_MAX_LEAD_DAYS, 90);
  assert.equal(JOB_AUTOCANCEL_DAYS, 30);
  assert.equal(JOB_CURRENCY, "NGN");
});

test("jobs constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0047_jobs.sql", "utf8");
  assert.match(migration, /CHECK \(char_length\(title\) BETWEEN 1 AND 120\)/);
  assert.match(migration, /CHECK \(pay_minor BETWEEN 1 AND 5000000\)/);
  assert.match(migration, /interval '90 days'/);
  assert.match(migration, /interval '30 days'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
});

test("listing and engagement state machines mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0047_jobs.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(state IN \('open', 'completed',\s*'cancelled'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(state IN \('engaged', 'paid', 'refunded',\s*'disputed'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(category IN \('delivery', 'errand',\s*'tutoring', 'repairs',\s*'cleaning', 'other'\)\)/,
  );
  assert.deepEqual(JOB_LISTING_STATES, ["open", "completed", "cancelled"]);
  assert.deepEqual(JOB_ENGAGEMENT_STATES, [
    "engaged", "paid", "refunded", "disputed",
  ]);
  assert.deepEqual(JOB_CATEGORIES, [
    "delivery", "errand", "tutoring", "repairs", "cleaning", "other",
  ]);
  assert.deepEqual(JOB_LISTING_TRANSITIONS, [
    ["open", "completed"],
    ["open", "cancelled"],
  ]);
  assert.deepEqual(JOB_ENGAGEMENT_TRANSITIONS, [
    ["engaged", "paid"],
    ["engaged", "refunded"],
    ["engaged", "disputed"],
    ["disputed", "paid"],
    ["disputed", "refunded"],
  ]);
});

test("parseJobListingWire accepts the wire shape and drops junk", () => {
  const parsed = parseJobListingWire(LISTING_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "open");
  assert.equal(parsed.poster, POSTER_ID);
  assert.equal(parseJobListingWire({ ...LISTING_WIRE, extra: 1 }), null);
  assert.equal(parseJobListingWire({ ...LISTING_WIRE, title: "" }), null);
  assert.equal(
    parseJobListingWire({ ...LISTING_WIRE, title: "x".repeat(121) }),
    null,
  );
  assert.equal(parseJobListingWire({ ...LISTING_WIRE, currency: "USD" }), null);
  assert.equal(
    parseJobListingWire({ ...LISTING_WIRE, payMinor: 5_000_001 }),
    null,
  );
  assert.equal(parseJobListingWire({ ...LISTING_WIRE, payMinor: 0 }), null);
  assert.equal(parseJobListingWire({ ...LISTING_WIRE, category: "gig" }), null);
  assert.equal(parseJobListingWire({ ...LISTING_WIRE, state: "stalled" }), null);
  assert.equal(parseJobListingWire(null), null);
  const done = parseJobListingWire({
    ...LISTING_WIRE,
    state: "completed",
    completedAt: "2026-12-04T18:00:00Z",
  });
  assert.ok(done);
  assert.equal(done.completedAt, "2026-12-04T18:00:00Z");
});

test("parseJobEngagementWire accepts the wire shape and drops junk", () => {
  const parsed = parseJobEngagementWire(ENGAGEMENT_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "engaged");
  assert.equal(parsed.worker, WORKER_ID);
  assert.equal(parseJobEngagementWire({ ...ENGAGEMENT_WIRE, extra: 1 }), null);
  assert.equal(parseJobEngagementWire({ ...ENGAGEMENT_WIRE, holdId: 7 }), null);
  assert.equal(parseJobEngagementWire({ ...ENGAGEMENT_WIRE, payMinor: 0 }), null);
  assert.equal(
    parseJobEngagementWire({ ...ENGAGEMENT_WIRE, payMinor: 5_000_001 }),
    null,
  );
  assert.equal(parseJobEngagementWire({ ...ENGAGEMENT_WIRE, state: "lost" }), null);
  assert.equal(parseJobEngagementWire("nope"), null);
  const stamped = parseJobEngagementWire({
    ...ENGAGEMENT_WIRE,
    doneAt: "2026-12-03T15:00:00Z",
  });
  assert.ok(stamped);
  assert.equal(stamped.doneAt, "2026-12-03T15:00:00Z");
});

test("parseJobLogWire accepts markers and drops junk", () => {
  const parsed = parseJobLogWire(LOG_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.toState, "engagement_accepted");
  const lifecycle = parseJobLogWire({
    ...LOG_WIRE, engagementId: null, actor: null, fromState: "open",
    toState: "cancelled",
  });
  assert.ok(lifecycle);
  assert.equal(parseJobLogWire({ ...LOG_WIRE, entryId: 42 }), null);
  assert.equal(parseJobLogWire({ ...LOG_WIRE, engagementId: 7 }), null);
  assert.equal(parseJobLogWire({ ...LOG_WIRE, extra: 1 }), null);
});

test("buildCreateJobDraft mirrors the AMD-JOB-01 bounds", () => {
  assert.deepEqual(
    buildCreateJobDraft(
      "Deliver a parcel to Yaba", "delivery", 250_000, "2026-12-05T17:00:00Z",
    ),
    {
      ok: true,
      draft: {
        title: "Deliver a parcel to Yaba",
        category: "delivery",
        payMinor: 250_000,
        neededBy: "2026-12-05T17:00:00Z",
      },
    },
  );
  assert.deepEqual(
    buildCreateJobDraft("", "delivery", 250_000, "2026-12-05T17:00:00Z"),
    { ok: false, refusal: "invalid_title" },
  );
  assert.deepEqual(
    buildCreateJobDraft(
      "x".repeat(121), "delivery", 250_000, "2026-12-05T17:00:00Z",
    ),
    { ok: false, refusal: "invalid_title" },
  );
  assert.deepEqual(
    buildCreateJobDraft(
      "Deliver a parcel to Yaba", "gig", 250_000, "2026-12-05T17:00:00Z",
    ),
    { ok: false, refusal: "invalid_category" },
  );
  assert.deepEqual(
    buildCreateJobDraft(
      "Deliver a parcel to Yaba", "delivery", 0, "2026-12-05T17:00:00Z",
    ),
    { ok: false, refusal: "invalid_pay" },
  );
  assert.deepEqual(
    buildCreateJobDraft(
      "Deliver a parcel to Yaba", "delivery", 5_000_001, "2026-12-05T17:00:00Z",
    ),
    { ok: false, refusal: "invalid_pay" },
  );
  assert.deepEqual(
    buildCreateJobDraft(
      "Deliver a parcel to Yaba", "delivery", 250_000, "not-a-date",
    ),
    { ok: false, refusal: "invalid_needed_by" },
  );
});

test("formatJobAmount and labels are deterministic", () => {
  assert.equal(formatJobAmount(250_000), "₦2,500.00");
  assert.equal(formatJobAmount(50), "₦0.50");
  assert.equal(formatJobAmount(-200_000), "-₦2,000.00");
  assert.equal(jobCategoryLabel("tutoring"), "Tutoring");
  assert.equal(jobCategoryLabel("errand"), "Errand");
});

test("badges cover every state", () => {
  for (const state of JOB_LISTING_STATES) {
    assert.ok(jobListingBadge(state).length > 0, state);
  }
  for (const state of JOB_ENGAGEMENT_STATES) {
    assert.ok(jobEngagementBadge(state).length > 0, state);
  }
  for (const category of JOB_CATEGORIES) {
    assert.ok(jobCategoryLabel(category).length > 0, category);
  }
});

test("jobNeededByLabel counts days until the needed-by", () => {
  const neededBy = "2026-12-05T17:00:00Z";
  const neededMs = Date.parse(neededBy);
  assert.equal(
    jobNeededByLabel("open", neededBy, neededMs - 10 * 86_400_000),
    "Needed in 10 days",
  );
  assert.equal(
    jobNeededByLabel("open", neededBy, neededMs - 86_400_000),
    "Needed in 1 day",
  );
  assert.equal(
    jobNeededByLabel("open", neededBy, neededMs + 86_400_000),
    "Needed-by passed — completes or cancels at the poster's hand",
  );
  assert.equal(jobNeededByLabel("completed", neededBy, neededMs), null);
  assert.equal(jobNeededByLabel("cancelled", neededBy, neededMs), null);
});

test("action rules mirror the definer roles", () => {
  const open = { state: "open" as const, poster: POSTER_ID };
  assert.equal(canAcceptJob(open, false, WORKER_ID), true);
  assert.equal(canAcceptJob(open, true, WORKER_ID), false);
  assert.equal(canAcceptJob(open, false, POSTER_ID), false);
  assert.equal(
    canAcceptJob({ ...open, state: "completed" }, false, WORKER_ID),
    false,
  );
  assert.equal(canCancelJob(open, POSTER_ID), true);
  assert.equal(canCancelJob(open, WORKER_ID), false);
  assert.equal(canCancelJob({ ...open, state: "cancelled" }, POSTER_ID), false);
  const engagedUndone = { state: "engaged" as const, doneAt: null };
  const engagedDone = {
    state: "engaged" as const, doneAt: "2026-12-03T15:00:00Z",
  };
  assert.equal(canCompleteJob(open, [engagedUndone], POSTER_ID), false);
  assert.equal(canCompleteJob(open, [engagedDone], POSTER_ID), true);
  assert.equal(canCompleteJob(open, [], POSTER_ID), true);
  assert.equal(canCompleteJob(open, [engagedDone], WORKER_ID), false);
  assert.equal(
    canCompleteJob({ ...open, state: "completed" }, [engagedDone], POSTER_ID),
    false,
  );
  const engaged = {
    state: "engaged" as const, worker: WORKER_ID, doneAt: null,
  };
  assert.equal(canMarkJobDone(open, engaged, WORKER_ID), true);
  assert.equal(canMarkJobDone(open, engaged, POSTER_ID), false);
  assert.equal(
    canMarkJobDone(open, { ...engaged, doneAt: "2026-12-03T15:00:00Z" }, WORKER_ID),
    false,
  );
  assert.equal(
    canMarkJobDone({ state: "cancelled" as const }, engaged, WORKER_ID),
    false,
  );
  assert.equal(canDisputeJob(open, engaged, WORKER_ID), true);
  assert.equal(canDisputeJob(open, engaged, POSTER_ID), true);
  assert.equal(canDisputeJob(open, engaged, THIRD_ID), false);
  assert.equal(
    canDisputeJob(open, { state: "paid" as const, worker: WORKER_ID }, WORKER_ID),
    false,
  );
  assert.equal(jobRole(open, [ENGAGEMENT_WIRE], POSTER_ID), "poster");
  assert.equal(jobRole(open, [ENGAGEMENT_WIRE], WORKER_ID), "worker");
  assert.equal(jobRole(open, [ENGAGEMENT_WIRE], THIRD_ID), null);
  assert.equal(jobRole(open, [], WORKER_ID), null);
});

test("jobItems renders the card rows in order", () => {
  const items = jobItems({
    state: "open",
    title: "Deliver a parcel to Yaba",
    category: "delivery",
    payMinor: 250_000,
    neededBy: "2026-12-05T17:00:00Z",
  });
  assert.deepEqual(items, [
    { label: "Gig", value: "Deliver a parcel to Yaba" },
    { label: "Category", value: "Delivery" },
    { label: "Pay", value: "₦2,500.00" },
    { label: "Needed by", value: "2026-12-05T17:00:00Z" },
    { label: "State", value: "Open — accepting workers" },
  ]);
});

test("jobs copy keys exist", () => {
  const keys = [
    "ui.jobs.title",
    "ui.jobs.create",
    "ui.jobs.open",
    "ui.jobs.my-jobs",
    "ui.jobs.my-engagements",
    "ui.jobs.accept",
    "ui.jobs.cancel",
    "ui.jobs.complete",
    "ui.jobs.mark-done",
    "ui.jobs.dispute",
    "ui.jobs.kyc-required",
    "ui.jobs.escrow",
    "ui.jobs.state.open",
    "ui.jobs.state.completed",
    "ui.jobs.state.cancelled",
    "ui.jobs.engagement.state.engaged",
    "ui.jobs.engagement.state.paid",
    "ui.jobs.engagement.state.refunded",
    "ui.jobs.engagement.state.disputed",
    "ui.jobs.category.delivery",
    "ui.jobs.category.errand",
    "ui.jobs.category.tutoring",
    "ui.jobs.category.repairs",
    "ui.jobs.category.cleaning",
    "ui.jobs.category.other",
  ];
  for (const key of keys) {
    assert.ok(
      (ENGLISH_COPY as Record<string, string>)[key]?.length > 0,
      key,
    );
  }
});
