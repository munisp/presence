/** AMD-INV-01..06: investments — formatting, badges, wire parsers,
 * draft refusals, payout projection, action rules, transition and
 * constant cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  INVEST_CONFIRMATION_TIMEOUT_HOURS,
  INVEST_CURRENCY,
  INVEST_FAILURE_REASONS,
  INVEST_MAX_AMOUNT_MINOR,
  INVEST_POSITION_STATES,
  INVEST_POSITION_TRANSITIONS,
  INVEST_PRODUCT_CATEGORIES,
  INVEST_RISK_LEVELS,
  buildSubscribeDraft,
  canCancelInvestment,
  formatInvestAmount,
  investCategoryLabel,
  investFailureLabel,
  investItems,
  investPositionBadge,
  investRiskLabel,
  parseInvestmentLogWire,
  parseInvestmentPositionWire,
  parseInvestmentProductWire,
  projectPayout,
} from "../src/presence/investments.js";

const POSITION_ID = "11111111-1111-4111-8111-111111111111";
const INVESTOR_ID = "44444444-4444-4444-8444-444444444444";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const MOD_ID = "99999999-9999-4999-8999-999999999999";

const PRODUCT_WIRE = {
  slug: "mmf-naira",
  label: "Naira Money Market Fund",
  category: "money-market" as const,
  risk: "low" as const,
  termDays: 90,
  yieldBps: 450,
  minMinor: 100_000,
  maxMinor: 10_000_000,
};

const POSITION_WIRE = {
  positionId: POSITION_ID,
  investor: INVESTOR_ID,
  productSlug: "mmf-naira",
  productLabel: "Naira Money Market Fund",
  category: "money-market" as const,
  risk: "low" as const,
  termDays: 90,
  yieldBps: 450,
  amountMinor: 500_000,
  payoutMinor: null,
  currency: "NGN",
  state: "held" as const,
  receiptRef: null,
  failureReason: null,
  createdAt: "2026-11-29T10:00:00Z",
  activeAt: null,
  maturityAt: null,
  paidAt: null,
  failedAt: null,
  cancelledAt: null,
  reversedAt: null,
};

const LOG_WIRE = {
  entryId: "42",
  positionId: POSITION_ID,
  actor: INVESTOR_ID,
  fromState: null,
  toState: "held",
  at: "2026-11-29T10:00:00Z",
};

test("investments constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/investments.ts", "utf8");
  assert.match(edge, /INVEST_MAX_AMOUNT_MINOR = 10_000_000/);
  assert.match(edge, /INVEST_CONFIRMATION_TIMEOUT_HOURS = 24/);
  assert.match(edge, /INVEST_CURRENCY = "NGN"/);
  assert.equal(INVEST_MAX_AMOUNT_MINOR, 10_000_000);
  assert.equal(INVEST_CONFIRMATION_TIMEOUT_HOURS, 24);
  assert.equal(INVEST_CURRENCY, "NGN");
});

test("investments constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0049_investments.sql", "utf8");
  assert.match(migration, /CHECK \(amount_minor BETWEEN 1 AND 10000000\)/);
  assert.match(migration, /interval '24 hours'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
  assert.match(
    migration,
    /CHECK \(kind IN \('user', 'platform', 'biller', 'product'\)\)/,
  );
  assert.match(migration, /CHECK \(term_days BETWEEN 30 AND 365\)/);
  assert.match(migration, /CHECK \(yield_bps BETWEEN 1 AND 2000\)/);
});

test("position state machine, categories and risks mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0049_investments.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(state IN \('held', 'active', 'paid', 'failed',\s*'cancelled', 'reversed'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(category IN \('money-market', 'fixed-income',\s*'agri', 'real-estate'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(risk IN \('low', 'moderate', 'high'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(failure_reason IN \('product_inactive',\s*'confirmation_timeout'\)\)/,
  );
  assert.deepEqual(INVEST_POSITION_STATES, [
    "held", "active", "paid", "failed", "cancelled", "reversed",
  ]);
  assert.deepEqual(INVEST_PRODUCT_CATEGORIES, [
    "money-market", "fixed-income", "agri", "real-estate",
  ]);
  assert.deepEqual(INVEST_RISK_LEVELS, ["low", "moderate", "high"]);
  assert.deepEqual(INVEST_FAILURE_REASONS, [
    "product_inactive", "confirmation_timeout",
  ]);
  assert.deepEqual(INVEST_POSITION_TRANSITIONS, [
    ["held", "active"],
    ["held", "failed"],
    ["held", "cancelled"],
    ["active", "paid"],
    ["paid", "reversed"],
  ]);
});

test("parseInvestmentProductWire accepts the wire shape and drops junk", () => {
  const parsed = parseInvestmentProductWire(PRODUCT_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.slug, "mmf-naira");
  assert.equal(parsed.yieldBps, 450);
  assert.equal(parseInvestmentProductWire({ ...PRODUCT_WIRE, extra: 1 }), null);
  assert.equal(
    parseInvestmentProductWire({ ...PRODUCT_WIRE, slug: "Bad Slug" }),
    null,
  );
  assert.equal(
    parseInvestmentProductWire({ ...PRODUCT_WIRE, category: "crypto" }),
    null,
  );
  assert.equal(
    parseInvestmentProductWire({ ...PRODUCT_WIRE, risk: "extreme" }),
    null,
  );
  assert.equal(
    parseInvestmentProductWire({ ...PRODUCT_WIRE, termDays: 10 }),
    null,
  );
  assert.equal(
    parseInvestmentProductWire({ ...PRODUCT_WIRE, yieldBps: 2001 }),
    null,
  );
  assert.equal(
    parseInvestmentProductWire({ ...PRODUCT_WIRE, maxMinor: 10_000_001 }),
    null,
  );
  assert.equal(
    parseInvestmentProductWire({
      ...PRODUCT_WIRE, minMinor: 200_000, maxMinor: 100_000,
    }),
    null,
  );
  assert.equal(parseInvestmentProductWire(null), null);
});

test("parseInvestmentPositionWire accepts the wire shape and drops junk", () => {
  const parsed = parseInvestmentPositionWire(POSITION_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "held");
  assert.equal(parsed.investor, INVESTOR_ID);
  assert.equal(parseInvestmentPositionWire({ ...POSITION_WIRE, extra: 1 }), null);
  assert.equal(
    parseInvestmentPositionWire({ ...POSITION_WIRE, currency: "USD" }),
    null,
  );
  assert.equal(
    parseInvestmentPositionWire({ ...POSITION_WIRE, amountMinor: 0 }),
    null,
  );
  assert.equal(
    parseInvestmentPositionWire({ ...POSITION_WIRE, amountMinor: 10_000_001 }),
    null,
  );
  assert.equal(
    parseInvestmentPositionWire({ ...POSITION_WIRE, state: "lost" }),
    null,
  );
  assert.equal(
    parseInvestmentPositionWire({ ...POSITION_WIRE, failureReason: "vibes" }),
    null,
  );
  assert.equal(
    parseInvestmentPositionWire({ ...POSITION_WIRE, payoutMinor: 0 }),
    null,
  );
  assert.equal(parseInvestmentPositionWire("nope"), null);
  const paid = parseInvestmentPositionWire({
    ...POSITION_WIRE,
    state: "paid",
    payoutMinor: 522_500,
    receiptRef: "INV-ABCDEF012345",
    activeAt: "2026-11-29T10:05:00Z",
    maturityAt: "2027-02-27T10:05:00Z",
    paidAt: "2027-02-27T10:10:00Z",
  });
  assert.ok(paid);
  assert.equal(paid.receiptRef, "INV-ABCDEF012345");
  assert.equal(paid.payoutMinor, 522_500);
  const failed = parseInvestmentPositionWire({
    ...POSITION_WIRE,
    state: "failed",
    failureReason: "confirmation_timeout",
    failedAt: "2026-11-30T10:00:00Z",
  });
  assert.ok(failed);
  assert.equal(failed.failureReason, "confirmation_timeout");
});

test("parseInvestmentLogWire accepts markers and drops junk", () => {
  const parsed = parseInvestmentLogWire(LOG_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.toState, "held");
  const lifecycle = parseInvestmentLogWire({
    ...LOG_WIRE, actor: null, fromState: "held", toState: "active",
  });
  assert.ok(lifecycle);
  assert.equal(parseInvestmentLogWire({ ...LOG_WIRE, entryId: 42 }), null);
  assert.equal(parseInvestmentLogWire({ ...LOG_WIRE, extra: 1 }), null);
});

test("buildSubscribeDraft mirrors the AMD-INV-03 bounds", () => {
  assert.deepEqual(
    buildSubscribeDraft(parseInvestmentProductWire(PRODUCT_WIRE), 500_000),
    {
      ok: true,
      draft: { productSlug: "mmf-naira", amountMinor: 500_000 },
    },
  );
  assert.deepEqual(
    buildSubscribeDraft(null, 500_000),
    { ok: false, refusal: "invalid_product" },
  );
  assert.deepEqual(
    buildSubscribeDraft(parseInvestmentProductWire(PRODUCT_WIRE), 50_000),
    { ok: false, refusal: "invalid_amount" },
  );
  assert.deepEqual(
    buildSubscribeDraft(parseInvestmentProductWire(PRODUCT_WIRE), 10_000_001),
    { ok: false, refusal: "invalid_amount" },
  );
});

test("projectPayout mirrors the migration's integer arithmetic", () => {
  assert.equal(projectPayout(500_000, 450), 522_500);
  assert.equal(projectPayout(1_000_000, 1800), 1_180_000);
  assert.equal(projectPayout(250_000, 1200), 280_000);
  assert.equal(projectPayout(999, 1), 999); // floors to the minor unit
});

test("formatInvestAmount and labels are deterministic", () => {
  assert.equal(formatInvestAmount(500_000), "₦5,000.00");
  assert.equal(formatInvestAmount(50), "₦0.50");
  assert.equal(formatInvestAmount(-200_000), "-₦2,000.00");
  assert.equal(investCategoryLabel("money-market"), "Money market");
  assert.equal(investCategoryLabel("real-estate"), "Real estate");
  assert.equal(investRiskLabel("low"), "Low risk");
  assert.equal(investRiskLabel("high"), "High risk");
});

test("badges cover every state, category, risk and failure reason", () => {
  for (const state of INVEST_POSITION_STATES) {
    assert.ok(investPositionBadge(state).length > 0, state);
  }
  for (const category of INVEST_PRODUCT_CATEGORIES) {
    assert.ok(investCategoryLabel(category).length > 0, category);
  }
  for (const risk of INVEST_RISK_LEVELS) {
    assert.ok(investRiskLabel(risk).length > 0, risk);
  }
  for (const reason of INVEST_FAILURE_REASONS) {
    assert.ok(investFailureLabel(reason).length > 0, reason);
  }
});

test("the cancel action exists only for the investor while held", () => {
  const held = { state: "held" as const, investor: INVESTOR_ID };
  assert.equal(canCancelInvestment(held, INVESTOR_ID), true);
  assert.equal(canCancelInvestment(held, THIRD_ID), false);
  assert.equal(canCancelInvestment(held, MOD_ID), false);
  assert.equal(
    canCancelInvestment({ ...held, state: "active" }, INVESTOR_ID),
    false,
  );
  assert.equal(
    canCancelInvestment({ ...held, state: "paid" }, INVESTOR_ID),
    false,
  );
});

test("investItems renders the payout once pinned and the receipt once paid", () => {
  const held = investItems(POSITION_WIRE);
  assert.deepEqual(held.map((i) => i.label), [
    "Product", "Category", "Risk", "Amount", "State",
  ]);
  const active = investItems({
    ...POSITION_WIRE,
    state: "active" as const,
    payoutMinor: 522_500,
  });
  assert.deepEqual(active.map((i) => i.label), [
    "Product", "Category", "Risk", "Amount", "State", "Payout",
  ]);
  assert.equal(active[5].value, "₦5,225.00");
  const paid = investItems({
    ...POSITION_WIRE,
    state: "paid" as const,
    payoutMinor: 522_500,
    receiptRef: "INV-ABCDEF012345",
  });
  assert.deepEqual(paid.map((i) => i.label), [
    "Product", "Category", "Risk", "Amount", "State", "Payout", "Receipt",
  ]);
  const failed = investItems({
    ...POSITION_WIRE,
    state: "failed" as const,
    failureReason: "product_inactive" as const,
  });
  assert.deepEqual(failed.map((i) => i.label), [
    "Product", "Category", "Risk", "Amount", "State", "Reason",
  ]);
  assert.equal(failed[5].value, "The product is unavailable");
});

test("copy registry carries the investments keys", () => {
  for (const key of [
    "ui.investments.title",
    "ui.investments.products",
    "ui.investments.subscribe",
    "ui.investments.my-positions",
    "ui.investments.cancel",
    "ui.investments.opt-in-required",
    "ui.investments.kyc-required",
    "ui.investments.adult-required",
    "ui.investments.declared-yield",
    "ui.investments.locked",
    "ui.investments.escrow",
    "ui.investments.state.held",
    "ui.investments.state.active",
    "ui.investments.state.paid",
    "ui.investments.state.failed",
    "ui.investments.state.cancelled",
    "ui.investments.state.reversed",
    "ui.investments.failure.product_inactive",
    "ui.investments.failure.confirmation_timeout",
    "ui.investments.category.money-market",
    "ui.investments.category.fixed-income",
    "ui.investments.category.agri",
    "ui.investments.category.real-estate",
    "ui.investments.risk.low",
    "ui.investments.risk.moderate",
    "ui.investments.risk.high",
    "ui.investments.receipt",
  ]) {
    assert.ok(key in ENGLISH_COPY, key);
  }
});
