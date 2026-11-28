/** AMD-SAV-01..06: rotating savings circles — formatting, badges, wire
 * parsers, rotation helpers, action rules, transition and constant
 * cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  buildSavingsCircleDraft,
  canContributeSavings,
  canDisputeSavings,
  canJoinSavings,
  canSettleSavings,
  canStartSavings,
  formatSavingsAmount,
  parseSavingsCircleWire,
  parseSavingsContributionWire,
  parseSavingsEventWire,
  parseSavingsMembershipWire,
  potMinor,
  payoutSlotForRound,
  receiveRoundForSlot,
  recipientForRound,
  roundWindowSeconds,
  SAVINGS_CADENCES,
  SAVINGS_CIRCLE_STATES,
  SAVINGS_CIRCLE_TRANSITIONS,
  SAVINGS_CONTRIBUTION_STATES,
  SAVINGS_CURRENCY,
  SAVINGS_MAX_CAPACITY,
  SAVINGS_MAX_CONTRIBUTION_MINOR,
  SAVINGS_MEMBER_STATES,
  SAVINGS_MIN_CAPACITY,
  SAVINGS_MONTHLY_ROUND_SECONDS,
  SAVINGS_START_TTL_SECONDS,
  SAVINGS_WEEKLY_ROUND_SECONDS,
  savingsCircleBadge,
  savingsCircleItems,
  savingsRole,
  viewerMembership,
} from "../src/presence/savingsCircles.js";

const CIRCLE_ID = "11111111-1111-4111-8111-111111111111";
const CREATOR_ID = "44444444-4444-4444-8444-444444444444";
const MEMBER_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const HOLD_ID = "77777777-7777-4777-8777-777777777777";
const CONTRIBUTION_ID = "88888888-8888-4888-8888-888888888888";

const CIRCLE_WIRE = {
  circleId: CIRCLE_ID,
  creator: CREATOR_ID,
  contributionMinor: 100_000,
  currency: "NGN",
  cadence: "weekly" as const,
  capacity: 3,
  memberCount: 3,
  currentRound: 2,
  roundOpenedAt: "2026-11-29T09:00:00Z",
  state: "active" as const,
  createdAt: "2026-11-26T10:00:00Z",
  startedAt: "2026-11-26T11:00:00Z",
  completedAt: null,
  cancelledAt: null,
  disputedAt: null,
};

const MEMBERS = [
  { member: CREATOR_ID, slot: 1, state: "active" as const },
  { member: MEMBER_ID, slot: 2, state: "active" as const },
  { member: THIRD_ID, slot: 3, state: "active" as const },
];

const MEMBERSHIP_WIRE = {
  member: MEMBER_ID,
  slot: 2,
  state: "active",
  joinedAt: "2026-11-26T10:30:00Z",
};

const CONTRIBUTION_WIRE = {
  contributionId: CONTRIBUTION_ID,
  roundNo: 1,
  member: CREATOR_ID,
  amountMinor: 100_000,
  holdId: HOLD_ID,
  state: "settled",
  createdAt: "2026-11-26T11:05:00Z",
  settledAt: "2026-11-26T12:00:00Z",
};

const EVENT_WIRE = {
  eventId: "9",
  actor: CREATOR_ID,
  fromState: "active",
  toState: "round_settled",
  at: "2026-11-26T12:00:00Z",
};

test("AMD-SAV-01/05: the constants mirror the edge module", () => {
  // Cross-pinned: the edge mirrors the migration contract.
  const edge = readFileSync("../services/edge/src/savings.ts", "utf8");
  assert.match(edge, /SAVINGS_MAX_CONTRIBUTION_MINOR = 5_000_000/);
  assert.match(edge, /SAVINGS_MIN_CAPACITY = 2/);
  assert.match(edge, /SAVINGS_MAX_CAPACITY = 24/);
  assert.match(edge, /SAVINGS_START_TTL_SECONDS = 604_800/);
  assert.match(edge, /SAVINGS_WEEKLY_ROUND_SECONDS = 604_800/);
  assert.match(edge, /SAVINGS_MONTHLY_ROUND_SECONDS = 2_678_400/);
  assert.match(edge, /SAVINGS_CURRENCY = "NGN"/);
  assert.equal(SAVINGS_MAX_CONTRIBUTION_MINOR, 5_000_000);
  assert.equal(SAVINGS_MIN_CAPACITY, 2);
  assert.equal(SAVINGS_MAX_CAPACITY, 24);
  assert.equal(SAVINGS_START_TTL_SECONDS, 604_800);
  assert.equal(SAVINGS_WEEKLY_ROUND_SECONDS, 604_800);
  assert.equal(SAVINGS_MONTHLY_ROUND_SECONDS, 2_678_400);
  assert.equal(SAVINGS_CURRENCY, "NGN");
});

test("AMD-SAV-01: the state machines mirror the edge module", () => {
  const edge = readFileSync("../services/edge/src/savings.ts", "utf8");
  assert.match(
    edge,
    /"open", "active", "completed", "cancelled", "disputed"/,
  );
  assert.deepEqual([...SAVINGS_CIRCLE_STATES], [
    "open", "active", "completed", "cancelled", "disputed",
  ]);
  assert.deepEqual([...SAVINGS_MEMBER_STATES], ["active", "defaulted"]);
  assert.deepEqual([...SAVINGS_CONTRIBUTION_STATES], [
    "held", "settled", "refunded",
  ]);
  assert.deepEqual([...SAVINGS_CADENCES], ["weekly", "monthly"]);
});

test("AMD-SAV-01: the transition table mirrors the migration guard", () => {
  const migration = readFileSync("../db/migrations/0042_savings.sql", "utf8");
  assert.match(
    migration,
    /OLD\.state = 'open'\s+AND NEW\.state IN \('active', 'cancelled'\)/,
  );
  assert.match(
    migration,
    /OLD\.state = 'active'\s+AND NEW\.state IN \('completed', 'disputed'\)/,
  );
  assert.match(
    migration,
    /OLD\.state = 'disputed'\s+AND NEW\.state IN \('active', 'cancelled', 'completed'\)/,
  );
  assert.deepEqual([...SAVINGS_CIRCLE_TRANSITIONS], [
    ["open", "active"],
    ["open", "cancelled"],
    ["active", "completed"],
    ["active", "disputed"],
    ["disputed", "active"],
    ["disputed", "cancelled"],
    ["disputed", "completed"],
  ]);
});

test("AMD-SAV-01/02: the migration bounds pin the client constants", () => {
  const migration = readFileSync("../db/migrations/0042_savings.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(contribution_minor > 0\s+AND contribution_minor <= 5000000\)/,
  );
  assert.match(migration, /CHECK \(capacity BETWEEN 2 AND 24\)/);
  assert.match(migration, /CHECK \(cadence IN \('weekly', 'monthly'\)\)/);
  assert.match(migration, /currency\s+text NOT NULL DEFAULT 'NGN'/);
});

test("AMD-SAV-01: the circle wire parser accepts a well-formed row", () => {
  const parsed = parseSavingsCircleWire(CIRCLE_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.circleId, CIRCLE_ID);
  assert.equal(parsed.state, "active");
  assert.equal(parsed.currentRound, 2);
});

test("AMD-SAV-01: the circle wire parser refuses tampering", () => {
  assert.equal(parseSavingsCircleWire(null), null);
  assert.equal(parseSavingsCircleWire({}), null);
  // A smuggled free-text field refuses the whole row (FR-96/SEC-37).
  assert.equal(
    parseSavingsCircleWire({ ...CIRCLE_WIRE, name: "my ajo" }),
    null,
  );
  assert.equal(parseSavingsCircleWire({ ...CIRCLE_WIRE, state: "paused" }), null);
  assert.equal(
    parseSavingsCircleWire({ ...CIRCLE_WIRE, currency: "USD" }),
    null,
  );
  assert.equal(
    parseSavingsCircleWire({ ...CIRCLE_WIRE, capacity: 25 }),
    null,
  );
  assert.equal(
    parseSavingsCircleWire({ ...CIRCLE_WIRE, memberCount: 4 }),
    null,
  );
  assert.equal(
    parseSavingsCircleWire({ ...CIRCLE_WIRE, currentRound: 4 }),
    null,
  );
});

test("AMD-SAV-01/02: roster, contribution and event parsers are strict", () => {
  const membership = parseSavingsMembershipWire(MEMBERSHIP_WIRE);
  assert.ok(membership);
  assert.equal(membership.slot, 2);
  assert.equal(
    parseSavingsMembershipWire({ ...MEMBERSHIP_WIRE, slot: 25 }),
    null,
  );
  assert.equal(
    parseSavingsMembershipWire({ ...MEMBERSHIP_WIRE, state: "left" }),
    null,
  );
  const contribution = parseSavingsContributionWire(CONTRIBUTION_WIRE);
  assert.ok(contribution);
  assert.equal(contribution.amountMinor, 100_000);
  assert.equal(
    parseSavingsContributionWire({ ...CONTRIBUTION_WIRE, state: "posted" }),
    null,
  );
  assert.equal(
    parseSavingsContributionWire({ ...CONTRIBUTION_WIRE, roundNo: 0 }),
    null,
  );
  const event = parseSavingsEventWire(EVENT_WIRE);
  assert.ok(event);
  assert.equal(event.toState, "round_settled");
  assert.equal(
    parseSavingsEventWire({ ...EVENT_WIRE, fromState: "paused" }),
    null,
  );
  assert.equal(parseSavingsEventWire({ ...EVENT_WIRE, eventId: "x" }), null);
});

test("AMD-SAV-03: the rotation maths is deterministic", () => {
  assert.equal(potMinor(100_000, 3), 300_000);
  assert.equal(potMinor(100_000, 24), 2_400_000);
  assert.equal(potMinor(0, 3), 0);
  assert.equal(potMinor(100_000, 1), 0);
  assert.equal(payoutSlotForRound(2), 2);
  assert.equal(payoutSlotForRound(0), 0);
  assert.equal(receiveRoundForSlot(3), 3);
  assert.equal(recipientForRound(MEMBERS, 2), MEMBER_ID);
  assert.equal(recipientForRound(MEMBERS, 9), null);
  assert.equal(roundWindowSeconds("weekly"), 604_800);
  assert.equal(roundWindowSeconds("monthly"), 2_678_400);
});

test("AMD-SAV-01: the draft builder refuses what the client can know", () => {
  const good = buildSavingsCircleDraft(100_000, "weekly", 3);
  assert.deepEqual(good, {
    ok: true,
    draft: { contributionMinor: 100_000, cadence: "weekly", capacity: 3 },
  });
  assert.deepEqual(buildSavingsCircleDraft(0, "weekly", 3), {
    ok: false,
    refusal: "invalid_amount",
  });
  assert.deepEqual(buildSavingsCircleDraft(5_000_001, "weekly", 3), {
    ok: false,
    refusal: "invalid_amount",
  });
  assert.deepEqual(buildSavingsCircleDraft(100_000, "daily", 3), {
    ok: false,
    refusal: "invalid_cadence",
  });
  assert.deepEqual(buildSavingsCircleDraft(100_000, "weekly", 1), {
    ok: false,
    refusal: "invalid_capacity",
  });
  assert.deepEqual(buildSavingsCircleDraft(100_000, "weekly", 25), {
    ok: false,
    refusal: "invalid_capacity",
  });
});

test("AMD-SAV-03: formatting, badges and action rules", () => {
  assert.equal(formatSavingsAmount(100_000), "₦1,000.00");
  assert.equal(formatSavingsAmount(300_000), "₦3,000.00");
  assert.equal(savingsCircleBadge("open"), "Open — members can join");
  assert.equal(savingsCircleBadge("disputed"), "In dispute");
  assert.equal(savingsRole({ creator: CREATOR_ID }, CREATOR_ID), "creator");
  assert.equal(savingsRole({ creator: CREATOR_ID }, MEMBER_ID), "member");
  const mine = viewerMembership(MEMBERS, MEMBER_ID);
  assert.deepEqual(mine, { slot: 2, state: "active" });
  assert.equal(viewerMembership(MEMBERS, HOLD_ID), null);
  // Join: open circle, outsider, roster not full.
  assert.equal(canJoinSavings("open", false, 2, 3), true);
  assert.equal(canJoinSavings("open", true, 2, 3), false);
  assert.equal(canJoinSavings("open", false, 3, 3), false);
  assert.equal(canJoinSavings("active", false, 2, 3), false);
  // Start: full open circle, creator only.
  assert.equal(canStartSavings("open", true, 3, 3), true);
  assert.equal(canStartSavings("open", false, 3, 3), false);
  assert.equal(canStartSavings("open", true, 2, 3), false);
  // Contribute: active circle, active member, not yet in for the round.
  assert.equal(
    canContributeSavings("active", { state: "active" as const }, false),
    true,
  );
  assert.equal(
    canContributeSavings("active", { state: "active" as const }, true),
    false,
  );
  assert.equal(
    canContributeSavings("active", { state: "defaulted" as const }, false),
    false,
  );
  assert.equal(canContributeSavings("open", { state: "active" as const }, false), false);
  // Settle: every active member holds a contribution.
  assert.equal(canSettleSavings("active", { state: "active" as const }, 3, 3), true);
  assert.equal(canSettleSavings("active", { state: "active" as const }, 2, 3), false);
  // Dispute: any member of an active circle.
  assert.equal(canDisputeSavings("active", true), true);
  assert.equal(canDisputeSavings("active", false), false);
  assert.equal(canDisputeSavings("completed", true), false);
  const items = savingsCircleItems(CIRCLE_WIRE);
  assert.deepEqual(items.map((i) => i.label), [
    "State", "Each round", "Pot", "Roster", "Cadence", "Round",
  ]);
  assert.equal(items[2].value, "₦3,000.00");
  assert.equal(items[5].value, "2 of 3");
});

test("AMD-SAV: the copy registry carries the savings keys", () => {
  for (const key of [
    "ui.savings.title",
    "ui.savings.create",
    "ui.savings.join",
    "ui.savings.start",
    "ui.savings.contribute",
    "ui.savings.settle",
    "ui.savings.dispute",
    "ui.savings.kyc-required",
    "ui.savings.pot",
    "ui.savings.round",
    "ui.savings.ghost-cancel",
    "ui.savings.circle.state.open",
    "ui.savings.circle.state.active",
    "ui.savings.circle.state.completed",
    "ui.savings.circle.state.cancelled",
    "ui.savings.circle.state.disputed",
  ]) {
    assert.ok(
      Object.prototype.hasOwnProperty.call(ENGLISH_COPY, key),
      key,
    );
  }
});
