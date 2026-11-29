/** AMD-INS-01..06: member-to-member micro-cover — formatting, badges,
 * wire parsers, draft refusals, cover labels, action rules, transition
 * and constant cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  buildCoverRequestDraft,
  canCancelCoverRequest,
  canDecideClaim,
  canDisputeClaim,
  canFileClaim,
  canUnderwritePolicy,
  formatInsuranceAmount,
  INSURANCE_CATEGORIES,
  INSURANCE_CLAIM_STATES,
  INSURANCE_CLAIM_TRANSITIONS,
  INSURANCE_CURRENCY,
  INSURANCE_MAX_COVER_MINOR,
  INSURANCE_MAX_TERM_DAYS,
  INSURANCE_MIN_TERM_DAYS,
  INSURANCE_POLICY_STATES,
  INSURANCE_POLICY_TRANSITIONS,
  INSURANCE_REASON_CODES,
  INSURANCE_REQUEST_TTL_DAYS,
  insuranceCategoryLabel,
  insuranceClaimBadge,
  insuranceCoverLabel,
  insuranceItems,
  insurancePolicyBadge,
  insuranceReasonLabel,
  insuranceRole,
  liveInsuranceClaim,
  parseInsuranceClaimWire,
  parseInsuranceEventWire,
  parseInsurancePolicyWire,
} from "../src/presence/insurance.js";

const POLICY_ID = "11111111-1111-4111-8111-111111111111";
const COVERED_ID = "44444444-4444-4444-8444-444444444444";
const PROVIDER_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const STAKE_HOLD_ID = "77777777-7777-4777-8777-777777777777";
const PREMIUM_HOLD_ID = "88888888-8888-4888-8888-888888888888";
const CLAIM_ID = "99999999-9999-4999-8999-999999999999";

const POLICY_WIRE = {
  policyId: POLICY_ID,
  covered: COVERED_ID,
  provider: PROVIDER_ID,
  coverAmountMinor: 2_000_000,
  premiumMinor: 100_000,
  category: "device" as const,
  termDays: 90,
  currency: "NGN",
  state: "active" as const,
  stakeHoldId: STAKE_HOLD_ID,
  premiumHoldId: PREMIUM_HOLD_ID,
  createdAt: "2026-11-26T10:00:00Z",
  underwrittenAt: "2026-11-26T11:00:00Z",
  termEndsAt: "2027-02-24T11:00:00Z",
  settledAt: null,
  paidOutAt: null,
  expiredAt: null,
  cancelledAt: null,
};

const CLAIM_WIRE = {
  claimId: CLAIM_ID,
  policyId: POLICY_ID,
  reasonCode: "damage" as const,
  occurredOn: "2026-12-01",
  state: "filed" as const,
  createdAt: "2026-12-02T10:00:00Z",
  decidedAt: null,
  disputedAt: null,
  resolvedAt: null,
};

const EVENT_WIRE = {
  eventId: "42",
  actor: COVERED_ID,
  fromState: "active",
  toState: "claim_filed",
  at: "2026-12-02T10:00:00Z",
};

test("insurance constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/insurance.ts", "utf8");
  assert.match(edge, /INSURANCE_MAX_COVER_MINOR = 5_000_000/);
  assert.match(edge, /INSURANCE_MIN_TERM_DAYS = 7/);
  assert.match(edge, /INSURANCE_MAX_TERM_DAYS = 365/);
  assert.match(edge, /INSURANCE_REQUEST_TTL_DAYS = 30/);
  assert.match(edge, /INSURANCE_CURRENCY = "NGN"/);
  assert.equal(INSURANCE_MAX_COVER_MINOR, 5_000_000);
  assert.equal(INSURANCE_MIN_TERM_DAYS, 7);
  assert.equal(INSURANCE_MAX_TERM_DAYS, 365);
  assert.equal(INSURANCE_REQUEST_TTL_DAYS, 30);
  assert.equal(INSURANCE_CURRENCY, "NGN");
});

test("insurance constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0045_insurance.sql", "utf8");
  assert.match(migration, /CHECK \(cover_amount_minor BETWEEN 1 AND 5000000\)/);
  assert.match(migration, /CHECK \(term_days BETWEEN 7 AND 365\)/);
  assert.match(migration, /CHECK \(premium_minor > 0 AND premium_minor < cover_amount_minor\)/);
  assert.match(migration, /interval '30 days'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
});

test("policy and claim state machines mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0045_insurance.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(state IN \('open', 'active', 'settled',\s*'paid_out', 'expired',\s*'cancelled'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(state IN \('filed', 'accepted', 'rejected',\s*'disputed', 'paid', 'upheld'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(category IN \('health', 'device', 'travel',\s*'asset', 'event', 'other'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(reason_code IN \('damage', 'loss', 'theft',\s*'accident', 'cancellation',\s*'other'\)\)/,
  );
  assert.deepEqual(INSURANCE_POLICY_STATES, [
    "open", "active", "settled", "paid_out", "expired", "cancelled",
  ]);
  assert.deepEqual(INSURANCE_CLAIM_STATES, [
    "filed", "accepted", "rejected", "disputed", "paid", "upheld",
  ]);
  assert.deepEqual(INSURANCE_CATEGORIES, [
    "health", "device", "travel", "asset", "event", "other",
  ]);
  assert.deepEqual(INSURANCE_REASON_CODES, [
    "damage", "loss", "theft", "accident", "cancellation", "other",
  ]);
  assert.deepEqual(INSURANCE_POLICY_TRANSITIONS, [
    ["open", "active"],
    ["open", "expired"],
    ["open", "cancelled"],
    ["active", "settled"],
    ["active", "paid_out"],
  ]);
  assert.deepEqual(INSURANCE_CLAIM_TRANSITIONS, [
    ["filed", "accepted"],
    ["filed", "rejected"],
    ["rejected", "disputed"],
    ["disputed", "paid"],
    ["disputed", "upheld"],
  ]);
});

test("parseInsurancePolicyWire accepts the wire shape and drops junk", () => {
  const parsed = parseInsurancePolicyWire(POLICY_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "active");
  assert.equal(parsed.provider, PROVIDER_ID);
  assert.equal(parseInsurancePolicyWire({ ...POLICY_WIRE, extra: 1 }), null);
  assert.equal(parseInsurancePolicyWire({ ...POLICY_WIRE, provider: 7 }), null);
  assert.equal(parseInsurancePolicyWire({ ...POLICY_WIRE, currency: "USD" }), null);
  assert.equal(
    parseInsurancePolicyWire({ ...POLICY_WIRE, coverAmountMinor: 5_000_001 }),
    null,
  );
  assert.equal(
    parseInsurancePolicyWire({ ...POLICY_WIRE, premiumMinor: 2_000_000 }),
    null,
  );
  assert.equal(parseInsurancePolicyWire({ ...POLICY_WIRE, termDays: 6 }), null);
  assert.equal(parseInsurancePolicyWire({ ...POLICY_WIRE, category: "life" }), null);
  assert.equal(parseInsurancePolicyWire({ ...POLICY_WIRE, state: "stalled" }), null);
  assert.equal(parseInsurancePolicyWire(null), null);
  const open = parseInsurancePolicyWire({
    ...POLICY_WIRE,
    state: "open",
    provider: null,
    stakeHoldId: null,
    premiumHoldId: null,
    underwrittenAt: null,
    termEndsAt: null,
  });
  assert.ok(open);
  assert.equal(open.provider, null);
});

test("parseInsuranceClaimWire accepts the wire shape and drops junk", () => {
  const parsed = parseInsuranceClaimWire(CLAIM_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.reasonCode, "damage");
  assert.equal(parseInsuranceClaimWire({ ...CLAIM_WIRE, extra: 1 }), null);
  assert.equal(
    parseInsuranceClaimWire({ ...CLAIM_WIRE, reasonCode: "act_of_god" }),
    null,
  );
  assert.equal(
    parseInsuranceClaimWire({ ...CLAIM_WIRE, occurredOn: "01/12/2026" }),
    null,
  );
  assert.equal(parseInsuranceClaimWire({ ...CLAIM_WIRE, state: "lost" }), null);
  assert.equal(parseInsuranceClaimWire("nope"), null);
});

test("parseInsuranceEventWire accepts markers and drops junk", () => {
  const parsed = parseInsuranceEventWire(EVENT_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.toState, "claim_filed");
  const janitor = parseInsuranceEventWire({
    ...EVENT_WIRE, actor: null, fromState: "open", toState: "expired",
  });
  assert.ok(janitor);
  assert.equal(parseInsuranceEventWire({ ...EVENT_WIRE, eventId: 42 }), null);
  assert.equal(parseInsuranceEventWire({ ...EVENT_WIRE, extra: 1 }), null);
});

test("buildCoverRequestDraft mirrors the AMD-INS-01 bounds", () => {
  assert.deepEqual(buildCoverRequestDraft(2_000_000, 100_000, "device", 90), {
    ok: true,
    draft: {
      coverAmountMinor: 2_000_000,
      premiumMinor: 100_000,
      category: "device",
      termDays: 90,
    },
  });
  assert.deepEqual(buildCoverRequestDraft(0, 100_000, "device", 90), {
    ok: false, refusal: "invalid_cover",
  });
  assert.deepEqual(buildCoverRequestDraft(5_000_001, 100_000, "device", 90), {
    ok: false, refusal: "invalid_cover",
  });
  assert.deepEqual(buildCoverRequestDraft(2_000_000, 0, "device", 90), {
    ok: false, refusal: "invalid_premium",
  });
  assert.deepEqual(buildCoverRequestDraft(2_000_000, 2_000_000, "device", 90), {
    ok: false, refusal: "invalid_premium",
  });
  assert.deepEqual(buildCoverRequestDraft(2_000_000, 100_000, "life", 90), {
    ok: false, refusal: "invalid_category",
  });
  assert.deepEqual(buildCoverRequestDraft(2_000_000, 100_000, "device", 6), {
    ok: false, refusal: "invalid_term",
  });
  assert.deepEqual(buildCoverRequestDraft(2_000_000, 100_000, "device", 366), {
    ok: false, refusal: "invalid_term",
  });
});

test("formatInsuranceAmount and labels are deterministic", () => {
  assert.equal(formatInsuranceAmount(2_000_000), "₦20,000.00");
  assert.equal(formatInsuranceAmount(50), "₦0.50");
  assert.equal(formatInsuranceAmount(-200_000), "-₦2,000.00");
  assert.equal(insuranceCategoryLabel("device"), "Device");
  assert.equal(insuranceReasonLabel("theft"), "Theft");
});

test("badges cover every state", () => {
  for (const state of INSURANCE_POLICY_STATES) {
    assert.ok(insurancePolicyBadge(state).length > 0, state);
  }
  for (const state of INSURANCE_CLAIM_STATES) {
    assert.ok(insuranceClaimBadge(state).length > 0, state);
  }
  for (const category of INSURANCE_CATEGORIES) {
    assert.ok(insuranceCategoryLabel(category).length > 0, category);
  }
  for (const reasonCode of INSURANCE_REASON_CODES) {
    assert.ok(insuranceReasonLabel(reasonCode).length > 0, reasonCode);
  }
});

test("insuranceCoverLabel counts days of cover left", () => {
  const ends = "2027-02-24T11:00:00Z";
  const endsMs = Date.parse(ends);
  assert.equal(
    insuranceCoverLabel("active", ends, endsMs - 10 * 86_400_000),
    "Covered for 10 more days",
  );
  assert.equal(
    insuranceCoverLabel("active", ends, endsMs - 86_400_000),
    "Covered for 1 more day",
  );
  assert.equal(
    insuranceCoverLabel("active", ends, endsMs + 86_400_000),
    "Term ended — settles on the next sweep",
  );
  assert.equal(insuranceCoverLabel("open", null, endsMs), null);
  assert.equal(insuranceCoverLabel("settled", ends, endsMs), null);
});

test("action rules mirror the definer roles", () => {
  const open = { state: "open" as const, covered: COVERED_ID, provider: null };
  const active = {
    state: "active" as const, covered: COVERED_ID, provider: PROVIDER_ID,
  };
  assert.equal(canUnderwritePolicy(open, PROVIDER_ID), true);
  assert.equal(canUnderwritePolicy(open, COVERED_ID), false);
  assert.equal(canUnderwritePolicy(active, PROVIDER_ID), false);
  assert.equal(canCancelCoverRequest(open, COVERED_ID), true);
  assert.equal(canCancelCoverRequest(open, PROVIDER_ID), false);
  assert.equal(canCancelCoverRequest(active, COVERED_ID), false);
  assert.equal(canFileClaim(active, false, COVERED_ID), true);
  assert.equal(canFileClaim(active, true, COVERED_ID), false);
  assert.equal(canFileClaim(active, false, PROVIDER_ID), false);
  const filed = { state: "filed" as const };
  const rejected = { state: "rejected" as const };
  const disputed = { state: "disputed" as const };
  assert.equal(canDecideClaim(active, filed, PROVIDER_ID), true);
  assert.equal(canDecideClaim(active, filed, COVERED_ID), false);
  assert.equal(canDecideClaim(active, disputed, PROVIDER_ID), false);
  assert.equal(canDecideClaim(active, null, PROVIDER_ID), false);
  assert.equal(canDisputeClaim(active, rejected, COVERED_ID), true);
  assert.equal(canDisputeClaim(active, rejected, PROVIDER_ID), false);
  assert.equal(canDisputeClaim(active, filed, COVERED_ID), false);
  assert.equal(canDisputeClaim(active, null, COVERED_ID), false);
  assert.equal(liveInsuranceClaim([filed]), true);
  assert.equal(liveInsuranceClaim([disputed]), true);
  assert.equal(liveInsuranceClaim([{ state: "rejected" }]), false);
  assert.equal(liveInsuranceClaim([{ state: "paid" }]), false);
  assert.equal(insuranceRole(active, COVERED_ID), "covered");
  assert.equal(insuranceRole(active, PROVIDER_ID), "provider");
  assert.equal(insuranceRole(active, THIRD_ID), null);
});

test("insuranceItems renders the card rows in order", () => {
  const items = insuranceItems({
    state: "open",
    coverAmountMinor: 2_000_000,
    premiumMinor: 100_000,
    category: "device",
    termDays: 90,
  });
  assert.deepEqual(items, [
    { label: "Cover", value: "₦20,000.00" },
    { label: "Premium", value: "₦1,000.00" },
    { label: "Category", value: "Device" },
    { label: "Term", value: "90 days" },
    { label: "State", value: "Open — awaiting an underwriter" },
  ]);
});

test("insurance copy keys exist", () => {
  const keys = [
    "ui.insurance.title",
    "ui.insurance.request",
    "ui.insurance.open-requests",
    "ui.insurance.my-requests",
    "ui.insurance.my-policies",
    "ui.insurance.underwrite",
    "ui.insurance.cancel",
    "ui.insurance.file-claim",
    "ui.insurance.accept",
    "ui.insurance.reject",
    "ui.insurance.dispute",
    "ui.insurance.kyc-required",
    "ui.insurance.adult-required",
    "ui.insurance.escrow",
    "ui.insurance.state.open",
    "ui.insurance.state.active",
    "ui.insurance.state.settled",
    "ui.insurance.state.paid_out",
    "ui.insurance.state.expired",
    "ui.insurance.state.cancelled",
    "ui.insurance.claim.state.filed",
    "ui.insurance.claim.state.accepted",
    "ui.insurance.claim.state.rejected",
    "ui.insurance.claim.state.disputed",
    "ui.insurance.claim.state.paid",
    "ui.insurance.claim.state.upheld",
    "ui.insurance.category.health",
    "ui.insurance.category.device",
    "ui.insurance.category.travel",
    "ui.insurance.category.asset",
    "ui.insurance.category.event",
    "ui.insurance.category.other",
  ];
  for (const key of keys) {
    assert.ok(
      (ENGLISH_COPY as Record<string, string>)[key]?.length > 0,
      key,
    );
  }
});
