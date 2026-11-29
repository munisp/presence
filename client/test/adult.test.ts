/** AMD-ADT-01..06: adult — formatting, badges, wire parsers, draft
 * refusals, the booking window, action rules, transition and constant
 * cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  BOOKING_MAX_LEAD_SECONDS,
  BOOKING_MIN_LEAD_SECONDS,
  CATEGORIES,
  PROVIDER_CURRENCY,
  PROVIDER_MAX_RATE_MINOR,
  PROVIDER_STATES,
  PROVIDER_TRANSITIONS,
  SESSION_STALE_SECONDS,
  SESSION_STATES,
  SESSION_TRANSITIONS,
  SLOT_MAX_MINUTES,
  SLOT_MIN_MINUTES,
  buildBookSessionDraft,
  buildCreateProviderDraft,
  canBook,
  canCompleteSession,
  canConfirmSession,
  canDeactivateProvider,
  canDeclineSession,
  canDisputeSession,
  categoryLabel,
  formatAdultAmount,
  parseAdultLogWire,
  parseProviderWire,
  parseSessionWire,
  providerBadge,
  providerItems,
  providerRole,
  sessionBadge,
  sessionItems,
  sessionRole,
} from "../src/presence/adult.js";

const PROVIDER_ID = "11111111-1111-4111-8111-111111111111";
const OWNER_ID = "44444444-4444-4444-8444-444444444444";
const CLIENT_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const ESCROW_ID = "77777777-7777-4777-8777-777777777777";
const SESSION_ID = "99999999-9999-4999-8999-999999999999";

const PROVIDER_WIRE = {
  providerId: PROVIDER_ID,
  provider: OWNER_ID,
  category: "companionship" as const,
  rateMinor: 500_000,
  slotMinutes: 60,
  currency: "NGN",
  state: "active" as const,
  createdAt: "2026-11-26T10:00:00Z",
  deactivatedAt: null,
};

const SESSION_WIRE = {
  sessionId: SESSION_ID,
  providerId: PROVIDER_ID,
  client: CLIENT_ID,
  agreedMinor: 500_000,
  slotStart: "2026-12-01T14:00:00Z",
  slotMinutes: 60,
  escrowId: ESCROW_ID,
  state: "requested" as const,
  createdAt: "2026-11-27T10:00:00Z",
  confirmedAt: null,
  declinedAt: null,
  disputedAt: null,
  completedAt: null,
  cancelledAt: null,
};

const LOG_WIRE = {
  entryId: "42",
  providerId: PROVIDER_ID,
  sessionId: SESSION_ID,
  actor: CLIENT_ID,
  fromState: null,
  toState: "requested",
  at: "2026-11-27T10:00:00Z",
};

test("adult constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/adult.ts", "utf8");
  assert.match(edge, /PROVIDER_MAX_RATE_MINOR = 2_000_000/);
  assert.match(edge, /SLOT_MIN_MINUTES = 30/);
  assert.match(edge, /SLOT_MAX_MINUTES = 240/);
  assert.match(edge, /BOOKING_MIN_LEAD_SECONDS = 3_600/);
  assert.match(edge, /BOOKING_MAX_LEAD_SECONDS = 2_592_000/);
  assert.match(edge, /SESSION_STALE_SECONDS = 259_200/);
  assert.match(edge, /PROVIDER_CURRENCY = "NGN"/);
  assert.equal(PROVIDER_MAX_RATE_MINOR, 2_000_000);
  assert.equal(SLOT_MIN_MINUTES, 30);
  assert.equal(SLOT_MAX_MINUTES, 240);
  assert.equal(BOOKING_MIN_LEAD_SECONDS, 3_600);
  assert.equal(BOOKING_MAX_LEAD_SECONDS, 2_592_000);
  assert.equal(SESSION_STALE_SECONDS, 259_200);
  assert.equal(PROVIDER_CURRENCY, "NGN");
});

test("adult constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0052_adult.sql", "utf8");
  assert.match(migration, /CHECK \(rate_minor BETWEEN 1 AND 2000000\)/);
  assert.match(migration, /CHECK \(slot_minutes BETWEEN 30 AND 240\)/);
  assert.match(migration, /interval '1 hour'/);
  assert.match(migration, /interval '30 days'/);
  assert.match(migration, /interval '72 hours'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
});

test("provider and session state machines mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0052_adult.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(state IN \('active', 'inactive'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(state IN \('requested', 'confirmed', 'completed',\s*'declined', 'cancelled', 'disputed'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(category IN\s*\('companionship', 'massage_wellness',\s*'entertainment', 'other'\)\)/,
  );
  assert.deepEqual(PROVIDER_STATES, ["active", "inactive"]);
  assert.deepEqual(SESSION_STATES, [
    "requested", "confirmed", "completed", "declined", "cancelled",
    "disputed",
  ]);
  assert.deepEqual(CATEGORIES, [
    "companionship", "massage_wellness", "entertainment", "other",
  ]);
  assert.deepEqual(PROVIDER_TRANSITIONS, [["active", "inactive"]]);
  assert.deepEqual(SESSION_TRANSITIONS, [
    ["requested", "confirmed"],
    ["requested", "declined"],
    ["requested", "disputed"],
    ["confirmed", "completed"],
    ["confirmed", "disputed"],
    ["disputed", "completed"],
    ["disputed", "cancelled"],
  ]);
});

test("wire parsers accept the exact shapes and fail closed", () => {
  assert.deepEqual(parseProviderWire(PROVIDER_WIRE), PROVIDER_WIRE);
  assert.deepEqual(parseSessionWire(SESSION_WIRE), SESSION_WIRE);
  assert.deepEqual(parseAdultLogWire(LOG_WIRE), LOG_WIRE);
  // An extra field refuses the row — never repaired.
  assert.equal(parseProviderWire({ ...PROVIDER_WIRE, x: 1 }), null);
  assert.equal(parseSessionWire({ ...SESSION_WIRE, x: 1 }), null);
  assert.equal(parseAdultLogWire({ ...LOG_WIRE, x: 1 }), null);
  // A missing field refuses the row.
  const { deactivatedAt: _d, ...noStamp } = PROVIDER_WIRE;
  assert.equal(parseProviderWire(noStamp), null);
  const { slotStart: _s, ...noSlot } = SESSION_WIRE;
  assert.equal(parseSessionWire(noSlot), null);
  // Field-level validation.
  assert.equal(
    parseProviderWire({ ...PROVIDER_WIRE, rateMinor: 2_000_001 }),
    null,
  );
  assert.equal(
    parseProviderWire({ ...PROVIDER_WIRE, category: "escort" }),
    null,
  );
  assert.equal(
    parseSessionWire({ ...SESSION_WIRE, state: "rescheduled" }),
    null,
  );
  assert.equal(
    parseSessionWire({ ...SESSION_WIRE, client: THIRD_ID.slice(1) }),
    null,
  );
  assert.equal(parseAdultLogWire({ ...LOG_WIRE, entryId: "x" }), null);
});

test("create-provider draft refusals mirror the definer bounds", () => {
  assert.deepEqual(
    buildCreateProviderDraft("companionship", 500_000, 60),
    {
      ok: true,
      draft: {
        category: "companionship",
        rateMinor: 500_000,
        slotMinutes: 60,
      },
    },
  );
  assert.deepEqual(
    buildCreateProviderDraft("escort", 500_000, 60),
    { ok: false, refusal: "invalid_category" },
  );
  assert.deepEqual(
    buildCreateProviderDraft("companionship", 2_000_001, 60),
    { ok: false, refusal: "invalid_rate" },
  );
  assert.deepEqual(
    buildCreateProviderDraft("companionship", 0, 60),
    { ok: false, refusal: "invalid_rate" },
  );
  assert.deepEqual(
    buildCreateProviderDraft("companionship", 500_000, 20),
    { ok: false, refusal: "invalid_slot_minutes" },
  );
});

test("booking window mirrors the definer clock", () => {
  const now = 1_800_000_000;
  const at = (lead: number) =>
    new Date((now + lead) * 1000).toISOString();
  assert.deepEqual(buildBookSessionDraft(at(86_400), now), {
    ok: true,
    draft: { slotStart: at(86_400) },
  });
  // Inside an hour: refused.
  assert.deepEqual(buildBookSessionDraft(at(3_500), now), {
    ok: false,
    refusal: "invalid_slot",
  });
  // Past thirty days: refused.
  assert.deepEqual(buildBookSessionDraft(at(2_592_100), now), {
    ok: false,
    refusal: "invalid_slot",
  });
  // Unparseable: refused.
  assert.deepEqual(buildBookSessionDraft("not-a-date", now), {
    ok: false,
    refusal: "invalid_slot",
  });
});

test("formatting is deterministic and locale-free", () => {
  assert.equal(formatAdultAmount(500_000), "₦5,000.00");
  assert.equal(formatAdultAmount(2_000_000), "₦20,000.00");
  assert.equal(formatAdultAmount(0), "₦0.00");
  assert.equal(formatAdultAmount(99), "₦0.99");
});

test("labels and badges carry the copy", () => {
  assert.equal(categoryLabel("companionship"), "Companionship");
  assert.equal(categoryLabel("massage_wellness"), "Massage & wellness");
  assert.equal(providerBadge("active"), "Taking bookings");
  assert.equal(providerBadge("inactive"), "Not taking bookings");
  assert.equal(
    sessionBadge("requested"),
    "Requested — waiting for the provider",
  );
  assert.equal(sessionBadge("declined"), "Declined — refunded");
  assert.equal(sessionBadge("disputed"), "In dispute");
});

test("roles and action rules mirror the state machines", () => {
  assert.equal(providerRole(PROVIDER_WIRE, OWNER_ID), "provider");
  assert.equal(providerRole(PROVIDER_WIRE, CLIENT_ID), null);
  assert.equal(
    sessionRole(SESSION_WIRE, PROVIDER_WIRE, CLIENT_ID),
    "client",
  );
  assert.equal(
    sessionRole(SESSION_WIRE, PROVIDER_WIRE, OWNER_ID),
    "provider",
  );
  assert.equal(sessionRole(SESSION_WIRE, PROVIDER_WIRE, THIRD_ID), null);
  // Deactivate: the provider, while active.
  assert.equal(canDeactivateProvider(PROVIDER_WIRE, OWNER_ID), true);
  assert.equal(canDeactivateProvider(PROVIDER_WIRE, CLIENT_ID), false);
  // Book: active listing, not own, no live booking.
  assert.equal(canBook(PROVIDER_WIRE, false, CLIENT_ID), true);
  assert.equal(canBook(PROVIDER_WIRE, true, CLIENT_ID), false);
  assert.equal(canBook(PROVIDER_WIRE, false, OWNER_ID), false);
  assert.equal(
    canBook({ ...PROVIDER_WIRE, state: "inactive" as const }, false, CLIENT_ID),
    false,
  );
  // Confirm/decline: the provider, while requested.
  assert.equal(canConfirmSession(SESSION_WIRE, true), true);
  assert.equal(canConfirmSession(SESSION_WIRE, false), false);
  assert.equal(canDeclineSession(SESSION_WIRE, true), true);
  const confirmed = { ...SESSION_WIRE, state: "confirmed" as const };
  assert.equal(canConfirmSession(confirmed, true), false);
  assert.equal(canDeclineSession(confirmed, true), false);
  // Complete: the client, while confirmed.
  assert.equal(canCompleteSession(confirmed, true), true);
  assert.equal(canCompleteSession(SESSION_WIRE, true), false);
  // Dispute: either party, while live.
  assert.equal(canDisputeSession(SESSION_WIRE, true), true);
  assert.equal(canDisputeSession(confirmed, true), true);
  const completed = { ...SESSION_WIRE, state: "completed" as const };
  assert.equal(canDisputeSession(completed, true), false);
  assert.equal(canDisputeSession(SESSION_WIRE, false), false);
});

test("render models carry the structured rows", () => {
  const pItems = providerItems(PROVIDER_WIRE);
  assert.deepEqual(pItems.map((i) => i.label), [
    "Category", "Rate", "Slot", "State",
  ]);
  assert.equal(pItems[1].value, "₦5,000.00");
  const sItems = sessionItems(SESSION_WIRE, "client");
  assert.deepEqual(sItems.map((i) => i.label), ["State", "You pay", "Slot"]);
  assert.equal(sItems[1].value, "₦5,000.00");
  const oItems = sessionItems(SESSION_WIRE, "provider");
  assert.equal(oItems[1].label, "You earn");
});

test("copy registry carries the adult keys", () => {
  for (const key of [
    "ui.adult.title",
    "ui.adult.book",
    "ui.adult.privacy",
    "ui.adult.adult-required",
    "ui.adult.opt-in-required",
    "ui.adult.session.state.requested",
    "ui.adult.session.state.declined",
    "ui.adult.category.companionship",
    "ui.adult.category.massage_wellness",
    "ui.adult.category.other",
  ]) {
    assert.ok(key in ENGLISH_COPY, key);
  }
});

test("adult surface carries no free text anywhere (AMD-ADT-06)", () => {
  // A listing is a category, a rate and a duration; a booking is a
  // timestamp. There is no headline, no description, no notes — a
  // smuggled field refuses the row.
  assert.equal(
    parseProviderWire({ ...PROVIDER_WIRE, headline: "hi" }),
    null,
  );
  assert.equal(
    parseSessionWire({ ...SESSION_WIRE, notes: "bring wine" }),
    null,
  );
  const migration = readFileSync("../db/migrations/0052_adult.sql", "utf8");
  const providers = migration.slice(
    migration.indexOf("CREATE TABLE adult_providers ("),
    migration.indexOf(");", migration.indexOf("CREATE TABLE adult_providers (")),
  );
  assert.equal(providers.includes("headline"), false);
  assert.equal(providers.includes("description"), false);
  const sessions = migration.slice(
    migration.indexOf("CREATE TABLE adult_sessions ("),
    migration.indexOf(");", migration.indexOf("CREATE TABLE adult_sessions (")),
  );
  assert.equal(sessions.includes("reason"), false);
  assert.equal(sessions.includes("notes"), false);
});
