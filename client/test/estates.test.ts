/** AMD-EST-01..06: estate and compound management — formatting, badges,
 * wire parsers, pass-window maths, action rules, transition and constant
 * cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  buildEstateDueAmount,
  buildEstatePassDraft,
  canBookEstateFacility,
  canCollectEstateDue,
  canDisputeEstateDue,
  canJoinEstate,
  canMintEstatePass,
  canPayEstateDue,
  ESTATE_BOOKING_STATES,
  ESTATE_BOOKING_TRANSITIONS,
  ESTATE_CURRENCY,
  ESTATE_DUE_LABEL_MAX_LENGTH,
  ESTATE_FACILITY_NAME_MAX_LENGTH,
  ESTATE_FACILITY_STATES,
  ESTATE_FACILITY_TRANSITIONS,
  ESTATE_MAX_BOOKING_DAYS_AHEAD,
  ESTATE_MAX_DUE_MINOR,
  ESTATE_MAX_FACILITY_CAPACITY,
  ESTATE_MEMBER_STATES,
  ESTATE_MEMBER_TRANSITIONS,
  ESTATE_NAME_MAX_LENGTH,
  ESTATE_NOTICE_BODY_MAX_LENGTH,
  ESTATE_NOTICE_STATES,
  ESTATE_NOTICE_TRANSITIONS,
  ESTATE_PASS_CODE_LENGTH,
  ESTATE_PASS_MAX_WINDOW_SECONDS,
  ESTATE_PASS_STATES,
  ESTATE_PASS_TRANSITIONS,
  ESTATE_PAYMENT_STATES,
  ESTATE_PAYMENT_TRANSITIONS,
  ESTATE_PERIOD_STATES,
  ESTATE_PERIOD_TRANSITIONS,
  ESTATE_STATES,
  ESTATE_TRANSITIONS,
  ESTATE_UNIT_LABEL_MAX_LENGTH,
  ESTATE_VISITOR_LABEL_MAX_LENGTH,
  estateBadge,
  estateBookingBadge,
  estateItems,
  estatePassBadge,
  estatePaymentBadge,
  estateRole,
  formatEstateAmount,
  furthestBookableDate,
  parseEstateBookingWire,
  parseEstateDuePaymentWire,
  parseEstateDuePeriodWire,
  parseEstateEventWire,
  parseEstateFacilityWire,
  parseEstateMembershipWire,
  parseEstateNoticeWire,
  parseEstatePassWire,
  parseEstateWire,
  viewerEstateMembership,
} from "../src/presence/estates.js";

const ESTATE_ID = "11111111-1111-4111-8111-111111111111";
const MANAGER_ID = "44444444-4444-4444-8444-444444444444";
const MEMBER_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const HOLD_ID = "77777777-7777-4777-8777-777777777777";
const PERIOD_ID = "88888888-8888-4888-8888-888888888888";
const PAYMENT_ID = "99999999-9999-4999-8999-999999999999";
const PASS_ID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const FACILITY_ID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const BOOKING_ID = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const NOTICE_ID = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";

const ESTATE_WIRE = {
  estateId: ESTATE_ID,
  manager: MANAGER_ID,
  name: "Sunrise Estate",
  memberCount: 3,
  state: "open" as const,
  createdAt: "2026-11-26T10:00:00Z",
  closedAt: null,
};

const MEMBERS = [
  { member: MANAGER_ID, unitLabel: "A-1", state: "active" as const },
  { member: MEMBER_ID, unitLabel: "B-12", state: "active" as const },
  { member: THIRD_ID, unitLabel: null, state: "removed" as const },
];

const MEMBERSHIP_WIRE = {
  member: MEMBER_ID,
  unitLabel: "B-12",
  state: "active",
  joinedAt: "2026-11-26T10:30:00Z",
  removedAt: null,
};

const PERIOD_WIRE = {
  periodId: PERIOD_ID,
  estateId: ESTATE_ID,
  label: "2026-11",
  amountMinor: 100_000,
  currency: "NGN",
  state: "open" as const,
  createdAt: "2026-11-26T10:00:00Z",
  closedAt: null,
};

const PAYMENT_WIRE = {
  paymentId: PAYMENT_ID,
  periodId: PERIOD_ID,
  member: MEMBER_ID,
  amountMinor: 100_000,
  holdId: HOLD_ID,
  state: "held" as const,
  createdAt: "2026-11-26T11:05:00Z",
  settledAt: null,
  disputedAt: null,
};

const PASS_WIRE = {
  passId: PASS_ID,
  estateId: ESTATE_ID,
  resident: MEMBER_ID,
  visitorLabel: "Plumber John",
  validFrom: "2026-11-29T09:00:00Z",
  validTo: "2026-11-29T17:00:00Z",
  state: "active" as const,
  createdAt: "2026-11-29T08:00:00Z",
  usedAt: null,
  revokedAt: null,
};

const FACILITY_WIRE = {
  facilityId: FACILITY_ID,
  estateId: ESTATE_ID,
  name: "Clubhouse",
  capacity: 4,
  state: "open" as const,
  createdAt: "2026-11-26T10:00:00Z",
  closedAt: null,
};

const BOOKING_WIRE = {
  bookingId: BOOKING_ID,
  facilityId: FACILITY_ID,
  member: MEMBER_ID,
  slotDate: "2026-12-01",
  state: "booked" as const,
  createdAt: "2026-11-26T10:00:00Z",
  cancelledAt: null,
};

const NOTICE_WIRE = {
  noticeId: NOTICE_ID,
  estateId: ESTATE_ID,
  author: MANAGER_ID,
  body: "Water maintenance on Saturday 9am-12pm.",
  state: "live" as const,
  createdAt: "2026-11-26T10:00:00Z",
  withdrawnAt: null,
};

const EVENT_WIRE = {
  eventId: "9",
  actor: MANAGER_ID,
  fromState: "open",
  toState: "due_period_opened",
  at: "2026-11-26T12:00:00Z",
};

test("AMD-EST-01..04: the constants mirror the edge module", () => {
  // Cross-pinned: the edge mirrors the migration contract.
  const edge = readFileSync("../services/edge/src/estates.ts", "utf8");
  assert.match(edge, /ESTATE_MAX_DUE_MINOR = 5_000_000/);
  assert.match(edge, /ESTATE_PASS_MAX_WINDOW_SECONDS = 259_200/);
  assert.match(edge, /ESTATE_PASS_CODE_LENGTH = 8/);
  assert.match(edge, /ESTATE_MAX_BOOKING_DAYS_AHEAD = 30/);
  assert.match(edge, /ESTATE_MAX_FACILITY_CAPACITY = 500/);
  assert.match(edge, /ESTATE_CURRENCY = "NGN"/);
  assert.equal(ESTATE_MAX_DUE_MINOR, 5_000_000);
  assert.equal(ESTATE_PASS_MAX_WINDOW_SECONDS, 259_200);
  assert.equal(ESTATE_PASS_CODE_LENGTH, 8);
  assert.equal(ESTATE_MAX_BOOKING_DAYS_AHEAD, 30);
  assert.equal(ESTATE_MAX_FACILITY_CAPACITY, 500);
  assert.equal(ESTATE_CURRENCY, "NGN");
});

test("AMD-EST-01..05: the state machines mirror the edge module", () => {
  const edge = readFileSync("../services/edge/src/estates.ts", "utf8");
  assert.match(edge, /"open", "closed"/);
  assert.match(edge, /"active", "used", "revoked", "expired"/);
  assert.match(edge, /"booked", "cancelled", "completed"/);
  assert.deepEqual([...ESTATE_STATES], ["open", "closed"]);
  assert.deepEqual([...ESTATE_MEMBER_STATES], ["active", "removed"]);
  assert.deepEqual([...ESTATE_PERIOD_STATES], ["open", "closed"]);
  assert.deepEqual([...ESTATE_PAYMENT_STATES], [
    "held", "settled", "refunded", "disputed",
  ]);
  assert.deepEqual([...ESTATE_PASS_STATES], [
    "active", "used", "revoked", "expired",
  ]);
  assert.deepEqual([...ESTATE_FACILITY_STATES], ["open", "closed"]);
  assert.deepEqual([...ESTATE_BOOKING_STATES], [
    "booked", "cancelled", "completed",
  ]);
  assert.deepEqual([...ESTATE_NOTICE_STATES], ["live", "withdrawn"]);
});

test("AMD-EST-01..05: the transition tables mirror the migration guards", () => {
  const migration = readFileSync("../db/migrations/0043_estates.sql", "utf8");
  assert.match(migration, /OLD\.state = 'open' AND NEW\.state = 'closed'/);
  assert.match(
    migration,
    /\(OLD\.state = 'active' AND NEW\.state = 'removed'\)\s+OR \(OLD\.state = 'removed' AND NEW\.state = 'active'\)/,
  );
  assert.match(migration, /OLD\.state = 'held' AND NEW\.state = 'disputed'/);
  assert.match(
    migration,
    /OLD\.state = 'disputed' AND NEW\.state IN \('settled', 'refunded'\)/,
  );
  assert.match(
    migration,
    /OLD\.state = 'active'\s+AND NEW\.state IN \('used', 'revoked', 'expired'\)/,
  );
  assert.match(
    migration,
    /OLD\.state = 'booked'\s+AND NEW\.state IN \('cancelled', 'completed'\)/,
  );
  assert.match(migration, /OLD\.state = 'live' AND NEW\.state = 'withdrawn'/);
  assert.deepEqual([...ESTATE_TRANSITIONS], [["open", "closed"]]);
  assert.deepEqual([...ESTATE_MEMBER_TRANSITIONS], [
    ["active", "removed"], ["removed", "active"],
  ]);
  assert.deepEqual([...ESTATE_PERIOD_TRANSITIONS], [["open", "closed"]]);
  assert.deepEqual([...ESTATE_PAYMENT_TRANSITIONS], [
    ["held", "settled"],
    ["held", "refunded"],
    ["held", "disputed"],
    ["disputed", "settled"],
    ["disputed", "refunded"],
  ]);
  assert.deepEqual([...ESTATE_PASS_TRANSITIONS], [
    ["active", "used"], ["active", "revoked"], ["active", "expired"],
  ]);
  assert.deepEqual([...ESTATE_FACILITY_TRANSITIONS], [["open", "closed"]]);
  assert.deepEqual([...ESTATE_BOOKING_TRANSITIONS], [
    ["booked", "cancelled"], ["booked", "completed"],
  ]);
  assert.deepEqual([...ESTATE_NOTICE_TRANSITIONS], [["live", "withdrawn"]]);
});

test("AMD-EST-01..05: the migration bounds pin the client constants", () => {
  const migration = readFileSync("../db/migrations/0043_estates.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(amount_minor > 0 AND amount_minor <= 5000000\)/,
  );
  assert.match(migration, /CHECK \(capacity BETWEEN 1 AND 500\)/);
  assert.match(
    migration,
    /CHECK \(valid_to > valid_from\s+AND valid_to <= valid_from \+ interval '72 hours'\)/,
  );
  assert.match(migration, /char_length\(name\) BETWEEN 1 AND 120/);
  assert.match(migration, /char_length\(body\) BETWEEN 1 AND 2000/);
  assert.match(migration, /char_length\(label\) BETWEEN 1 AND 32/);
  assert.equal(ESTATE_NAME_MAX_LENGTH, 120);
  assert.equal(ESTATE_NOTICE_BODY_MAX_LENGTH, 2000);
  assert.equal(ESTATE_DUE_LABEL_MAX_LENGTH, 32);
  assert.equal(ESTATE_UNIT_LABEL_MAX_LENGTH, 64);
  assert.equal(ESTATE_VISITOR_LABEL_MAX_LENGTH, 120);
  assert.equal(ESTATE_FACILITY_NAME_MAX_LENGTH, 120);
});

test("AMD-EST-01: the estate wire parser accepts a well-formed row", () => {
  const parsed = parseEstateWire(ESTATE_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.estateId, ESTATE_ID);
  assert.equal(parsed.state, "open");
  assert.equal(parsed.memberCount, 3);
});

test("AMD-EST-01: the estate wire parser refuses tampering", () => {
  assert.equal(parseEstateWire(null), null);
  assert.equal(parseEstateWire({}), null);
  // A smuggled extra field refuses the whole row (FR-96/SEC-37).
  assert.equal(
    parseEstateWire({ ...ESTATE_WIRE, address: "12 Marina Road" }),
    null,
  );
  assert.equal(parseEstateWire({ ...ESTATE_WIRE, state: "paused" }), null);
  assert.equal(parseEstateWire({ ...ESTATE_WIRE, name: "" }), null);
  assert.equal(parseEstateWire({ ...ESTATE_WIRE, memberCount: -1 }), null);
});

test("AMD-EST-01: the membership parser is strict", () => {
  const parsed = parseEstateMembershipWire(MEMBERSHIP_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.unitLabel, "B-12");
  assert.equal(
    parseEstateMembershipWire({ ...MEMBERSHIP_WIRE, state: "left" }),
    null,
  );
  assert.equal(
    parseEstateMembershipWire({ ...MEMBERSHIP_WIRE, slot: 2 }),
    null,
  );
  const nullLabel = parseEstateMembershipWire({
    ...MEMBERSHIP_WIRE,
    unitLabel: null,
  });
  assert.ok(nullLabel);
  assert.equal(nullLabel.unitLabel, null);
});

test("AMD-EST-02: the due period and payment parsers are strict", () => {
  const period = parseEstateDuePeriodWire(PERIOD_WIRE);
  assert.ok(period);
  assert.equal(period.amountMinor, 100_000);
  assert.equal(
    parseEstateDuePeriodWire({ ...PERIOD_WIRE, currency: "USD" }),
    null,
  );
  assert.equal(
    parseEstateDuePeriodWire({ ...PERIOD_WIRE, amountMinor: 5_000_001 }),
    null,
  );
  const payment = parseEstateDuePaymentWire(PAYMENT_WIRE);
  assert.ok(payment);
  assert.equal(payment.state, "held");
  assert.equal(
    parseEstateDuePaymentWire({ ...PAYMENT_WIRE, state: "posted" }),
    null,
  );
  assert.equal(
    parseEstateDuePaymentWire({ ...PAYMENT_WIRE, codeDigest: "abc" }),
    null,
  );
});

test("AMD-EST-03: the pass parser is strict and never carries a digest", () => {
  const pass = parseEstatePassWire(PASS_WIRE);
  assert.ok(pass);
  assert.equal(pass.visitorLabel, "Plumber John");
  assert.equal(
    parseEstatePassWire({ ...PASS_WIRE, state: "pending" }),
    null,
  );
  // A digest on the wire is tampering, not data (AMD-EST-03).
  assert.equal(
    parseEstatePassWire({ ...PASS_WIRE, codeDigest: "deadbeef" }),
    null,
  );
});

test("AMD-EST-04: the facility and booking parsers are strict", () => {
  const facility = parseEstateFacilityWire(FACILITY_WIRE);
  assert.ok(facility);
  assert.equal(facility.capacity, 4);
  assert.equal(
    parseEstateFacilityWire({ ...FACILITY_WIRE, capacity: 501 }),
    null,
  );
  const booking = parseEstateBookingWire(BOOKING_WIRE);
  assert.ok(booking);
  assert.equal(booking.slotDate, "2026-12-01");
  assert.equal(
    parseEstateBookingWire({ ...BOOKING_WIRE, slotDate: "01-12-2026" }),
    null,
  );
  assert.equal(
    parseEstateBookingWire({ ...BOOKING_WIRE, state: "held" }),
    null,
  );
});

test("AMD-EST-05/06: the notice and event parsers are strict", () => {
  const notice = parseEstateNoticeWire(NOTICE_WIRE);
  assert.ok(notice);
  assert.equal(notice.state, "live");
  assert.equal(
    parseEstateNoticeWire({ ...NOTICE_WIRE, state: "deleted" }),
    null,
  );
  const event = parseEstateEventWire(EVENT_WIRE);
  assert.ok(event);
  assert.equal(event.toState, "due_period_opened");
  assert.equal(parseEstateEventWire({ ...EVENT_WIRE, eventId: "x" }), null);
});

test("AMD-EST-03: the pass draft builder refuses what the client can know", () => {
  const nowMs = Date.parse("2026-11-29T08:00:00Z");
  const good = buildEstatePassDraft(
    "Plumber John",
    "2026-11-29T08:30:00Z",
    "2026-11-29T16:00:00Z",
    nowMs,
  );
  assert.deepEqual(good, {
    ok: true,
    draft: {
      visitorLabel: "Plumber John",
      validFrom: "2026-11-29T08:30:00Z",
      validTo: "2026-11-29T16:00:00Z",
    },
  });
  assert.deepEqual(
    buildEstatePassDraft("", "2026-11-29T08:30:00Z", "2026-11-29T16:00:00Z", nowMs),
    { ok: false, refusal: "invalid_label" },
  );
  // Over the 72-hour ceiling.
  assert.deepEqual(
    buildEstatePassDraft(
      "Plumber John",
      "2026-11-29T08:30:00Z",
      "2026-12-02T09:30:00Z",
      nowMs,
    ),
    { ok: false, refusal: "invalid_window" },
  );
  // Already dead.
  assert.deepEqual(
    buildEstatePassDraft(
      "Plumber John",
      "2026-11-28T08:00:00Z",
      "2026-11-28T16:00:00Z",
      nowMs,
    ),
    { ok: false, refusal: "invalid_window" },
  );
  // Inverted span.
  assert.deepEqual(
    buildEstatePassDraft(
      "Plumber John",
      "2026-11-29T16:00:00Z",
      "2026-11-29T08:30:00Z",
      nowMs,
    ),
    { ok: false, refusal: "invalid_window" },
  );
});

test("AMD-EST-02: the due amount builder refuses what the client can know", () => {
  assert.deepEqual(buildEstateDueAmount(100_000), {
    ok: true,
    amountMinor: 100_000,
  });
  assert.deepEqual(buildEstateDueAmount(0), {
    ok: false,
    refusal: "invalid_amount",
  });
  assert.deepEqual(buildEstateDueAmount(5_000_001), {
    ok: false,
    refusal: "invalid_amount",
  });
});

test("AMD-EST-04: the furthest bookable date honours the 30-day window", () => {
  assert.equal(furthestBookableDate("2026-11-29"), "2026-12-29");
  assert.equal(furthestBookableDate("not-a-date"), "not-a-date");
});

test("AMD-EST-02/03/04: formatting, badges and action rules", () => {
  assert.equal(formatEstateAmount(100_000), "₦1,000.00");
  assert.equal(formatEstateAmount(300_000), "₦3,000.00");
  assert.equal(estateBadge("open"), "Open — residents can join");
  assert.equal(estateBadge("closed"), "Closed");
  assert.equal(estatePaymentBadge("held"), "Paid — held");
  assert.equal(estatePaymentBadge("disputed"), "In dispute");
  assert.equal(estatePassBadge("used"), "Used");
  assert.equal(estateBookingBadge("completed"), "Completed");
  assert.equal(
    estateRole({ manager: MANAGER_ID }, null, MANAGER_ID),
    "manager",
  );
  assert.equal(
    estateRole(
      { manager: MANAGER_ID },
      { state: "active" as const },
      MEMBER_ID,
    ),
    "resident",
  );
  assert.equal(
    estateRole(
      { manager: MANAGER_ID },
      { state: "active" as const },
      MANAGER_ID,
    ),
    "manager",
  );
  assert.equal(estateRole({ manager: MANAGER_ID }, null, MEMBER_ID), null);
  const mine = viewerEstateMembership(MEMBERS, MEMBER_ID);
  assert.deepEqual(mine, { state: "active", unitLabel: "B-12" });
  assert.equal(viewerEstateMembership(MEMBERS, HOLD_ID), null);
  // Join: open estate, not an active member.
  assert.equal(canJoinEstate("open", false), true);
  assert.equal(canJoinEstate("open", true), false);
  assert.equal(canJoinEstate("closed", false), false);
  // Pay: open period, active member, not yet paid.
  assert.equal(
    canPayEstateDue("open", { state: "active" as const }, false),
    true,
  );
  assert.equal(
    canPayEstateDue("open", { state: "active" as const }, true),
    false,
  );
  assert.equal(
    canPayEstateDue("open", { state: "removed" as const }, false),
    false,
  );
  assert.equal(canPayEstateDue("closed", { state: "active" as const }, false), false);
  // Collect: manager, open period, at least one held payment.
  assert.equal(canCollectEstateDue(true, "open", 2), true);
  assert.equal(canCollectEstateDue(true, "open", 0), false);
  assert.equal(canCollectEstateDue(false, "open", 2), false);
  assert.equal(canCollectEstateDue(true, "closed", 2), false);
  // Dispute: the viewer's own held payment.
  assert.equal(
    canDisputeEstateDue({ state: "held", member: MEMBER_ID }, MEMBER_ID),
    true,
  );
  assert.equal(
    canDisputeEstateDue({ state: "held", member: THIRD_ID }, MEMBER_ID),
    false,
  );
  assert.equal(
    canDisputeEstateDue({ state: "settled", member: MEMBER_ID }, MEMBER_ID),
    false,
  );
  // Pass: active member of an open estate.
  assert.equal(
    canMintEstatePass("open", { state: "active" as const }),
    true,
  );
  assert.equal(canMintEstatePass("closed", { state: "active" as const }), false);
  assert.equal(canMintEstatePass("open", null), false);
  // Book: active member on an open facility of an open estate.
  assert.equal(
    canBookEstateFacility("open", "open", { state: "active" as const }),
    true,
  );
  assert.equal(
    canBookEstateFacility("open", "closed", { state: "active" as const }),
    false,
  );
  const items = estateItems(ESTATE_WIRE);
  assert.deepEqual(items.map((i) => i.label), [
    "Estate", "State", "Residents",
  ]);
  assert.equal(items[2].value, "3");
});

test("AMD-EST: the copy registry carries the estates keys", () => {
  for (const key of [
    "ui.estates.title",
    "ui.estates.create",
    "ui.estates.join",
    "ui.estates.leave",
    "ui.estates.close",
    "ui.estates.dues",
    "ui.estates.dues.open-period",
    "ui.estates.dues.pay",
    "ui.estates.dues.collect",
    "ui.estates.dues.dispute",
    "ui.estates.passes",
    "ui.estates.passes.mint",
    "ui.estates.passes.validate",
    "ui.estates.passes.revoke",
    "ui.estates.facilities",
    "ui.estates.facilities.book",
    "ui.estates.notices",
    "ui.estates.notices.post",
    "ui.estates.kyc-required",
    "ui.estates.pass-once",
    "ui.estates.state.open",
    "ui.estates.state.closed",
    "ui.estates.payment.state.held",
    "ui.estates.payment.state.settled",
    "ui.estates.payment.state.refunded",
    "ui.estates.payment.state.disputed",
    "ui.estates.pass.state.active",
    "ui.estates.pass.state.used",
    "ui.estates.pass.state.revoked",
    "ui.estates.pass.state.expired",
    "ui.estates.booking.state.booked",
    "ui.estates.booking.state.cancelled",
    "ui.estates.booking.state.completed",
  ]) {
    assert.ok(
      Object.prototype.hasOwnProperty.call(ENGLISH_COPY, key),
      key,
    );
  }
});
