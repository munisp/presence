/**
 * Estate and compound management routes (SRS Addendum 001 — AMD-EST-01..06).
 *
 *   POST /v1/estates                                — AMD-EST-01: create an
 *     estate; the caller becomes its manager. No value moves.
 *   GET  /v1/estates/mine                           — estates the caller
 *     manages or belongs to, newest first.
 *   GET  /v1/estates/open                           — open estates (the join
 *     surface; RLS limits to state='open').
 *   GET  /v1/estates/:estateId                      — one estate plus roster
 *     and the append-only event stream. RLS-null answers 404.
 *   POST /v1/estates/:estateId/join                 — AMD-EST-01: join (or
 *     rejoin) as a resident with a unit label. No value moves.
 *   POST /v1/estates/:estateId/leave                — leave; held due
 *     payments resolve independently.
 *   POST /v1/estates/:estateId/members/:userId/remove — manager removes a
 *     member.
 *   POST /v1/estates/:estateId/close                — manager closes the
 *     estate (one-way). No value moves.
 *   POST /v1/estates/:estateId/dues                 — AMD-EST-02: the
 *     manager opens a due period (bounded label + amount).
 *   GET  /v1/estates/:estateId/dues                 — the estate's due
 *     periods, newest first.
 *   POST /v1/estates/dues/:periodId/pay             — AMD-EST-02: the
 *     member's wallet hold IS the payment; one per member per period.
 *   POST /v1/estates/dues/:periodId/collect         — the manager collects
 *     every held payment to their wallet and closes the period.
 *   GET  /v1/estates/dues/:periodId/payments        — the payments the
 *     caller may read (own for a member, all for the manager).
 *   POST /v1/estates/payments/:paymentId/dispute    — AMD-EST-02: the paying
 *     member disputes a held payment. Always available — no settlement
 *     gate.
 *   POST /v1/estates/payments/:paymentId/resolve    — the manager resolves:
 *     "refund" voids the hold back; "release" pays it over.
 *   POST /v1/estates/:estateId/passes               — AMD-EST-03: mint a
 *     one-time visitor pass; the code returns exactly once.
 *   GET  /v1/estates/:estateId/passes               — the passes the caller
 *     may read (own for a resident, all for the manager).
 *   POST /v1/estates/:estateId/passes/validate      — the manager validates
 *     a gate code; a match admits exactly once.
 *   POST /v1/estates/passes/:passId/revoke          — the resident or the
 *     manager revokes an active pass.
 *   POST /v1/estates/:estateId/facilities           — AMD-EST-04: register a
 *     bookable facility with a daily capacity.
 *   GET  /v1/estates/:estateId/facilities           — the estate's
 *     facilities.
 *   POST /v1/estates/facilities/:facilityId/close   — the manager closes a
 *     facility; existing bookings ride their own clocks.
 *   POST /v1/estates/facilities/:facilityId/bookings — book a slot date at
 *     most 30 days out; one per member per facility per day.
 *   GET  /v1/estates/facilities/:facilityId/bookings — the bookings the
 *     caller may read (own for a member, all for the manager).
 *   POST /v1/estates/bookings/:bookingId/cancel     — the member or the
 *     manager cancels a future booking.
 *   POST /v1/estates/:estateId/notices              — AMD-EST-05: the
 *     manager posts a bounded plain-text notice.
 *   GET  /v1/estates/:estateId/notices              — the estate's notices,
 *     newest first.
 *   POST /v1/estates/notices/:noticeId/withdraw     — the manager withdraws
 *     a live notice; the row stays (append-only).
 *
 * AMD-EST-06 (pass expiry and booking completion) is a scheduled definer,
 * not a route: expire_stale_estate_rows() runs on the same housekeeping
 * cadence as the savings, service and swap expirers.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly three
 * routes: pay, collect and resolve; the definers repeat every gate. No
 * route ever names a raw wallet table. Community governance is the
 * manager's in-definer role; platform moderation sees the queues through
 * wallet_reconciliation (AMD-ESC-02).
 */

import { FastifyInstance } from "fastify";
import {
  WalletRailUnavailable,
  withRls,
  withSettlement,
} from "../auth.js";
import { EdgeContext } from "../context.js";
import {
  parseEstateBookingBody,
  parseEstateCreateBody,
  parseEstateDuePeriodBody,
  parseEstateDueResolutionBody,
  parseEstateFacilityCreateBody,
  parseEstateJoinBody,
  parseEstateNoticeBody,
  parseEstatePassCreateBody,
  parseEstatePassValidateBody,
} from "../estates.js";

const ESTATE_WRITE_RATE_LIMIT = {
  max: 30,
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

const uuidParams = (a: string, b: string) =>
  ({
    type: "object",
    required: [a, b],
    additionalProperties: false,
    properties: {
      [a]: { type: "string", format: "uuid" },
      [b]: { type: "string", format: "uuid" },
    },
  }) as const;

const ESTATE_PROJECTION = `estate_id AS "estateId", manager, name,
       member_count AS "memberCount", state,
       created_at AS "createdAt", closed_at AS "closedAt"`;

const MEMBERSHIP_PROJECTION = `member, unit_label AS "unitLabel", state,
       joined_at AS "joinedAt", removed_at AS "removedAt"`;

const PERIOD_PROJECTION = `period_id AS "periodId", estate_id AS "estateId",
       label, amount_minor AS "amountMinor", currency, state,
       created_at AS "createdAt", closed_at AS "closedAt"`;

const PAYMENT_PROJECTION = `payment_id AS "paymentId",
       period_id AS "periodId", member, amount_minor AS "amountMinor",
       hold_id AS "holdId", state, created_at AS "createdAt",
       settled_at AS "settledAt", disputed_at AS "disputedAt"`;

const PASS_PROJECTION = `pass_id AS "passId", estate_id AS "estateId",
       resident, visitor_label AS "visitorLabel",
       valid_from AS "validFrom", valid_to AS "validTo", state,
       created_at AS "createdAt", used_at AS "usedAt",
       revoked_at AS "revokedAt"`;

const FACILITY_PROJECTION = `facility_id AS "facilityId",
       estate_id AS "estateId", name, capacity, state,
       created_at AS "createdAt", closed_at AS "closedAt"`;

const BOOKING_PROJECTION = `booking_id AS "bookingId",
       facility_id AS "facilityId", member, slot_date AS "slotDate", state,
       created_at AS "createdAt", cancelled_at AS "cancelledAt"`;

const NOTICE_PROJECTION = `notice_id AS "noticeId", estate_id AS "estateId",
       author, body, state, created_at AS "createdAt",
       withdrawn_at AS "withdrawnAt"`;

const EVENT_PROJECTION = `event_id AS "eventId", actor,
       from_state AS "fromState", to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerEstateRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-EST-01 ------
  app.post(
    "/v1/estates",
    { config: { rateLimit: ESTATE_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseEstateCreateBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, estate_id AS "estateId" FROM create_estate($1)`,
          [parsed.name],
        );
        return r.rows[0] as { outcome: string; estateId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ estateId: out.estateId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      // invalid_name
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/estates/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${ESTATE_PROJECTION}
           FROM estates
          WHERE manager = app_user()
             OR EXISTS (SELECT 1 FROM estate_memberships m
                         WHERE m.estate_id = estates.estate_id
                           AND m.member = app_user())
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ estates: rows });
  });

  app.get("/v1/estates/open", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${ESTATE_PROJECTION}
           FROM estates
          WHERE state = 'open'
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ estates: rows });
  });

  app.get(
    "/v1/estates/:estateId",
    { schema: { params: uuidParam("estateId") } },
    async (req, reply) => {
      const { estateId } = req.params as { estateId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${ESTATE_PROJECTION}
             FROM estates
            WHERE estate_id = $1`,
          [estateId],
        );
        if (b.rows.length === 0) return null;
        const m = await c.query(
          `SELECT ${MEMBERSHIP_PROJECTION}
             FROM estate_memberships
            WHERE estate_id = $1
            ORDER BY joined_at ASC`,
          [estateId],
        );
        const e = await c.query(
          `SELECT ${EVENT_PROJECTION}
             FROM estate_events
            WHERE estate_id = $1
            ORDER BY at ASC, event_id ASC`,
          [estateId],
        );
        return { estate: b.rows[0], members: m.rows, events: e.rows };
      });
      // RLS-null answers 404 — estate existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_estate" });
      }
      return reply.send(out);
    },
  );

  app.post(
    "/v1/estates/:estateId/join",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("estateId") },
    },
    async (req, reply) => {
      const parsed = parseEstateJoinBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { estateId } = req.params as { estateId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT join_estate($1, $2) AS outcome`,
          [estateId, parsed.unitLabel],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "joined") return reply.code(201).send({ state: "joined" });
      if (outcome === "unknown_estate") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden" || outcome === "kyc_required") {
        return reply.code(403).send({ error: outcome });
      }
      if (outcome === "invalid_unit_label") {
        return reply.code(422).send({ error: outcome });
      }
      // illegal_state | already_member
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/estates/:estateId/leave",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("estateId") },
    },
    async (req, reply) => {
      const { estateId } = req.params as { estateId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT leave_estate($1) AS outcome`,
          [estateId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "left") return reply.send({ state: "left" });
      if (outcome === "unknown_estate") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // not_a_member | member_removed
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/estates/:estateId/members/:userId/remove",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParams("estateId", "userId") },
    },
    async (req, reply) => {
      const { estateId, userId } = req.params as { estateId: string; userId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT remove_estate_member($1, $2) AS outcome`,
          [estateId, userId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "removed") return reply.send({ state: "removed" });
      if (outcome === "unknown_estate") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // not_a_member | member_removed | manager_cannot_be_removed
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/estates/:estateId/close",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("estateId") },
    },
    async (req, reply) => {
      const { estateId } = req.params as { estateId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT close_estate($1) AS outcome`,
          [estateId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "closed") return reply.send({ state: "closed" });
      if (outcome === "unknown_estate") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-EST-02 ------
  app.post(
    "/v1/estates/:estateId/dues",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("estateId") },
    },
    async (req, reply) => {
      const parsed = parseEstateDuePeriodBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { estateId } = req.params as { estateId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, period_id AS "periodId"
             FROM create_due_period($1, $2, $3)`,
          [estateId, parsed.label, parsed.amountMinor],
        );
        return r.rows[0] as { outcome: string; periodId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ periodId: out.periodId });
      }
      if (out.outcome === "unknown_estate") {
        return reply.code(404).send({ error: out.outcome });
      }
      if (out.outcome === "forbidden") {
        return reply.code(403).send({ error: out.outcome });
      }
      if (out.outcome === "invalid_label" || out.outcome === "invalid_amount") {
        return reply.code(422).send({ error: out.outcome });
      }
      // illegal_state | duplicate_period
      return reply.code(409).send({ error: out.outcome });
    },
  );

  app.get(
    "/v1/estates/:estateId/dues",
    { schema: { params: uuidParam("estateId") } },
    async (req, reply) => {
      const { estateId } = req.params as { estateId: string };
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${PERIOD_PROJECTION}
             FROM estate_due_periods
            WHERE estate_id = $1
            ORDER BY created_at DESC`,
          [estateId],
        );
        return r.rows;
      });
      return reply.send({ periods: rows });
    },
  );

  app.post(
    "/v1/estates/dues/:periodId/pay",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("periodId") },
    },
    async (req, reply) => {
      const { periodId } = req.params as { periodId: string };
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, payment_id AS "paymentId"
               FROM pay_estate_due($1)`,
            [periodId],
          );
          return r.rows[0] as { outcome: string; paymentId: string | null };
        });
        if (out.outcome === "paid") {
          return reply.code(201).send({ paymentId: out.paymentId });
        }
        if (out.outcome === "unknown_period") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        if (out.outcome === "wallet_unavailable"
            || out.outcome === "insufficient_funds") {
          return reply.code(422).send({ error: out.outcome });
        }
        // illegal_state | not_a_member | member_removed | already_paid
        return reply.code(409).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.post(
    "/v1/estates/dues/:periodId/collect",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("periodId") },
    },
    async (req, reply) => {
      const { periodId } = req.params as { periodId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT collect_due_period($1) AS outcome`,
            [periodId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "collected") return reply.send({ state: "collected" });
        if (outcome === "unknown_period") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state | no_held_payments
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get(
    "/v1/estates/dues/:periodId/payments",
    { schema: { params: uuidParam("periodId") } },
    async (req, reply) => {
      const { periodId } = req.params as { periodId: string };
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${PAYMENT_PROJECTION}
             FROM estate_due_payments
            WHERE period_id = $1
            ORDER BY created_at ASC`,
          [periodId],
        );
        return r.rows;
      });
      return reply.send({ payments: rows });
    },
  );

  app.post(
    "/v1/estates/payments/:paymentId/dispute",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("paymentId") },
    },
    async (req, reply) => {
      const { paymentId } = req.params as { paymentId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_estate_due($1) AS outcome`,
          [paymentId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_payment") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/estates/payments/:paymentId/resolve",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("paymentId") },
    },
    async (req, reply) => {
      const parsed = parseEstateDueResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { paymentId } = req.params as { paymentId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT resolve_estate_due($1, $2) AS outcome`,
            [paymentId, parsed.decision],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "resolved") return reply.send({ state: "resolved" });
        if (outcome === "invalid_decision") {
          return reply.code(400).send({ error: outcome });
        }
        if (outcome === "unknown_payment") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-EST-03 ------
  app.post(
    "/v1/estates/:estateId/passes",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("estateId") },
    },
    async (req, reply) => {
      const parsed = parseEstatePassCreateBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { estateId } = req.params as { estateId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, pass_id AS "passId", code
             FROM create_visitor_pass($1, $2, $3::timestamptz, $4::timestamptz)`,
          [estateId, parsed.visitorLabel, parsed.validFrom, parsed.validTo],
        );
        return r.rows[0] as {
          outcome: string; passId: string | null; code: string | null;
        };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ passId: out.passId, code: out.code });
      }
      if (out.outcome === "unknown_estate") {
        return reply.code(404).send({ error: out.outcome });
      }
      if (out.outcome === "forbidden") {
        return reply.code(403).send({ error: out.outcome });
      }
      if (out.outcome === "invalid_label" || out.outcome === "invalid_window") {
        return reply.code(422).send({ error: out.outcome });
      }
      // illegal_state | not_a_member | member_removed
      return reply.code(409).send({ error: out.outcome });
    },
  );

  app.get(
    "/v1/estates/:estateId/passes",
    { schema: { params: uuidParam("estateId") } },
    async (req, reply) => {
      const { estateId } = req.params as { estateId: string };
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${PASS_PROJECTION}
             FROM estate_visitor_passes
            WHERE estate_id = $1
            ORDER BY created_at DESC`,
          [estateId],
        );
        return r.rows;
      });
      return reply.send({ passes: rows });
    },
  );

  app.post(
    "/v1/estates/:estateId/passes/validate",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("estateId") },
    },
    async (req, reply) => {
      const parsed = parseEstatePassValidateBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { estateId } = req.params as { estateId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, pass_id AS "passId"
             FROM validate_visitor_pass($1, $2)`,
          [estateId, parsed.code],
        );
        return r.rows[0] as { outcome: string; passId: string | null };
      });
      if (out.outcome === "admitted") {
        return reply.send({ state: "admitted", passId: out.passId });
      }
      if (out.outcome === "unknown_estate") {
        return reply.code(404).send({ error: out.outcome });
      }
      if (out.outcome === "forbidden") {
        return reply.code(403).send({ error: out.outcome });
      }
      // not_found | not_yet_valid | expired | already_used | revoked
      return reply.code(409).send({ error: out.outcome });
    },
  );

  app.post(
    "/v1/estates/passes/:passId/revoke",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("passId") },
    },
    async (req, reply) => {
      const { passId } = req.params as { passId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT revoke_visitor_pass($1) AS outcome`,
          [passId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "revoked") return reply.send({ state: "revoked" });
      if (outcome === "unknown_pass") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-EST-04 ------
  app.post(
    "/v1/estates/:estateId/facilities",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("estateId") },
    },
    async (req, reply) => {
      const parsed = parseEstateFacilityCreateBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { estateId } = req.params as { estateId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, facility_id AS "facilityId"
             FROM create_facility($1, $2, $3::smallint)`,
          [estateId, parsed.name, parsed.capacity],
        );
        return r.rows[0] as { outcome: string; facilityId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ facilityId: out.facilityId });
      }
      if (out.outcome === "unknown_estate") {
        return reply.code(404).send({ error: out.outcome });
      }
      if (out.outcome === "forbidden") {
        return reply.code(403).send({ error: out.outcome });
      }
      if (out.outcome === "invalid_name" || out.outcome === "invalid_capacity") {
        return reply.code(422).send({ error: out.outcome });
      }
      // illegal_state
      return reply.code(409).send({ error: out.outcome });
    },
  );

  app.get(
    "/v1/estates/:estateId/facilities",
    { schema: { params: uuidParam("estateId") } },
    async (req, reply) => {
      const { estateId } = req.params as { estateId: string };
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${FACILITY_PROJECTION}
             FROM estate_facilities
            WHERE estate_id = $1
            ORDER BY created_at ASC`,
          [estateId],
        );
        return r.rows;
      });
      return reply.send({ facilities: rows });
    },
  );

  app.post(
    "/v1/estates/facilities/:facilityId/close",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("facilityId") },
    },
    async (req, reply) => {
      const { facilityId } = req.params as { facilityId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT close_facility($1) AS outcome`,
          [facilityId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "closed") return reply.send({ state: "closed" });
      if (outcome === "unknown_facility") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/estates/facilities/:facilityId/bookings",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("facilityId") },
    },
    async (req, reply) => {
      const parsed = parseEstateBookingBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { facilityId } = req.params as { facilityId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, booking_id AS "bookingId"
             FROM book_facility($1, $2::date)`,
          [facilityId, parsed.slotDate],
        );
        return r.rows[0] as { outcome: string; bookingId: string | null };
      });
      if (out.outcome === "booked") {
        return reply.code(201).send({ bookingId: out.bookingId });
      }
      if (out.outcome === "unknown_facility") {
        return reply.code(404).send({ error: out.outcome });
      }
      if (out.outcome === "forbidden") {
        return reply.code(403).send({ error: out.outcome });
      }
      if (out.outcome === "invalid_date") {
        return reply.code(422).send({ error: out.outcome });
      }
      // illegal_state | not_a_member | member_removed | facility_full
      // | already_booked
      return reply.code(409).send({ error: out.outcome });
    },
  );

  app.get(
    "/v1/estates/facilities/:facilityId/bookings",
    { schema: { params: uuidParam("facilityId") } },
    async (req, reply) => {
      const { facilityId } = req.params as { facilityId: string };
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${BOOKING_PROJECTION}
             FROM estate_facility_bookings
            WHERE facility_id = $1
            ORDER BY slot_date ASC, created_at ASC`,
          [facilityId],
        );
        return r.rows;
      });
      return reply.send({ bookings: rows });
    },
  );

  app.post(
    "/v1/estates/bookings/:bookingId/cancel",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("bookingId") },
    },
    async (req, reply) => {
      const { bookingId } = req.params as { bookingId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT cancel_facility_booking($1) AS outcome`,
          [bookingId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "cancelled") return reply.send({ state: "cancelled" });
      if (outcome === "unknown_booking") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-EST-05 ------
  app.post(
    "/v1/estates/:estateId/notices",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("estateId") },
    },
    async (req, reply) => {
      const parsed = parseEstateNoticeBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { estateId } = req.params as { estateId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, notice_id AS "noticeId"
             FROM post_estate_notice($1, $2)`,
          [estateId, parsed.body],
        );
        return r.rows[0] as { outcome: string; noticeId: string | null };
      });
      if (out.outcome === "posted") {
        return reply.code(201).send({ noticeId: out.noticeId });
      }
      if (out.outcome === "unknown_estate") {
        return reply.code(404).send({ error: out.outcome });
      }
      if (out.outcome === "forbidden") {
        return reply.code(403).send({ error: out.outcome });
      }
      if (out.outcome === "invalid_body") {
        return reply.code(422).send({ error: out.outcome });
      }
      // illegal_state
      return reply.code(409).send({ error: out.outcome });
    },
  );

  app.get(
    "/v1/estates/:estateId/notices",
    { schema: { params: uuidParam("estateId") } },
    async (req, reply) => {
      const { estateId } = req.params as { estateId: string };
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${NOTICE_PROJECTION}
             FROM estate_notices
            WHERE estate_id = $1
            ORDER BY created_at DESC`,
          [estateId],
        );
        return r.rows;
      });
      return reply.send({ notices: rows });
    },
  );

  app.post(
    "/v1/estates/notices/:noticeId/withdraw",
    {
      config: { rateLimit: ESTATE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("noticeId") },
    },
    async (req, reply) => {
      const { noticeId } = req.params as { noticeId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT withdraw_estate_notice($1) AS outcome`,
          [noticeId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "withdrawn") return reply.send({ state: "withdrawn" });
      if (outcome === "unknown_notice") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      return reply.code(409).send({ error: outcome });
    },
  );
}
