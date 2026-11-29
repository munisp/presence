/**
 * Ticketed-gathering routes (SRS Addendum 001 — AMD-EVT-01..06).
 *
 *   POST /v1/events                          — AMD-EVT-01: list a ticketed
 *     event (title, category, ticket price, capacity, starts-at). No
 *     value moves; the definer re-proves KYC at use.
 *   GET  /v1/events/open                     — open listings (the
 *     box-office surface; RLS limits to state='open'), soonest first.
 *   GET  /v1/events/mine                     — the caller's own listings
 *     (as organizer), newest first.
 *   GET  /v1/events/:eventId                 — one listing plus its
 *     tickets and the append-only event log. RLS-null answers 404.
 *   POST /v1/events/:eventId/cancel          — AMD-EVT-04: the organizer
 *     cancels — every live ticket (held + disputed) is refunded in one
 *     atomic definer call inside the settlement gate.
 *   POST /v1/events/:eventId/tickets         — AMD-EVT-02: buy a ticket —
 *     the price moves into an AMD-PAY-12 hold as ticket escrow. One live
 *     ticket per attendee per event (AMD-EVT-02 partial unique).
 *   GET  /v1/events/tickets/mine             — the caller's own tickets
 *     (as attendee), newest first.
 *   POST /v1/events/tickets/:ticketId/check-in — AMD-EVT-03: the
 *     organizer stamps the attendee in at the door — once, only while
 *     held. Always available — no settlement gate; no value moves.
 *   POST /v1/events/tickets/:ticketId/dispute — AMD-EVT-05: the attendee
 *     escalates a held ticket. Always available — no settlement gate.
 *   POST /v1/events/:eventId/complete        — AMD-EVT-04: after the
 *     start, the organizer completes — every HELD ticket pays out to
 *     the organizer atomically; disputed tickets stay put for
 *     moderation.
 *   GET  /v1/moderation/events/disputed      — the dispute queue.
 *   POST /v1/moderation/events/tickets/:ticketId/resolve — AMD-EVT-05:
 *     "refund" voids the hold back to the attendee; "release" pays the
 *     hold to the organizer. Audited.
 *
 * AMD-EVT-06 (auto-cancel) is a scheduled definer, not a route:
 * expire_stale_events() runs on the same housekeeping cadence as the
 * estate, savings, service, swap, lending and insurance expirers, and
 * refunds every live ticket on any event still open 30 days after its
 * start.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly four
 * routes: cancel, purchase, complete and resolve; the definers repeat
 * every gate. No route ever names a raw wallet table. Platform
 * moderation sees the queues through wallet_reconciliation (AMD-ESC-02).
 */

import { FastifyInstance } from "fastify";
import {
  requireModerator,
  WalletRailUnavailable,
  withRls,
  withSettlement,
} from "../auth.js";
import { EdgeContext } from "../context.js";
import {
  parseCreateEventBody,
  parseEventResolutionBody,
} from "../events.js";

const EVENT_WRITE_RATE_LIMIT = {
  max: 30,
  timeWindow: "1 minute",
  keyGenerator: (req: { userId: string }) => req.userId,
} as const;

const MODERATION_RATE_LIMIT = {
  max: 120,
  timeWindow: "1 minute",
  keyGenerator: (req: { userId: string }) => req.userId,
} as const;

const uuidParam = (name: string) =>
  ({
    type: "object",
    required: [name],
    additionalProperties: false,
    properties: { [name]: { type: "string", format: "uuid" } },
  }) as const;

const LISTING_PROJECTION = `event_id AS "eventId", organizer, title,
       category, ticket_price_minor AS "ticketPriceMinor", capacity,
       starts_at AS "startsAt", currency, state,
       created_at AS "createdAt", completed_at AS "completedAt",
       cancelled_at AS "cancelledAt"`;

const TICKET_PROJECTION = `ticket_id AS "ticketId", event_id AS "eventId",
       attendee, price_minor AS "priceMinor", hold_id AS "holdId", state,
       created_at AS "createdAt", checked_in_at AS "checkedInAt",
       disputed_at AS "disputedAt", resolved_at AS "resolvedAt"`;

const LOG_PROJECTION = `entry_id AS "entryId", event_id AS "eventId",
       ticket_id AS "ticketId", actor, from_state AS "fromState",
       to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerEventsRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-EVT-01 ------
  app.post(
    "/v1/events",
    { config: { rateLimit: EVENT_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseCreateEventBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, event_id AS "eventId"
             FROM create_event($1, $2, $3, $4, $5)`,
          [
            parsed.title,
            parsed.category,
            parsed.ticketPriceMinor,
            parsed.capacity,
            parsed.startsAt,
          ],
        );
        return r.rows[0] as { outcome: string; eventId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ eventId: out.eventId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      // invalid_title | invalid_category | invalid_price |
      // invalid_capacity | invalid_starts_at
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/events/open", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${LISTING_PROJECTION}
           FROM event_listings
          WHERE state = 'open'
          ORDER BY starts_at ASC`,
      );
      return r.rows;
    });
    return reply.send({ events: rows });
  });

  app.get("/v1/events/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${LISTING_PROJECTION}
           FROM event_listings
          WHERE organizer = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ events: rows });
  });

  app.get(
    "/v1/events/:eventId",
    { schema: { params: uuidParam("eventId") } },
    async (req, reply) => {
      const { eventId } = req.params as { eventId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${LISTING_PROJECTION}
             FROM event_listings
            WHERE event_id = $1`,
          [eventId],
        );
        if (b.rows.length === 0) return null;
        const t = await c.query(
          `SELECT ${TICKET_PROJECTION}
             FROM event_tickets
            WHERE event_id = $1
            ORDER BY created_at ASC`,
          [eventId],
        );
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM event_log
            WHERE event_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [eventId],
        );
        return { event: b.rows[0], tickets: t.rows, log: e.rows };
      });
      // RLS-null answers 404 — listing existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_event" });
      }
      return reply.send(out);
    },
  );

  // ------------------------------------------------------- AMD-EVT-04 ------
  app.post(
    "/v1/events/:eventId/cancel",
    {
      config: { rateLimit: EVENT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("eventId") },
    },
    async (req, reply) => {
      const { eventId } = req.params as { eventId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT cancel_event($1) AS outcome`,
            [eventId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "cancelled") return reply.send({ state: "cancelled" });
        if (outcome === "unknown_event") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-EVT-02 ------
  app.post(
    "/v1/events/:eventId/tickets",
    {
      config: { rateLimit: EVENT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("eventId") },
    },
    async (req, reply) => {
      const { eventId } = req.params as { eventId: string };
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, ticket_id AS "ticketId"
               FROM buy_ticket($1)`,
            [eventId],
          );
          return r.rows[0] as { outcome: string; ticketId: string | null };
        });
        if (out.outcome === "purchased") {
          return reply.code(201).send({ ticketId: out.ticketId });
        }
        if (out.outcome === "unknown_event") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        if (out.outcome === "wallet_unavailable"
            || out.outcome === "insufficient_funds") {
          return reply.code(422).send({ error: out.outcome });
        }
        // illegal_state | event_started | self_purchase | blocked |
        // sold_out | duplicate_ticket
        return reply.code(409).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get("/v1/events/tickets/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${TICKET_PROJECTION}
           FROM event_tickets
          WHERE attendee = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ tickets: rows });
  });

  // ------------------------------------------------------- AMD-EVT-03 ------
  app.post(
    "/v1/events/tickets/:ticketId/check-in",
    {
      config: { rateLimit: EVENT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("ticketId") },
    },
    async (req, reply) => {
      const { ticketId } = req.params as { ticketId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT check_in_ticket($1) AS outcome`,
          [ticketId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "checked_in") return reply.send({ state: "checked_in" });
      if (outcome === "unknown_ticket") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state | already_checked_in
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-EVT-05 ------
  app.post(
    "/v1/events/tickets/:ticketId/dispute",
    {
      config: { rateLimit: EVENT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("ticketId") },
    },
    async (req, reply) => {
      const { ticketId } = req.params as { ticketId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_ticket($1) AS outcome`,
          [ticketId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_ticket") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-EVT-04 ------
  app.post(
    "/v1/events/:eventId/complete",
    {
      config: { rateLimit: EVENT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("eventId") },
    },
    async (req, reply) => {
      const { eventId } = req.params as { eventId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT complete_event($1) AS outcome`,
            [eventId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "completed") return reply.send({ state: "completed" });
        if (outcome === "unknown_event") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state | not_started
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-EVT-05 ------
  app.get(
    "/v1/moderation/events/disputed",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT t.ticket_id AS "ticketId", t.event_id AS "eventId",
                  t.attendee, t.price_minor AS "priceMinor",
                  t.hold_id AS "holdId", t.state,
                  t.created_at AS "createdAt",
                  t.checked_in_at AS "checkedInAt",
                  t.disputed_at AS "disputedAt",
                  l.organizer, l.title, l.category, l.starts_at AS "startsAt"
             FROM event_tickets t
             JOIN event_listings l ON l.event_id = t.event_id
            WHERE t.state = 'disputed'
            ORDER BY t.disputed_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ disputed: rows });
    },
  );

  app.post(
    "/v1/moderation/events/tickets/:ticketId/resolve",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("ticketId") },
    },
    async (req, reply) => {
      const parsed = parseEventResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { ticketId } = req.params as { ticketId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT resolve_event_ticket($1, $2) AS outcome`,
              [ticketId, parsed.decision],
            );
            return r.rows[0].outcome as string;
          },
          "app.moderator",
        );
        if (outcome === "resolved") return reply.send({ state: "resolved" });
        if (outcome === "invalid_decision") {
          return reply.code(400).send({ error: outcome });
        }
        if (outcome === "unknown_ticket") {
          return reply.code(404).send({ error: outcome });
        }
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );
}
