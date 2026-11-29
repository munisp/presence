/** AMD-LND-01..06: member-to-member lending — formatting, badges, wire
 * parsers, repayment maths, schedule labels, action rules, transition
 * and constant cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  buildLoanRequestDraft,
  canCancelLoanRequest,
  canConfirmRepayment,
  canDisputeRepayment,
  canForgiveLoan,
  canFundLoan,
  canRepayLoan,
  formatLendingAmount,
  LENDING_CURRENCY,
  LENDING_GRACE_DAYS,
  LENDING_LOAN_STATES,
  LENDING_LOAN_TRANSITIONS,
  LENDING_MAX_INTEREST_BPS,
  LENDING_MAX_PRINCIPAL_MINOR,
  LENDING_MAX_TERM_DAYS,
  LENDING_MIN_TERM_DAYS,
  LENDING_REPAYMENT_STATES,
  LENDING_REPAYMENT_TRANSITIONS,
  LENDING_REQUEST_TTL_DAYS,
  lendingInterestLabel,
  lendingItems,
  lendingLoanBadge,
  lendingRepaymentBadge,
  lendingRepaymentMinor,
  lendingRole,
  lendingScheduleLabel,
  liveLendingRepayment,
  parseLendingEventWire,
  parseLendingLoanWire,
  parseLendingRepaymentWire,
} from "../src/presence/lending.js";

const LOAN_ID = "11111111-1111-4111-8111-111111111111";
const BORROWER_ID = "44444444-4444-4444-8444-444444444444";
const LENDER_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const HOLD_ID = "77777777-7777-4777-8777-777777777777";
const REPAYMENT_ID = "99999999-9999-4999-8999-999999999999";

const LOAN_WIRE = {
  loanId: LOAN_ID,
  borrower: BORROWER_ID,
  lender: LENDER_ID,
  principalMinor: 1_000_000,
  interestBps: 1000,
  termDays: 30,
  currency: "NGN",
  state: "active" as const,
  createdAt: "2026-11-26T10:00:00Z",
  fundedAt: "2026-11-26T11:00:00Z",
  dueAt: "2026-12-26T11:00:00Z",
  repaidAt: null,
  defaultedAt: null,
  forgivenAt: null,
  expiredAt: null,
  cancelledAt: null,
};

const REPAYMENT_WIRE = {
  repaymentId: REPAYMENT_ID,
  loanId: LOAN_ID,
  holdId: HOLD_ID,
  amountMinor: 1_100_000,
  state: "held" as const,
  createdAt: "2026-12-20T10:00:00Z",
  settledAt: null,
  disputedAt: null,
};

const EVENT_WIRE = {
  eventId: "42",
  actor: BORROWER_ID,
  fromState: "active",
  toState: "repayment_held",
  at: "2026-12-20T10:00:00Z",
};

test("lending constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/lending.ts", "utf8");
  assert.match(edge, /LENDING_MAX_PRINCIPAL_MINOR = 5_000_000/);
  assert.match(edge, /LENDING_MIN_TERM_DAYS = 7/);
  assert.match(edge, /LENDING_MAX_TERM_DAYS = 365/);
  assert.match(edge, /LENDING_MAX_INTEREST_BPS = 2_000/);
  assert.match(edge, /LENDING_REQUEST_TTL_DAYS = 30/);
  assert.match(edge, /LENDING_GRACE_DAYS = 7/);
  assert.match(edge, /LENDING_CURRENCY = "NGN"/);
  assert.equal(LENDING_MAX_PRINCIPAL_MINOR, 5_000_000);
  assert.equal(LENDING_MIN_TERM_DAYS, 7);
  assert.equal(LENDING_MAX_TERM_DAYS, 365);
  assert.equal(LENDING_MAX_INTEREST_BPS, 2_000);
  assert.equal(LENDING_REQUEST_TTL_DAYS, 30);
  assert.equal(LENDING_GRACE_DAYS, 7);
  assert.equal(LENDING_CURRENCY, "NGN");
});

test("lending constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0044_lending.sql", "utf8");
  assert.match(migration, /CHECK \(principal_minor BETWEEN 1 AND 5000000\)/);
  assert.match(migration, /CHECK \(interest_bps BETWEEN 0 AND 2000\)/);
  assert.match(migration, /CHECK \(term_days BETWEEN 7 AND 365\)/);
  assert.match(migration, /interval '30 days'/);
  assert.match(migration, /interval '7 days'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
});

test("loan and repayment state machines mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0044_lending.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(state IN \('open', 'active', 'repaid',\s*'defaulted', 'forgiven',\s*'expired', 'cancelled'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(state IN \('held', 'settled', 'refunded',\s*'disputed'\)\)/,
  );
  assert.deepEqual(LENDING_LOAN_STATES, [
    "open", "active", "repaid", "defaulted", "forgiven",
    "expired", "cancelled",
  ]);
  assert.deepEqual(LENDING_REPAYMENT_STATES, [
    "held", "settled", "refunded", "disputed",
  ]);
  assert.deepEqual(LENDING_LOAN_TRANSITIONS, [
    ["open", "active"],
    ["open", "expired"],
    ["open", "cancelled"],
    ["active", "repaid"],
    ["active", "defaulted"],
    ["active", "forgiven"],
    ["defaulted", "forgiven"],
  ]);
  assert.deepEqual(LENDING_REPAYMENT_TRANSITIONS, [
    ["held", "settled"],
    ["held", "refunded"],
    ["held", "disputed"],
    ["disputed", "settled"],
    ["disputed", "refunded"],
  ]);
});

test("parseLendingLoanWire accepts the wire shape and drops junk", () => {
  const parsed = parseLendingLoanWire(LOAN_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "active");
  assert.equal(parsed.lender, LENDER_ID);
  assert.equal(parseLendingLoanWire({ ...LOAN_WIRE, extra: 1 }), null);
  assert.equal(parseLendingLoanWire({ ...LOAN_WIRE, lender: 7 }), null);
  assert.equal(parseLendingLoanWire({ ...LOAN_WIRE, currency: "USD" }), null);
  assert.equal(
    parseLendingLoanWire({ ...LOAN_WIRE, principalMinor: 5_000_001 }),
    null,
  );
  assert.equal(
    parseLendingLoanWire({ ...LOAN_WIRE, interestBps: 2001 }),
    null,
  );
  assert.equal(parseLendingLoanWire({ ...LOAN_WIRE, termDays: 6 }), null);
  assert.equal(parseLendingLoanWire({ ...LOAN_WIRE, state: "stalled" }), null);
  assert.equal(parseLendingLoanWire(null), null);
  const open = parseLendingLoanWire({
    ...LOAN_WIRE, state: "open", lender: null, fundedAt: null, dueAt: null,
  });
  assert.ok(open);
  assert.equal(open.lender, null);
});

test("parseLendingRepaymentWire accepts the wire shape and drops junk", () => {
  const parsed = parseLendingRepaymentWire(REPAYMENT_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.amountMinor, 1_100_000);
  assert.equal(parseLendingRepaymentWire({ ...REPAYMENT_WIRE, extra: 1 }), null);
  assert.equal(
    parseLendingRepaymentWire({ ...REPAYMENT_WIRE, amountMinor: 0 }),
    null,
  );
  assert.equal(
    parseLendingRepaymentWire({ ...REPAYMENT_WIRE, state: "lost" }),
    null,
  );
  assert.equal(parseLendingRepaymentWire("nope"), null);
});

test("parseLendingEventWire accepts markers and drops junk", () => {
  const parsed = parseLendingEventWire(EVENT_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.toState, "repayment_held");
  const janitor = parseLendingEventWire({
    ...EVENT_WIRE, actor: null, fromState: "open", toState: "expired",
  });
  assert.ok(janitor);
  assert.equal(parseLendingEventWire({ ...EVENT_WIRE, eventId: 42 }), null);
  assert.equal(parseLendingEventWire({ ...EVENT_WIRE, extra: 1 }), null);
});

test("buildLoanRequestDraft mirrors the AMD-LND-01 bounds", () => {
  assert.deepEqual(buildLoanRequestDraft(1_000_000, 1000, 30), {
    ok: true,
    draft: { principalMinor: 1_000_000, interestBps: 1000, termDays: 30 },
  });
  assert.deepEqual(buildLoanRequestDraft(0, 1000, 30), {
    ok: false, refusal: "invalid_principal",
  });
  assert.deepEqual(buildLoanRequestDraft(5_000_001, 1000, 30), {
    ok: false, refusal: "invalid_principal",
  });
  assert.deepEqual(buildLoanRequestDraft(1000, -1, 30), {
    ok: false, refusal: "invalid_interest",
  });
  assert.deepEqual(buildLoanRequestDraft(1000, 2001, 30), {
    ok: false, refusal: "invalid_interest",
  });
  assert.deepEqual(buildLoanRequestDraft(1000, 100, 6), {
    ok: false, refusal: "invalid_term",
  });
  assert.deepEqual(buildLoanRequestDraft(1000, 100, 366), {
    ok: false, refusal: "invalid_term",
  });
});

test("lendingRepaymentMinor is the definer's truncating bps maths", () => {
  assert.equal(lendingRepaymentMinor(1_000_000, 1000), 1_100_000);
  assert.equal(lendingRepaymentMinor(400_000, 500), 420_000);
  assert.equal(lendingRepaymentMinor(200_000, 0), 200_000);
  // truncation: 999_999 * 333 / 10000 = 33299.9667 -> 33299
  assert.equal(lendingRepaymentMinor(999_999, 333), 1_033_298);
  const migration = readFileSync("../db/migrations/0044_lending.sql", "utf8");
  assert.match(
    migration,
    /v_l\.principal_minor \* v_l\.interest_bps\) \/ 10000/,
  );
});

test("formatLendingAmount and lendingInterestLabel are deterministic", () => {
  assert.equal(formatLendingAmount(1_100_000), "₦11,000.00");
  assert.equal(formatLendingAmount(50), "₦0.50");
  assert.equal(formatLendingAmount(-200_000), "-₦2,000.00");
  assert.equal(lendingInterestLabel(1000), "10%");
  assert.equal(lendingInterestLabel(250), "2.5%");
  assert.equal(lendingInterestLabel(0), "0%");
  assert.equal(lendingInterestLabel(2000), "20%");
});

test("badges cover every state", () => {
  for (const state of LENDING_LOAN_STATES) {
    assert.ok(lendingLoanBadge(state).length > 0, state);
  }
  for (const state of LENDING_REPAYMENT_STATES) {
    assert.ok(lendingRepaymentBadge(state).length > 0, state);
  }
});

test("lendingScheduleLabel counts days to due and through grace", () => {
  const due = "2026-12-26T11:00:00Z";
  const dueMs = Date.parse(due);
  assert.equal(
    lendingScheduleLabel("active", due, dueMs - 10 * 86_400_000),
    "Due in 10 days",
  );
  assert.equal(
    lendingScheduleLabel("active", due, dueMs - 86_400_000),
    "Due in 1 day",
  );
  assert.equal(
    lendingScheduleLabel("active", due, dueMs + 2 * 86_400_000),
    "Grace — 5 days left",
  );
  assert.equal(
    lendingScheduleLabel("active", due, dueMs + 8 * 86_400_000),
    "Past grace — defaults on the next sweep",
  );
  assert.equal(lendingScheduleLabel("open", null, dueMs), null);
  assert.equal(lendingScheduleLabel("repaid", due, dueMs), null);
});

test("action rules mirror the definer roles", () => {
  const open = { state: "open" as const, borrower: BORROWER_ID, lender: null };
  const active = {
    state: "active" as const, borrower: BORROWER_ID, lender: LENDER_ID,
  };
  assert.equal(canFundLoan(open, LENDER_ID), true);
  assert.equal(canFundLoan(open, BORROWER_ID), false);
  assert.equal(canFundLoan(active, LENDER_ID), false);
  assert.equal(canCancelLoanRequest(open, BORROWER_ID), true);
  assert.equal(canCancelLoanRequest(open, LENDER_ID), false);
  assert.equal(canCancelLoanRequest(active, BORROWER_ID), false);
  assert.equal(canRepayLoan(active, false, BORROWER_ID), true);
  assert.equal(canRepayLoan(active, true, BORROWER_ID), false);
  assert.equal(canRepayLoan(active, false, LENDER_ID), false);
  const held = { state: "held" as const };
  const disputed = { state: "disputed" as const };
  assert.equal(canConfirmRepayment(active, held, LENDER_ID), true);
  assert.equal(canConfirmRepayment(active, held, BORROWER_ID), false);
  assert.equal(canConfirmRepayment(active, disputed, LENDER_ID), false);
  assert.equal(canConfirmRepayment(active, null, LENDER_ID), false);
  assert.equal(canDisputeRepayment(active, held, BORROWER_ID), true);
  assert.equal(canDisputeRepayment(active, held, LENDER_ID), false);
  assert.equal(canDisputeRepayment(active, disputed, BORROWER_ID), false);
  assert.equal(canForgiveLoan(active, false, LENDER_ID), true);
  assert.equal(canForgiveLoan(active, true, LENDER_ID), false);
  assert.equal(canForgiveLoan(active, false, BORROWER_ID), false);
  const defaulted = { ...active, state: "defaulted" as const };
  assert.equal(canForgiveLoan(defaulted, false, LENDER_ID), true);
  assert.equal(canForgiveLoan(open, false, LENDER_ID), false);
  assert.equal(liveLendingRepayment([held]), true);
  assert.equal(liveLendingRepayment([disputed]), true);
  assert.equal(liveLendingRepayment([{ state: "settled" }]), false);
  assert.equal(liveLendingRepayment([{ state: "refunded" }]), false);
  assert.equal(lendingRole(active, BORROWER_ID), "borrower");
  assert.equal(lendingRole(active, LENDER_ID), "lender");
  assert.equal(lendingRole(active, THIRD_ID), null);
});

test("lendingItems renders the card rows in order", () => {
  const items = lendingItems({
    state: "open", principalMinor: 1_000_000, interestBps: 1000, termDays: 30,
  });
  assert.deepEqual(items, [
    { label: "Principal", value: "₦10,000.00" },
    { label: "Interest", value: "10%" },
    { label: "Repays", value: "₦11,000.00" },
    { label: "Term", value: "30 days" },
    { label: "State", value: "Open — awaiting a lender" },
  ]);
});

test("lending copy keys exist", () => {
  const keys = [
    "ui.lending.title",
    "ui.lending.request",
    "ui.lending.open-requests",
    "ui.lending.my-requests",
    "ui.lending.my-loans",
    "ui.lending.fund",
    "ui.lending.cancel",
    "ui.lending.repay",
    "ui.lending.confirm",
    "ui.lending.forgive",
    "ui.lending.dispute",
    "ui.lending.kyc-required",
    "ui.lending.adult-required",
    "ui.lending.one-shot",
    "ui.lending.state.open",
    "ui.lending.state.active",
    "ui.lending.state.repaid",
    "ui.lending.state.defaulted",
    "ui.lending.state.forgiven",
    "ui.lending.state.expired",
    "ui.lending.state.cancelled",
    "ui.lending.repayment.state.held",
    "ui.lending.repayment.state.settled",
    "ui.lending.repayment.state.refunded",
    "ui.lending.repayment.state.disputed",
  ];
  for (const key of keys) {
    assert.ok(
      (ENGLISH_COPY as Record<string, string>)[key]?.length > 0,
      key,
    );
  }
});
