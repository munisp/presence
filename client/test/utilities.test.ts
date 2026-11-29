/** AMD-BIL-01..06: bills and utilities — formatting, badges, wire
 * parsers, draft refusals, masking, action rules, transition and
 * constant cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  BILL_CURRENCY,
  BILL_FAILURE_REASONS,
  BILL_MAX_AMOUNT_MINOR,
  BILL_PAYMENT_STATES,
  BILL_PAYMENT_TRANSITIONS,
  BILL_PENDING_TIMEOUT_HOURS,
  BILLER_CATEGORIES,
  billFailureLabel,
  billItems,
  billPaymentBadge,
  billerCategoryLabel,
  buildPayBillDraft,
  canCancelBillPayment,
  formatBillAmount,
  maskAccountRef,
  parseBillLogWire,
  parseBillPaymentWire,
  parseBillerWire,
} from "../src/presence/utilities.js";

const PAYMENT_ID = "11111111-1111-4111-8111-111111111111";
const PAYER_ID = "44444444-4444-4444-8444-444444444444";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const MOD_ID = "99999999-9999-4999-8999-999999999999";

const BILLER_WIRE = {
  slug: "eko-power",
  label: "Eko Power Prepaid",
  category: "power" as const,
  accountLabel: "Meter number",
  accountPattern: "^[0-9]{11,13}$",
  minMinor: 50_000,
  maxMinor: 10_000_000,
};

const PAYMENT_WIRE = {
  paymentId: PAYMENT_ID,
  payer: PAYER_ID,
  billerSlug: "eko-power",
  billerLabel: "Eko Power Prepaid",
  category: "power" as const,
  accountRef: "12345678901",
  amountMinor: 250_000,
  currency: "NGN",
  state: "pending" as const,
  receiptRef: null,
  receiptToken: null,
  failureReason: null,
  createdAt: "2026-11-29T10:00:00Z",
  settledAt: null,
  failedAt: null,
  cancelledAt: null,
  reversedAt: null,
};

const LOG_WIRE = {
  entryId: "42",
  paymentId: PAYMENT_ID,
  actor: PAYER_ID,
  fromState: null,
  toState: "pending",
  at: "2026-11-29T10:00:00Z",
};

test("utilities constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/utilities.ts", "utf8");
  assert.match(edge, /BILL_MAX_AMOUNT_MINOR = 10_000_000/);
  assert.match(edge, /BILL_PENDING_TIMEOUT_HOURS = 24/);
  assert.match(edge, /BILL_CURRENCY = "NGN"/);
  assert.equal(BILL_MAX_AMOUNT_MINOR, 10_000_000);
  assert.equal(BILL_PENDING_TIMEOUT_HOURS, 24);
  assert.equal(BILL_CURRENCY, "NGN");
});

test("utilities constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0048_utilities.sql", "utf8");
  assert.match(migration, /CHECK \(char_length\(account_ref\) BETWEEN 1 AND 40\)/);
  assert.match(migration, /CHECK \(amount_minor BETWEEN 1 AND 10000000\)/);
  assert.match(migration, /interval '24 hours'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
  assert.match(migration, /CHECK \(kind IN \('user', 'platform', 'biller'\)\)/);
});

test("payment state machine and categories mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0048_utilities.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(state IN \('pending', 'settled', 'failed',\s*'cancelled', 'reversed'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(category IN \('power', 'water', 'data',\s*'tv'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(failure_reason IN \('biller_inactive',\s*'account_ref_rejected',\s*'settlement_timeout'\)\)/,
  );
  assert.deepEqual(BILL_PAYMENT_STATES, [
    "pending", "settled", "failed", "cancelled", "reversed",
  ]);
  assert.deepEqual(BILLER_CATEGORIES, ["power", "water", "data", "tv"]);
  assert.deepEqual(BILL_FAILURE_REASONS, [
    "biller_inactive", "account_ref_rejected", "settlement_timeout",
  ]);
  assert.deepEqual(BILL_PAYMENT_TRANSITIONS, [
    ["pending", "settled"],
    ["pending", "failed"],
    ["pending", "cancelled"],
    ["settled", "reversed"],
  ]);
});

test("parseBillerWire accepts the wire shape and drops junk", () => {
  const parsed = parseBillerWire(BILLER_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.slug, "eko-power");
  assert.equal(parsed.minMinor, 50_000);
  assert.equal(parseBillerWire({ ...BILLER_WIRE, extra: 1 }), null);
  assert.equal(parseBillerWire({ ...BILLER_WIRE, slug: "Bad Slug" }), null);
  assert.equal(parseBillerWire({ ...BILLER_WIRE, category: "fuel" }), null);
  assert.equal(parseBillerWire({ ...BILLER_WIRE, minMinor: 0 }), null);
  assert.equal(
    parseBillerWire({ ...BILLER_WIRE, maxMinor: 10_000_001 }),
    null,
  );
  assert.equal(
    parseBillerWire({ ...BILLER_WIRE, minMinor: 200_000, maxMinor: 100_000 }),
    null,
  );
  assert.equal(parseBillerWire(null), null);
});

test("parseBillPaymentWire accepts the wire shape and drops junk", () => {
  const parsed = parseBillPaymentWire(PAYMENT_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "pending");
  assert.equal(parsed.payer, PAYER_ID);
  assert.equal(parseBillPaymentWire({ ...PAYMENT_WIRE, extra: 1 }), null);
  assert.equal(parseBillPaymentWire({ ...PAYMENT_WIRE, currency: "USD" }), null);
  assert.equal(parseBillPaymentWire({ ...PAYMENT_WIRE, accountRef: "" }), null);
  assert.equal(
    parseBillPaymentWire({ ...PAYMENT_WIRE, amountMinor: 0 }),
    null,
  );
  assert.equal(
    parseBillPaymentWire({ ...PAYMENT_WIRE, amountMinor: 10_000_001 }),
    null,
  );
  assert.equal(parseBillPaymentWire({ ...PAYMENT_WIRE, state: "lost" }), null);
  assert.equal(
    parseBillPaymentWire({ ...PAYMENT_WIRE, failureReason: "vibes" }),
    null,
  );
  assert.equal(parseBillPaymentWire("nope"), null);
  const settled = parseBillPaymentWire({
    ...PAYMENT_WIRE,
    state: "settled",
    receiptRef: "BIL-ABCDEF012345",
    receiptToken: "3544 8816 7167 9387 3087",
    settledAt: "2026-11-29T10:05:00Z",
  });
  assert.ok(settled);
  assert.equal(settled.receiptRef, "BIL-ABCDEF012345");
  const failed = parseBillPaymentWire({
    ...PAYMENT_WIRE,
    state: "failed",
    failureReason: "settlement_timeout",
    failedAt: "2026-11-30T10:00:00Z",
  });
  assert.ok(failed);
  assert.equal(failed.failureReason, "settlement_timeout");
});

test("parseBillLogWire accepts markers and drops junk", () => {
  const parsed = parseBillLogWire(LOG_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.toState, "pending");
  const lifecycle = parseBillLogWire({
    ...LOG_WIRE, actor: null, fromState: "pending", toState: "settled",
  });
  assert.ok(lifecycle);
  assert.equal(parseBillLogWire({ ...LOG_WIRE, entryId: 42 }), null);
  assert.equal(parseBillLogWire({ ...LOG_WIRE, extra: 1 }), null);
});

test("buildPayBillDraft mirrors the AMD-BIL-02 bounds", () => {
  assert.deepEqual(
    buildPayBillDraft(parseBillerWire(BILLER_WIRE), "12345678901", 250_000),
    {
      ok: true,
      draft: {
        billerSlug: "eko-power",
        accountRef: "12345678901",
        amountMinor: 250_000,
      },
    },
  );
  assert.deepEqual(
    buildPayBillDraft(null, "12345678901", 250_000),
    { ok: false, refusal: "invalid_biller" },
  );
  assert.deepEqual(
    buildPayBillDraft(parseBillerWire(BILLER_WIRE), "123", 250_000),
    { ok: false, refusal: "invalid_account_ref" },
  );
  assert.deepEqual(
    buildPayBillDraft(parseBillerWire(BILLER_WIRE), "", 250_000),
    { ok: false, refusal: "invalid_account_ref" },
  );
  assert.deepEqual(
    buildPayBillDraft(parseBillerWire(BILLER_WIRE), "12345678901", 40_000),
    { ok: false, refusal: "invalid_amount" },
  );
  assert.deepEqual(
    buildPayBillDraft(parseBillerWire(BILLER_WIRE), "12345678901", 10_000_001),
    { ok: false, refusal: "invalid_amount" },
  );
});

test("formatBillAmount and labels are deterministic", () => {
  assert.equal(formatBillAmount(250_000), "₦2,500.00");
  assert.equal(formatBillAmount(50), "₦0.50");
  assert.equal(formatBillAmount(-200_000), "-₦2,000.00");
  assert.equal(billerCategoryLabel("power"), "Power");
  assert.equal(billerCategoryLabel("tv"), "TV");
});

test("badges cover every state and every failure reason", () => {
  for (const state of BILL_PAYMENT_STATES) {
    assert.ok(billPaymentBadge(state).length > 0, state);
  }
  for (const category of BILLER_CATEGORIES) {
    assert.ok(billerCategoryLabel(category).length > 0, category);
  }
  for (const reason of BILL_FAILURE_REASONS) {
    assert.ok(billFailureLabel(reason).length > 0, reason);
  }
});

test("maskAccountRef shows only the last four characters", () => {
  assert.equal(maskAccountRef("12345678901"), "••••8901");
  assert.equal(maskAccountRef("1234"), "1234");
  assert.equal(maskAccountRef("08031234567"), "••••4567");
});

test("the cancel action exists only for the payer while pending", () => {
  const pending = { state: "pending" as const, payer: PAYER_ID };
  assert.equal(canCancelBillPayment(pending, PAYER_ID), true);
  assert.equal(canCancelBillPayment(pending, THIRD_ID), false);
  assert.equal(canCancelBillPayment(pending, MOD_ID), false);
  assert.equal(
    canCancelBillPayment({ ...pending, state: "settled" }, PAYER_ID),
    false,
  );
  assert.equal(
    canCancelBillPayment({ ...pending, state: "failed" }, PAYER_ID),
    false,
  );
});

test("billItems renders the receipt and token only once settled", () => {
  const pending = billItems(PAYMENT_WIRE);
  assert.deepEqual(pending.map((i) => i.label), [
    "Biller", "Category", "Account", "Amount", "State",
  ]);
  assert.equal(pending[2].value, "••••8901");
  const settled = billItems({
    ...PAYMENT_WIRE,
    state: "settled" as const,
    receiptRef: "BIL-ABCDEF012345",
    receiptToken: "3544 8816 7167 9387 3087",
  });
  assert.deepEqual(settled.map((i) => i.label), [
    "Biller", "Category", "Account", "Amount", "State", "Receipt", "Token",
  ]);
  const failed = billItems({
    ...PAYMENT_WIRE,
    state: "failed" as const,
    failureReason: "biller_inactive" as const,
  });
  assert.deepEqual(failed.map((i) => i.label), [
    "Biller", "Category", "Account", "Amount", "State", "Reason",
  ]);
  assert.equal(failed[5].value, "The biller is unavailable");
});

test("copy registry carries the utilities keys", () => {
  for (const key of [
    "ui.utilities.title",
    "ui.utilities.pay",
    "ui.utilities.my-payments",
    "ui.utilities.cancel",
    "ui.utilities.kyc-required",
    "ui.utilities.escrow",
    "ui.utilities.state.pending",
    "ui.utilities.state.settled",
    "ui.utilities.state.failed",
    "ui.utilities.state.cancelled",
    "ui.utilities.state.reversed",
    "ui.utilities.failure.biller_inactive",
    "ui.utilities.failure.account_ref_rejected",
    "ui.utilities.failure.settlement_timeout",
    "ui.utilities.category.power",
    "ui.utilities.category.water",
    "ui.utilities.category.data",
    "ui.utilities.category.tv",
    "ui.utilities.receipt",
    "ui.utilities.token",
  ]) {
    assert.ok(key in ENGLISH_COPY, key);
  }
});
