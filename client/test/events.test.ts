/** AMD-EVT-01..06: ticketed gatherings — formatting, badges, wire
 * parsers, draft refusals, countdown labels, action rules, transition
 * and constant cross-pins. */

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

import { ENGLISH_COPY } from "../src/presence/copyRegistry.js";
import {
  buildCreateEventDraft,
  canBuyTicket,
  canCancelEvent,
  canCheckInTicket,
  canCompleteEvent,
  canDisputeTicket,
  EVENT_AUTOCANCEL_DAYS,
  EVENT_CATEGORIES,
  EVENT_CURRENCY,
  EVENT_LISTING_STATES,
  EVENT_LISTING_TRANSITIONS,
  EVENT_MAX_CAPACITY,
  EVENT_MAX_LEAD_DAYS,
  EVENT_MAX_PRICE_MINOR,
  EVENT_MIN_CAPACITY,
  EVENT_TICKET_STATES,
  EVENT_TICKET_TRANSITIONS,
  eventCategoryLabel,
  eventItems,
  eventListingBadge,
  eventRole,
  eventStartLabel,
  eventTicketBadge,
  formatEventAmount,
  parseEventListingWire,
  parseEventLogWire,
  parseEventTicketWire,
} from "../src/presence/events.js";

const EVENT_ID = "11111111-1111-4111-8111-111111111111";
const ORGANIZER_ID = "44444444-4444-4444-8444-444444444444";
const ATTENDEE_ID = "55555555-5555-4555-8555-555555555555";
const THIRD_ID = "66666666-6666-4666-8666-666666666666";
const HOLD_ID = "77777777-7777-4777-8777-777777777777";
const TICKET_ID = "99999999-9999-4999-8999-999999999999";

const LISTING_WIRE = {
  eventId: EVENT_ID,
  organizer: ORGANIZER_ID,
  title: "Lagos Jazz Night",
  category: "concert" as const,
  ticketPriceMinor: 500_000,
  capacity: 200,
  startsAt: "2026-12-24T20:00:00Z",
  currency: "NGN",
  state: "open" as const,
  createdAt: "2026-11-26T10:00:00Z",
  completedAt: null,
  cancelledAt: null,
};

const TICKET_WIRE = {
  ticketId: TICKET_ID,
  eventId: EVENT_ID,
  attendee: ATTENDEE_ID,
  priceMinor: 500_000,
  holdId: HOLD_ID,
  state: "held" as const,
  createdAt: "2026-11-27T10:00:00Z",
  checkedInAt: null,
  disputedAt: null,
  resolvedAt: null,
};

const LOG_WIRE = {
  entryId: "42",
  eventId: EVENT_ID,
  ticketId: TICKET_ID,
  actor: ATTENDEE_ID,
  fromState: null,
  toState: "ticket_purchased",
  at: "2026-11-27T10:00:00Z",
};

test("events constants cross-pin the edge module", () => {
  const edge = readFileSync("../services/edge/src/events.ts", "utf8");
  assert.match(edge, /EVENT_MAX_PRICE_MINOR = 5_000_000/);
  assert.match(edge, /EVENT_MIN_CAPACITY = 1/);
  assert.match(edge, /EVENT_MAX_CAPACITY = 10_000/);
  assert.match(edge, /EVENT_MAX_LEAD_DAYS = 365/);
  assert.match(edge, /EVENT_AUTOCANCEL_DAYS = 30/);
  assert.match(edge, /EVENT_CURRENCY = "NGN"/);
  assert.equal(EVENT_MAX_PRICE_MINOR, 5_000_000);
  assert.equal(EVENT_MIN_CAPACITY, 1);
  assert.equal(EVENT_MAX_CAPACITY, 10_000);
  assert.equal(EVENT_MAX_LEAD_DAYS, 365);
  assert.equal(EVENT_AUTOCANCEL_DAYS, 30);
  assert.equal(EVENT_CURRENCY, "NGN");
});

test("events constants cross-pin the migration", () => {
  const migration = readFileSync("../db/migrations/0046_events.sql", "utf8");
  assert.match(migration, /CHECK \(char_length\(title\) BETWEEN 1 AND 120\)/);
  assert.match(migration, /CHECK \(ticket_price_minor BETWEEN 1 AND 5000000\)/);
  assert.match(migration, /CHECK \(capacity BETWEEN 1 AND 10000\)/);
  assert.match(migration, /interval '365 days'/);
  assert.match(migration, /interval '30 days'/);
  assert.match(migration, /CHECK \(currency = 'NGN'\)/);
});

test("listing and ticket state machines mirror the migration", () => {
  const migration = readFileSync("../db/migrations/0046_events.sql", "utf8");
  assert.match(
    migration,
    /CHECK \(state IN \('open', 'completed',\s*'cancelled'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(state IN \('held', 'settled', 'refunded',\s*'disputed'\)\)/,
  );
  assert.match(
    migration,
    /CHECK \(category IN \('concert', 'meetup', 'sports',\s*'theatre', 'conference',\s*'other'\)\)/,
  );
  assert.deepEqual(EVENT_LISTING_STATES, ["open", "completed", "cancelled"]);
  assert.deepEqual(EVENT_TICKET_STATES, [
    "held", "settled", "refunded", "disputed",
  ]);
  assert.deepEqual(EVENT_CATEGORIES, [
    "concert", "meetup", "sports", "theatre", "conference", "other",
  ]);
  assert.deepEqual(EVENT_LISTING_TRANSITIONS, [
    ["open", "completed"],
    ["open", "cancelled"],
  ]);
  assert.deepEqual(EVENT_TICKET_TRANSITIONS, [
    ["held", "settled"],
    ["held", "refunded"],
    ["held", "disputed"],
    ["disputed", "settled"],
    ["disputed", "refunded"],
  ]);
});

test("parseEventListingWire accepts the wire shape and drops junk", () => {
  const parsed = parseEventListingWire(LISTING_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "open");
  assert.equal(parsed.organizer, ORGANIZER_ID);
  assert.equal(parseEventListingWire({ ...LISTING_WIRE, extra: 1 }), null);
  assert.equal(parseEventListingWire({ ...LISTING_WIRE, title: "" }), null);
  assert.equal(
    parseEventListingWire({ ...LISTING_WIRE, title: "x".repeat(121) }),
    null,
  );
  assert.equal(parseEventListingWire({ ...LISTING_WIRE, currency: "USD" }), null);
  assert.equal(
    parseEventListingWire({ ...LISTING_WIRE, ticketPriceMinor: 5_000_001 }),
    null,
  );
  assert.equal(
    parseEventListingWire({ ...LISTING_WIRE, ticketPriceMinor: 0 }),
    null,
  );
  assert.equal(parseEventListingWire({ ...LISTING_WIRE, capacity: 0 }), null);
  assert.equal(
    parseEventListingWire({ ...LISTING_WIRE, capacity: 10_001 }),
    null,
  );
  assert.equal(parseEventListingWire({ ...LISTING_WIRE, category: "rave" }), null);
  assert.equal(parseEventListingWire({ ...LISTING_WIRE, state: "stalled" }), null);
  assert.equal(parseEventListingWire(null), null);
  const done = parseEventListingWire({
    ...LISTING_WIRE,
    state: "completed",
    completedAt: "2026-12-25T02:00:00Z",
  });
  assert.ok(done);
  assert.equal(done.completedAt, "2026-12-25T02:00:00Z");
});

test("parseEventTicketWire accepts the wire shape and drops junk", () => {
  const parsed = parseEventTicketWire(TICKET_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.state, "held");
  assert.equal(parsed.attendee, ATTENDEE_ID);
  assert.equal(parseEventTicketWire({ ...TICKET_WIRE, extra: 1 }), null);
  assert.equal(parseEventTicketWire({ ...TICKET_WIRE, holdId: 7 }), null);
  assert.equal(parseEventTicketWire({ ...TICKET_WIRE, priceMinor: 0 }), null);
  assert.equal(
    parseEventTicketWire({ ...TICKET_WIRE, priceMinor: 5_000_001 }),
    null,
  );
  assert.equal(parseEventTicketWire({ ...TICKET_WIRE, state: "lost" }), null);
  assert.equal(parseEventTicketWire("nope"), null);
  const stamped = parseEventTicketWire({
    ...TICKET_WIRE,
    checkedInAt: "2026-12-24T20:30:00Z",
  });
  assert.ok(stamped);
  assert.equal(stamped.checkedInAt, "2026-12-24T20:30:00Z");
});

test("parseEventLogWire accepts markers and drops junk", () => {
  const parsed = parseEventLogWire(LOG_WIRE);
  assert.ok(parsed);
  assert.equal(parsed.toState, "ticket_purchased");
  const lifecycle = parseEventLogWire({
    ...LOG_WIRE, ticketId: null, actor: null, fromState: "open",
    toState: "cancelled",
  });
  assert.ok(lifecycle);
  assert.equal(parseEventLogWire({ ...LOG_WIRE, entryId: 42 }), null);
  assert.equal(parseEventLogWire({ ...LOG_WIRE, ticketId: 7 }), null);
  assert.equal(parseEventLogWire({ ...LOG_WIRE, extra: 1 }), null);
});

test("buildCreateEventDraft mirrors the AMD-EVT-01 bounds", () => {
  assert.deepEqual(
    buildCreateEventDraft(
      "Lagos Jazz Night", "concert", 500_000, 200, "2026-12-24T20:00:00Z",
    ),
    {
      ok: true,
      draft: {
        title: "Lagos Jazz Night",
        category: "concert",
        ticketPriceMinor: 500_000,
        capacity: 200,
        startsAt: "2026-12-24T20:00:00Z",
      },
    },
  );
  assert.deepEqual(
    buildCreateEventDraft("", "concert", 500_000, 200, "2026-12-24T20:00:00Z"),
    { ok: false, refusal: "invalid_title" },
  );
  assert.deepEqual(
    buildCreateEventDraft(
      "x".repeat(121), "concert", 500_000, 200, "2026-12-24T20:00:00Z",
    ),
    { ok: false, refusal: "invalid_title" },
  );
  assert.deepEqual(
    buildCreateEventDraft(
      "Lagos Jazz Night", "rave", 500_000, 200, "2026-12-24T20:00:00Z",
    ),
    { ok: false, refusal: "invalid_category" },
  );
  assert.deepEqual(
    buildCreateEventDraft(
      "Lagos Jazz Night", "concert", 0, 200, "2026-12-24T20:00:00Z",
    ),
    { ok: false, refusal: "invalid_price" },
  );
  assert.deepEqual(
    buildCreateEventDraft(
      "Lagos Jazz Night", "concert", 5_000_001, 200, "2026-12-24T20:00:00Z",
    ),
    { ok: false, refusal: "invalid_price" },
  );
  assert.deepEqual(
    buildCreateEventDraft(
      "Lagos Jazz Night", "concert", 500_000, 0, "2026-12-24T20:00:00Z",
    ),
    { ok: false, refusal: "invalid_capacity" },
  );
  assert.deepEqual(
    buildCreateEventDraft(
      "Lagos Jazz Night", "concert", 500_000, 10_001, "2026-12-24T20:00:00Z",
    ),
    { ok: false, refusal: "invalid_capacity" },
  );
  assert.deepEqual(
    buildCreateEventDraft(
      "Lagos Jazz Night", "concert", 500_000, 200, "not-a-date",
    ),
    { ok: false, refusal: "invalid_starts_at" },
  );
});

test("formatEventAmount and labels are deterministic", () => {
  assert.equal(formatEventAmount(500_000), "₦5,000.00");
  assert.equal(formatEventAmount(50), "₦0.50");
  assert.equal(formatEventAmount(-200_000), "-₦2,000.00");
  assert.equal(eventCategoryLabel("theatre"), "Theatre");
  assert.equal(eventCategoryLabel("meetup"), "Meetup");
});

test("badges cover every state", () => {
  for (const state of EVENT_LISTING_STATES) {
    assert.ok(eventListingBadge(state).length > 0, state);
  }
  for (const state of EVENT_TICKET_STATES) {
    assert.ok(eventTicketBadge(state).length > 0, state);
  }
  for (const category of EVENT_CATEGORIES) {
    assert.ok(eventCategoryLabel(category).length > 0, category);
  }
});

test("eventStartLabel counts days until the start", () => {
  const starts = "2026-12-24T20:00:00Z";
  const startsMs = Date.parse(starts);
  assert.equal(
    eventStartLabel("open", starts, startsMs - 10 * 86_400_000),
    "Starts in 10 days",
  );
  assert.equal(
    eventStartLabel("open", starts, startsMs - 86_400_000),
    "Starts in 1 day",
  );
  assert.equal(
    eventStartLabel("open", starts, startsMs + 86_400_000),
    "Started — completes at the organizer's hand",
  );
  assert.equal(eventStartLabel("completed", starts, startsMs), null);
  assert.equal(eventStartLabel("cancelled", starts, startsMs), null);
});

test("action rules mirror the definer roles", () => {
  const open = {
    state: "open" as const,
    organizer: ORGANIZER_ID,
    startsAt: "2026-12-24T20:00:00Z",
  };
  const startsMs = Date.parse(open.startsAt);
  assert.equal(canBuyTicket(open, false, ATTENDEE_ID), true);
  assert.equal(canBuyTicket(open, true, ATTENDEE_ID), false);
  assert.equal(canBuyTicket(open, false, ORGANIZER_ID), false);
  assert.equal(
    canBuyTicket({ ...open, state: "completed" }, false, ATTENDEE_ID),
    false,
  );
  assert.equal(canCancelEvent(open, ORGANIZER_ID), true);
  assert.equal(canCancelEvent(open, ATTENDEE_ID), false);
  assert.equal(canCancelEvent({ ...open, state: "cancelled" }, ORGANIZER_ID), false);
  assert.equal(canCompleteEvent(open, ORGANIZER_ID, startsMs), true);
  assert.equal(canCompleteEvent(open, ORGANIZER_ID, startsMs - 1), false);
  assert.equal(canCompleteEvent(open, ATTENDEE_ID, startsMs), false);
  const held = { state: "held" as const, checkedInAt: null };
  const stamped = {
    state: "held" as const, checkedInAt: "2026-12-24T20:30:00Z",
  };
  assert.equal(canCheckInTicket(open, held, ORGANIZER_ID), true);
  assert.equal(canCheckInTicket(open, stamped, ORGANIZER_ID), false);
  assert.equal(canCheckInTicket(open, held, ATTENDEE_ID), false);
  assert.equal(
    canCheckInTicket(open, { state: "refunded", checkedInAt: null }, ORGANIZER_ID),
    false,
  );
  const ticket = { state: "held" as const, attendee: ATTENDEE_ID };
  assert.equal(canDisputeTicket(ticket, ATTENDEE_ID), true);
  assert.equal(canDisputeTicket(ticket, ORGANIZER_ID), false);
  assert.equal(
    canDisputeTicket({ state: "settled", attendee: ATTENDEE_ID }, ATTENDEE_ID),
    false,
  );
  assert.equal(
    eventRole(open, [TICKET_WIRE], ORGANIZER_ID),
    "organizer",
  );
  assert.equal(eventRole(open, [TICKET_WIRE], ATTENDEE_ID), "attendee");
  assert.equal(eventRole(open, [TICKET_WIRE], THIRD_ID), null);
  assert.equal(eventRole(open, [], ATTENDEE_ID), null);
});

test("eventItems renders the card rows in order", () => {
  const items = eventItems({
    state: "open",
    title: "Lagos Jazz Night",
    category: "concert",
    ticketPriceMinor: 500_000,
    capacity: 200,
  }, 57);
  assert.deepEqual(items, [
    { label: "Event", value: "Lagos Jazz Night" },
    { label: "Category", value: "Concert" },
    { label: "Ticket", value: "₦5,000.00" },
    { label: "Capacity", value: "57 of 200 sold" },
    { label: "State", value: "Open — tickets on sale" },
  ]);
});

test("events copy keys exist", () => {
  const keys = [
    "ui.events.title",
    "ui.events.create",
    "ui.events.open",
    "ui.events.my-events",
    "ui.events.my-tickets",
    "ui.events.buy",
    "ui.events.cancel",
    "ui.events.complete",
    "ui.events.check-in",
    "ui.events.dispute",
    "ui.events.kyc-required",
    "ui.events.escrow",
    "ui.events.state.open",
    "ui.events.state.completed",
    "ui.events.state.cancelled",
    "ui.events.ticket.state.held",
    "ui.events.ticket.state.settled",
    "ui.events.ticket.state.refunded",
    "ui.events.ticket.state.disputed",
    "ui.events.category.concert",
    "ui.events.category.meetup",
    "ui.events.category.sports",
    "ui.events.category.theatre",
    "ui.events.category.conference",
    "ui.events.category.other",
  ];
  for (const key of keys) {
    assert.ok(
      (ENGLISH_COPY as Record<string, string>)[key]?.length > 0,
      key,
    );
  }
});
