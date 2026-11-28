/**
 * Rotating savings circle routes (SRS Addendum 001 — AMD-SAV-01..06).
 *
 *   POST /v1/savings/circles                      — AMD-SAV-01: create a
 *     circle; the creator takes slot 1. No value moves.
 *   GET  /v1/savings/circles/mine                 — circles the caller
 *     belongs to, newest first.
 *   GET  /v1/savings/circles/open                 — AMD-SAV-01: open circles
 *     accepting members (the join surface; RLS limits to state='open').
 *   GET  /v1/savings/circles/:circleId            — one circle plus roster,
 *     contributions and the append-only event stream. RLS-null answers
 *     404 — circle membership is never leaked.
 *   POST /v1/savings/circles/:circleId/join       — AMD-SAV-01: take the
 *     next slot in an open circle. A block against any member refuses.
 *   POST /v1/savings/circles/:circleId/start      — the creator starts a
 *     FULL circle; the roster freezes. No value moves.
 *   POST /v1/savings/circles/:circleId/contribute — AMD-SAV-02: the caller's
 *     wallet hold IS the round commitment; one per member per round.
 *   POST /v1/savings/circles/:circleId/settle     — AMD-SAV-03: once every
 *     active member holds a contribution, the pot pays to the round's slot
 *     holder; the last round completes the circle.
 *   POST /v1/savings/circles/:circleId/dispute    — AMD-SAV-04: any member;
 *     the pending round freezes until moderation resolves. Always
 *     available — no settlement gate.
 *   GET  /v1/moderation/savings/disputed          — the dispute queue.
 *   POST /v1/moderation/savings/:circleId/resolve — AMD-SAV-04: "refund"
 *     voids the pending round's holds back and cancels; "release" pays the
 *     arrived contributions to the slot holder, defaults the missing
 *     members and resumes. Audited.
 *
 * AMD-SAV-05 (the ghosting and stall clocks) is a scheduled definer, not a
 * route: expire_stale_savings() runs on the same housekeeping cadence as
 * the service and swap expirers.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch; the definers repeat
 * every gate. No route ever names a raw wallet table.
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
  parseSavingsCreateBody,
  parseSavingsResolutionBody,
} from "../savings.js";

const SAVINGS_WRITE_RATE_LIMIT = {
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

const CIRCLE_PROJECTION = `circle_id AS "circleId", creator,
       contribution_minor AS "contributionMinor", currency, cadence,
       capacity, member_count AS "memberCount",
       current_round AS "currentRound",
       round_opened_at AS "roundOpenedAt", state,
       created_at AS "createdAt", started_at AS "startedAt",
       completed_at AS "completedAt", cancelled_at AS "cancelledAt",
       disputed_at AS "disputedAt"`;

const MEMBERSHIP_PROJECTION = `member, slot, state, joined_at AS "joinedAt"`;

const CONTRIBUTION_PROJECTION = `contribution_id AS "contributionId",
       round_no AS "roundNo", member, amount_minor AS "amountMinor",
       hold_id AS "holdId", state,
       created_at AS "createdAt", settled_at AS "settledAt"`;

const EVENT_PROJECTION = `event_id AS "eventId", actor,
       from_state AS "fromState", to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerSavingsRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-SAV-01 ------
  app.post(
    "/v1/savings/circles",
    { config: { rateLimit: SAVINGS_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseSavingsCreateBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, circle_id AS "circleId"
             FROM create_savings_circle($1, $2, $3::smallint)`,
          [parsed.contributionMinor, parsed.cadence, parsed.capacity],
        );
        return r.rows[0] as { outcome: string; circleId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ circleId: out.circleId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      // invalid_amount | invalid_cadence | invalid_capacity
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/savings/circles/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${CIRCLE_PROJECTION}
           FROM savings_circles
          WHERE EXISTS (SELECT 1 FROM savings_memberships m
                         WHERE m.circle_id = savings_circles.circle_id
                           AND m.member = app_user())
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ circles: rows });
  });

  app.get("/v1/savings/circles/open", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${CIRCLE_PROJECTION}
           FROM savings_circles
          WHERE state = 'open'
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ circles: rows });
  });

  app.get(
    "/v1/savings/circles/:circleId",
    { schema: { params: uuidParam("circleId") } },
    async (req, reply) => {
      const { circleId } = req.params as { circleId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${CIRCLE_PROJECTION}
             FROM savings_circles
            WHERE circle_id = $1`,
          [circleId],
        );
        if (b.rows.length === 0) return null;
        const m = await c.query(
          `SELECT ${MEMBERSHIP_PROJECTION}
             FROM savings_memberships
            WHERE circle_id = $1
            ORDER BY slot ASC`,
          [circleId],
        );
        const ct = await c.query(
          `SELECT ${CONTRIBUTION_PROJECTION}
             FROM savings_contributions
            WHERE circle_id = $1
            ORDER BY round_no ASC, created_at ASC`,
          [circleId],
        );
        const e = await c.query(
          `SELECT ${EVENT_PROJECTION}
             FROM savings_events
            WHERE circle_id = $1
            ORDER BY at ASC, event_id ASC`,
          [circleId],
        );
        return {
          circle: b.rows[0],
          members: m.rows,
          contributions: ct.rows,
          events: e.rows,
        };
      });
      // RLS-null answers 404 — circle existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_circle" });
      }
      return reply.send(out);
    },
  );

  app.post(
    "/v1/savings/circles/:circleId/join",
    {
      config: { rateLimit: SAVINGS_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("circleId") },
    },
    async (req, reply) => {
      const { circleId } = req.params as { circleId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, slot FROM join_savings_circle($1)`,
          [circleId],
        );
        return r.rows[0] as { outcome: string; slot: number | null };
      });
      if (out.outcome === "joined") {
        return reply.code(201).send({ slot: out.slot });
      }
      if (out.outcome === "unknown_circle") {
        return reply.code(404).send({ error: out.outcome });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required"
          || out.outcome === "blocked") {
        return reply.code(403).send({ error: out.outcome });
      }
      // illegal_state | already_member | circle_full
      return reply.code(409).send({ error: out.outcome });
    },
  );

  app.post(
    "/v1/savings/circles/:circleId/start",
    {
      config: { rateLimit: SAVINGS_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("circleId") },
    },
    async (req, reply) => {
      const { circleId } = req.params as { circleId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT start_savings_circle($1) AS outcome`,
          [circleId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "started") return reply.send({ state: "started" });
      if (outcome === "unknown_circle") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state | not_full
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-SAV-02 ------
  app.post(
    "/v1/savings/circles/:circleId/contribute",
    {
      config: { rateLimit: SAVINGS_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("circleId") },
    },
    async (req, reply) => {
      const { circleId } = req.params as { circleId: string };
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, contribution_id AS "contributionId"
               FROM contribute_savings_round($1)`,
            [circleId],
          );
          return r.rows[0] as { outcome: string; contributionId: string | null };
        });
        if (out.outcome === "contributed") {
          return reply.code(201).send({ contributionId: out.contributionId });
        }
        if (out.outcome === "unknown_circle") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        if (out.outcome === "wallet_unavailable"
            || out.outcome === "insufficient_funds") {
          return reply.code(422).send({ error: out.outcome });
        }
        // illegal_state | not_a_member | member_defaulted
        // | already_contributed
        return reply.code(409).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-SAV-03 ------
  app.post(
    "/v1/savings/circles/:circleId/settle",
    {
      config: { rateLimit: SAVINGS_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("circleId") },
    },
    async (req, reply) => {
      const { circleId } = req.params as { circleId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT settle_savings_round($1) AS outcome`,
            [circleId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "settled") return reply.send({ state: "settled" });
        if (outcome === "completed") return reply.send({ state: "completed" });
        if (outcome === "unknown_circle") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state | incomplete_round
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-SAV-04 ------
  app.post(
    "/v1/savings/circles/:circleId/dispute",
    {
      config: { rateLimit: SAVINGS_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("circleId") },
    },
    async (req, reply) => {
      const { circleId } = req.params as { circleId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_savings_circle($1) AS outcome`,
          [circleId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_circle") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      return reply.code(409).send({ error: outcome });
    },
  );

  app.get(
    "/v1/moderation/savings/disputed",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${CIRCLE_PROJECTION}
             FROM savings_circles
            WHERE state = 'disputed'
            ORDER BY disputed_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ disputed: rows });
    },
  );

  app.post(
    "/v1/moderation/savings/:circleId/resolve",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("circleId") },
    },
    async (req, reply) => {
      const parsed = parseSavingsResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { circleId } = req.params as { circleId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT resolve_savings_circle($1, $2) AS outcome`,
              [circleId, parsed.decision],
            );
            return r.rows[0].outcome as string;
          },
          "app.moderator",
        );
        if (outcome === "resolved") return reply.send({ state: "resolved" });
        if (outcome === "invalid_decision") {
          return reply.code(400).send({ error: outcome });
        }
        if (outcome === "unknown_circle") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state | recipient_defaulted
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );
}
