/** AMD-HEA-01..06: health — formatting, badges, wire parsers, draft
 * refusals, the booking window, action rules, transition and constant
 * cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  APPOINTMENT_STALE_SECONDS,
  APPOINTMENT_STATES,
  APPOINTMENT_TRANSITIONS,
  BOOKING_MAX_LEAD_SECONDS,
  BOOKING_MIN_LEAD_SECONDS,
  PROVIDER_CURRENCY,
  PROVIDER_MAX_FEE_MINOR,
  PROVIDER_STATES,
  PROVIDER_TRANSITIONS,
  SLOT_MAX_MINUTES,
  SLOT_MIN_MINUTES,
  SPECIALTIES,
  appointmentBadge,
  appointmentItems,
  appointmentRole,
  buildBookAppointmentDraft,
  buildCreateProviderDraft,
  canBook,
  canCompleteAppointment,
  canConfirmAppointment,
  canDeactivateProvider,
  canDeclineAppointment,
  canDisputeAppointment,
  formatHealthAmount,
  parseAppointmentWire,
  parseHealthLogWire,
  parseProviderWire,
  providerBadge,
  providerItems,
  providerRole,
  specialtyLabel,
} from "../src/presence/health.js";

const PROVIDER_ID = "11111111-1111-4111-8111-111111111111";
const CLINICIAN_ID = "44444444-4444-4444-8444-444444444444";
const PATIENT_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const ESCROW_ID = "77777777-7777-4777-8777-777777777777";
const APPOINTMENT_ID = "99999999-9999-4999-8999-999999999999";

const PROVIDER_WIRE = {
  providerId: PROVIDER_ID,
  clinician: CLINICIAN_ID,
  headline: "Dr. Ada — general practice",
  specialty: "general_practice" as const,
  feeMinor: 500_000,
  slotMinutes: 30,
  currency: "NGN",
  state: "active" as const,
  createdAt: "2026-11-26T10:00:00Z",
  deactivatedAt: null,
};

const APPOINTMENT_WIRE = {
  appointmentId: APPOINTMENT_ID,
  providerId: PROVIDER_ID,
  patient: PATIENT_ID,
  agreedMinor: 500_000,
  slotStart: "2026-12-01T14:00:00Z",
  slotMinutes: 30,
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
  appointmentId: APPOINTMENT_ID,
  actor: PATIENT_ID,
  fromState: null,
  toState: "requested",
  at: "2026-11-27T10:00:00Z",
};

test("health constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/health.ts", "utf8");
  assert.match(edge, /PROVIDER_MAX_FEE_MINOR = 2_000_000/);
  assert.match(edge, /SLOT_MIN_MINUTES = 15/);
  assert.match(edge, /SLOT_MAX_MINUTES = 120/);
  assert.match(edge, /BOOKING_MIN_LEAD_SECONDS = 3_600/);
  assert.match(edge, /BOOKING_MAX_LEAD_SECONDS = 2_592_000/);
  assert.match(edge, /APPOINTMENT_STALE_SECONDS = 259_200/);
  assert.match(edge, /PROVIDER_CURRENCY = "NGN"/);
  assert.equal(PROVIDER_MAX_FEE_MINOR, 2_000_000);
  assert.equal(SLOT_MIN_MINUTES, 15);
  assert.equal(SLOT_MAX_MINUTES, 120);
  assert.equal(BOOKING_MIN_LEAD_SECONDS, 3_600);
  assert.equal(BOOKING_MAX_LEAD_SECONDS, 2_592_000);
  assert.equal(APPOINTMENT_STALE_SECONDS, 259_200);
  assert.equal(PROVIDER_CURRENCY, "NGN");
});

test("health constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0051_health.sql", "utf8");
  assert.match(migration, /CHECK \(char_length\(headline\) BETWEEN 1 AND 120\)/);
  assert.match(migration, /CHECK \(fee_minor BETWEEN 1 AND 2000000\)/);
  assert.match(migration, /CHECK \(slot_minutes BETWEEN 15 AND 120\)/);
  assert.match(migration, /interval '1 hour'/);
  assert.match(migration, /interval '30 days'/);
  assert.match(migration, /interval '72 hours'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
});

test("provider and appointment state machines mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0051_health.sql", "utf8");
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
    /CHECK \(specialty IN\s*\('general_practice', 'mental_health', 'sexual_health',\s*'dermatology', 'nutrition', 'physiotherapy',\s*'other'\)\)/,
  );
  assert.deepEqual(PROVIDER_STATES, ["active", "inactive"]);
  assert.deepEqual(APPOINTMENT_STATES, [
    "requested", "confirmed", "completed", "declined", "cancelled",
    "disputed",
  ]);
  assert.deepEqual(SPECIALTIES, [
    "general_practice", "mental_health", "sexual_health", "dermatology",
    "nutrition", "physiotherapy", "other",
  ]);
  assert.deepEqual(PROVIDER_TRANSITIONS, [["active", "inactive"]]);
  assert.deepEqual(APPOINTMENT_TRANSITIONS, [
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
  assert.deepEqual(parseAppointmentWire(APPOINTMENT_WIRE), APPOINTMENT_WIRE);
  assert.deepEqual(parseHealthLogWire(LOG_WIRE), LOG_WIRE);
  // An extra field refuses the row — never repaired.
  assert.equal(parseProviderWire({ ...PROVIDER_WIRE, x: 1 }), null);
  assert.equal(parseAppointmentWire({ ...APPOINTMENT_WIRE, x: 1 }), null);
  assert.equal(parseHealthLogWire({ ...LOG_WIRE, x: 1 }), null);
  // A missing field refuses the row.
  const { deactivatedAt: _d, ...noStamp } = PROVIDER_WIRE;
  assert.equal(parseProviderWire(noStamp), null);
  const { slotStart: _s, ...noSlot } = APPOINTMENT_WIRE;
  assert.equal(parseAppointmentWire(noSlot), null);
  // Field-level validation.
  assert.equal(
    parseProviderWire({ ...PROVIDER_WIRE, feeMinor: 2_000_001 }),
    null,
  );
  assert.equal(
    parseProviderWire({ ...PROVIDER_WIRE, specialty: "brain_surgery" }),
    null,
  );
  assert.equal(
    parseAppointmentWire({ ...APPOINTMENT_WIRE, state: "rescheduled" }),
    null,
  );
  assert.equal(
    parseAppointmentWire({ ...APPOINTMENT_WIRE, patient: THIRD_ID.slice(1) }),
    null,
  );
  assert.equal(parseHealthLogWire({ ...LOG_WIRE, entryId: "x" }), null);
});

test("create-provider draft refusals mirror the definer bounds", () => {
  assert.deepEqual(
    buildCreateProviderDraft("Dr. Ada", "general_practice", 500_000, 30),
    {
      ok: true,
      draft: {
        headline: "Dr. Ada",
        specialty: "general_practice",
        feeMinor: 500_000,
        slotMinutes: 30,
      },
    },
  );
  assert.deepEqual(
    buildCreateProviderDraft("", "general_practice", 500_000, 30),
    { ok: false, refusal: "invalid_headline" },
  );
  assert.deepEqual(
    buildCreateProviderDraft("Dr. Ada", "brain_surgery", 500_000, 30),
    { ok: false, refusal: "invalid_specialty" },
  );
  assert.deepEqual(
    buildCreateProviderDraft("Dr. Ada", "general_practice", 2_000_001, 30),
    { ok: false, refusal: "invalid_fee" },
  );
  assert.deepEqual(
    buildCreateProviderDraft("Dr. Ada", "general_practice", 500_000, 10),
    { ok: false, refusal: "invalid_slot_minutes" },
  );
});

test("booking window mirrors the definer clock", () => {
  const now = 1_800_000_000;
  const at = (lead: number) =>
    new Date((now + lead) * 1000).toISOString();
  assert.deepEqual(buildBookAppointmentDraft(at(86_400), now), {
    ok: true,
    draft: { slotStart: at(86_400) },
  });
  // Inside an hour: refused.
  assert.deepEqual(buildBookAppointmentDraft(at(3_500), now), {
    ok: false,
    refusal: "invalid_slot",
  });
  // Past thirty days: refused.
  assert.deepEqual(buildBookAppointmentDraft(at(2_592_100), now), {
    ok: false,
    refusal: "invalid_slot",
  });
  // Unparseable: refused.
  assert.deepEqual(buildBookAppointmentDraft("not-a-date", now), {
    ok: false,
    refusal: "invalid_slot",
  });
});

test("formatting is deterministic and locale-free", () => {
  assert.equal(formatHealthAmount(500_000), "₦5,000.00");
  assert.equal(formatHealthAmount(2_000_000), "₦20,000.00");
  assert.equal(formatHealthAmount(0), "₦0.00");
  assert.equal(formatHealthAmount(99), "₦0.99");
});

test("labels and badges carry the copy", () => {
  assert.equal(specialtyLabel("general_practice"), "General practice");
  assert.equal(specialtyLabel("mental_health"), "Mental health");
  assert.equal(providerBadge("active"), "Taking bookings");
  assert.equal(providerBadge("inactive"), "Not taking bookings");
  assert.equal(
    appointmentBadge("requested"),
    "Requested — waiting for the clinician",
  );
  assert.equal(appointmentBadge("declined"), "Declined — refunded");
  assert.equal(appointmentBadge("disputed"), "In dispute");
});

test("roles and action rules mirror the state machines", () => {
  assert.equal(providerRole(PROVIDER_WIRE, CLINICIAN_ID), "clinician");
  assert.equal(providerRole(PROVIDER_WIRE, PATIENT_ID), null);
  assert.equal(
    appointmentRole(APPOINTMENT_WIRE, PROVIDER_WIRE, PATIENT_ID),
    "patient",
  );
  assert.equal(
    appointmentRole(APPOINTMENT_WIRE, PROVIDER_WIRE, CLINICIAN_ID),
    "clinician",
  );
  assert.equal(appointmentRole(APPOINTMENT_WIRE, PROVIDER_WIRE, THIRD_ID), null);
  // Deactivate: the clinician, while active.
  assert.equal(canDeactivateProvider(PROVIDER_WIRE, CLINICIAN_ID), true);
  assert.equal(canDeactivateProvider(PROVIDER_WIRE, PATIENT_ID), false);
  // Book: active listing, not own, no live booking.
  assert.equal(canBook(PROVIDER_WIRE, false, PATIENT_ID), true);
  assert.equal(canBook(PROVIDER_WIRE, true, PATIENT_ID), false);
  assert.equal(canBook(PROVIDER_WIRE, false, CLINICIAN_ID), false);
  assert.equal(
    canBook({ ...PROVIDER_WIRE, state: "inactive" as const }, false, PATIENT_ID),
    false,
  );
  // Confirm/decline: the clinician, while requested.
  assert.equal(canConfirmAppointment(APPOINTMENT_WIRE, true), true);
  assert.equal(canConfirmAppointment(APPOINTMENT_WIRE, false), false);
  assert.equal(canDeclineAppointment(APPOINTMENT_WIRE, true), true);
  const confirmed = { ...APPOINTMENT_WIRE, state: "confirmed" as const };
  assert.equal(canConfirmAppointment(confirmed, true), false);
  assert.equal(canDeclineAppointment(confirmed, true), false);
  // Complete: the patient, while confirmed.
  assert.equal(canCompleteAppointment(confirmed, true), true);
  assert.equal(canCompleteAppointment(APPOINTMENT_WIRE, true), false);
  // Dispute: either party, while live.
  assert.equal(canDisputeAppointment(APPOINTMENT_WIRE, true), true);
  assert.equal(canDisputeAppointment(confirmed, true), true);
  const completed = { ...APPOINTMENT_WIRE, state: "completed" as const };
  assert.equal(canDisputeAppointment(completed, true), false);
  assert.equal(canDisputeAppointment(APPOINTMENT_WIRE, false), false);
});

test("render models carry the structured rows", () => {
  const pItems = providerItems(PROVIDER_WIRE);
  assert.deepEqual(pItems.map((i) => i.label), [
    "Clinician", "Specialty", "Fee", "Slot", "State",
  ]);
  assert.equal(pItems[2].value, "₦5,000.00");
  const aItems = appointmentItems(APPOINTMENT_WIRE, "patient");
  assert.deepEqual(aItems.map((i) => i.label), ["State", "You pay", "Slot"]);
  assert.equal(aItems[1].value, "₦5,000.00");
  const cItems = appointmentItems(APPOINTMENT_WIRE, "clinician");
  assert.equal(cItems[1].label, "You earn");
});

test("copy registry carries the health keys", () => {
  for (const key of [
    "ui.health.title",
    "ui.health.book",
    "ui.health.privacy",
    "ui.health.adult-required",
    "ui.health.appointment.state.requested",
    "ui.health.appointment.state.declined",
    "ui.health.specialty.general_practice",
    "ui.health.specialty.mental_health",
    "ui.health.specialty.other",
  ]) {
    assert.ok(key in ENGLISH_COPY, key);
  }
});

test("health surface carries no free text on a booking (AMD-VXT-03)", () => {
  // The appointment wire has no reason, no notes, no symptoms — the
  // only content is a timestamp. A smuggled field refuses the row.
  assert.equal(
    parseAppointmentWire({ ...APPOINTMENT_WIRE, reason: "headache" }),
    null,
  );
  const migration = readFileSync("../db/migrations/0051_health.sql", "utf8");
  const table = migration.slice(
    migration.indexOf("CREATE TABLE health_appointments ("),
    migration.indexOf(");", migration.indexOf("CREATE TABLE health_appointments (")),
  );
  assert.equal(table.includes("reason"), false);
  assert.equal(table.includes("notes"), false);
  assert.equal(table.includes("symptom"), false);
});
