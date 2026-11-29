/**
 * Adult routes (SRS Addendum 001 — AMD-ADT-01..06).
 *
 *   POST /v1/adult/providers                      — AMD-ADT-01: list as
 *     a provider (category, rate, slot minutes — NO free text). No
 *     value moves; the definer re-proves KYC, age AND the opt-in.
 *   GET  /v1/adult/providers/active               — the directory
 *     (active listings; RLS makes it INVISIBLE to non-opted-in
 *     members), newest first.
 *   GET  /v1/adult/providers/mine                 — the caller's own
 *     listings (as provider), newest first.
 *   GET  /v1/adult/providers/:providerId          — one listing plus
 *     its sessions (party-scoped by RLS) and the append-only log.
 *     RLS-null answers 404.
 *   POST /v1/adult/providers/:providerId/deactivate — AMD-ADT-01: the
 *     provider stops taking bookings; live sessions run on. No value
 *     moves.
 *   POST /v1/adult/providers/:providerId/sessions — AMD-ADT-02: book
 *     a slot — {slotStart} is the WHOLE request: the booking carries
 *     no free text of any kind (AMD-VXT-03). The FULL rate moves into
 *     an AMD-INN-03 single-milestone escrow in the same call (the
 *     escrow IS the session). KYC, age AND the default-OFF opt-in are
 *     re-proved on BOTH sides. One live booking per client per
 *     provider (the partial unique).
 *   GET  /v1/adult/sessions/mine                  — the caller's own
 *     sessions (either role), newest first.
 *   GET  /v1/adult/sessions/:sessionId            — one session plus
 *     its log, party only (RLS-null answers 404).
 *   POST /v1/adult/sessions/:sessionId/confirm    — AMD-ADT-03: the
 *     provider accepts; confirming stops the ghost clock. No value
 *     moves.
 *   POST /v1/adult/sessions/:sessionId/decline    — AMD-ADT-03: the
 *     provider declines; the escrow walks active → disputed →
 *     refunded inside the call, so the money always comes home.
 *   POST /v1/adult/sessions/:sessionId/complete   — AMD-ADT-03: the
 *     client confirms the session happened; the single release
 *     completes the escrow and the session together.
 *   POST /v1/adult/sessions/:sessionId/dispute    — AMD-ADT-04:
 *     either party; the escrow freezes until moderation resolves.
 *     Always available — no settlement gate.
 *   GET  /v1/moderation/adult/disputed            — the dispute queue.
 *   POST /v1/moderation/adult/sessions/:sessionId/resolve —
 *     AMD-ADT-04: "refund" cancels and returns the rate; "release"
 *     completes the session. The AMD-ESC-01 four-eyes gate applies
 *     unchanged above 1,000,000 minor of remaining value —
 *     approval_required answers 202. Audited.
 *
 * AMD-ADT-05 (the lifecycle clocks) is a scheduled definer, not a
 * route: expire_stale_adult_sessions() runs on the same housekeeping
 * cadence as the health, education, service, swap, estate, savings,
 * lending, insurance, event and job expirers.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly four
 * routes: book, decline, complete and resolve; the definers repeat
 * every gate. No route ever names a raw wallet table. Platform
 * moderation sees the queues through wallet_reconciliation
 * (AMD-ESC-02).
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
  parseBookSessionBody,
  parseCreateProviderBody,
  parseSessionResolutionBody,
} from "../adult.js";

const ADULT_WRITE_RATE_LIMIT = {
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

const PROVIDER_PROJECTION = `provider_id AS "providerId", provider,
       category, rate_minor AS "rateMinor",
       slot_minutes AS "slotMinutes", currency, state,
       created_at AS "createdAt", deactivated_at AS "deactivatedAt"`;

const SESSION_PROJECTION = `session_id AS "sessionId",
       provider_id AS "providerId", client,
       agreed_minor AS "agreedMinor", slot_start AS "slotStart",
       slot_minutes AS "slotMinutes", escrow_id AS "escrowId", state,
       created_at AS "createdAt", confirmed_at AS "confirmedAt",
       declined_at AS "declinedAt", disputed_at AS "disputedAt",
       completed_at AS "completedAt", cancelled_at AS "cancelledAt"`;

const LOG_PROJECTION = `entry_id AS "entryId", provider_id AS "providerId",
       session_id AS "sessionId", actor, from_state AS "fromState",
       to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerAdultRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-ADT-01 ------
  app.post(
    "/v1/adult/providers",
    { config: { rateLimit: ADULT_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseCreateProviderBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, provider_id AS "providerId"
             FROM create_adult_provider($1, $2, $3::smallint)`,
          [
            parsed.category,
            parsed.rateMinor,
            parsed.slotMinutes,
          ],
        );
        return r.rows[0] as { outcome: string; providerId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ providerId: out.providerId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required"
          || out.outcome === "adult_required"
          || out.outcome === "opt_in_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      if (out.outcome === "duplicate_listing") {
        return reply.code(409).send({ error: out.outcome });
      }
      // invalid_category | invalid_rate | invalid_slot_minutes
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/adult/providers/active", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${PROVIDER_PROJECTION}
           FROM adult_providers
          WHERE state = 'active'
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ providers: rows });
  });

  app.get("/v1/adult/providers/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${PROVIDER_PROJECTION}
           FROM adult_providers
          WHERE provider = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ providers: rows });
  });

  app.get(
    "/v1/adult/providers/:providerId",
    { schema: { params: uuidParam("providerId") } },
    async (req, reply) => {
      const { providerId } = req.params as { providerId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${PROVIDER_PROJECTION}
             FROM adult_providers
            WHERE provider_id = $1`,
          [providerId],
        );
        if (b.rows.length === 0) return null;
        const n = await c.query(
          `SELECT ${SESSION_PROJECTION}
             FROM adult_sessions
            WHERE provider_id = $1
            ORDER BY created_at ASC`,
          [providerId],
        );
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM adult_log
            WHERE provider_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [providerId],
        );
        return { provider: b.rows[0], sessions: n.rows, log: e.rows };
      });
      // RLS-null answers 404 — listing existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_provider" });
      }
      return reply.send(out);
    },
  );

  app.post(
    "/v1/adult/providers/:providerId/deactivate",
    {
      config: { rateLimit: ADULT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("providerId") },
    },
    async (req, reply) => {
      const { providerId } = req.params as { providerId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT deactivate_adult_provider($1) AS outcome`,
          [providerId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "deactivated") return reply.send({ state: "inactive" });
      if (outcome === "unknown_provider") {
        return reply.code(404).send({ error: outcome });
      }
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-ADT-02 ------
  app.post(
    "/v1/adult/providers/:providerId/sessions",
    {
      config: { rateLimit: ADULT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("providerId") },
    },
    async (req, reply) => {
      const { providerId } = req.params as { providerId: string };
      const parsed = parseBookSessionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, session_id AS "sessionId"
               FROM book_adult_session($1, $2::timestamptz)`,
            [providerId, parsed.slotStart],
          );
          return r.rows[0] as { outcome: string; sessionId: string | null };
        });
        if (out.outcome === "booked") {
          return reply.code(201).send({ sessionId: out.sessionId });
        }
        if (out.outcome === "unknown_provider") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required"
            || out.outcome === "adult_required"
            || out.outcome === "opt_in_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        if (out.outcome === "wallet_unavailable"
            || out.outcome === "insufficient_funds"
            || out.outcome === "invalid_slot") {
          return reply.code(422).send({ error: out.outcome });
        }
        // provider_inactive | self_booking | blocked | slot_unavailable
        // | duplicate_booking
        return reply.code(409).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get("/v1/adult/sessions/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${SESSION_PROJECTION}
           FROM adult_sessions
          WHERE client = app_user()
             OR EXISTS (SELECT 1 FROM adult_providers p
                         WHERE p.provider_id = adult_sessions.provider_id
                           AND p.provider = app_user())
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ sessions: rows });
  });

  app.get(
    "/v1/adult/sessions/:sessionId",
    { schema: { params: uuidParam("sessionId") } },
    async (req, reply) => {
      const { sessionId } = req.params as { sessionId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${SESSION_PROJECTION}
             FROM adult_sessions
            WHERE session_id = $1`,
          [sessionId],
        );
        if (b.rows.length === 0) return null;
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM adult_log
            WHERE session_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [sessionId],
        );
        return { session: b.rows[0], log: e.rows };
      });
      // RLS-null answers 404 — session existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_session" });
      }
      return reply.send(out);
    },
  );

  // ------------------------------------------------------- AMD-ADT-03 ------
  app.post(
    "/v1/adult/sessions/:sessionId/confirm",
    {
      config: { rateLimit: ADULT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("sessionId") },
    },
    async (req, reply) => {
      const { sessionId } = req.params as { sessionId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT confirm_adult_session($1) AS outcome`,
          [sessionId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "confirmed") return reply.send({ state: "confirmed" });
      if (outcome === "unknown_session") {
        return reply.code(404).send({ error: outcome });
      }
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/adult/sessions/:sessionId/decline",
    {
      config: { rateLimit: ADULT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("sessionId") },
    },
    async (req, reply) => {
      const { sessionId } = req.params as { sessionId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT decline_adult_session($1) AS outcome`,
            [sessionId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "declined") return reply.send({ state: "declined" });
        if (outcome === "unknown_session") {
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

  app.post(
    "/v1/adult/sessions/:sessionId/complete",
    {
      config: { rateLimit: ADULT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("sessionId") },
    },
    async (req, reply) => {
      const { sessionId } = req.params as { sessionId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT complete_adult_session($1) AS outcome`,
            [sessionId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "completed") return reply.send({ state: "completed" });
        if (outcome === "unknown_session" || outcome === "unknown_escrow"
            || outcome === "unknown_milestone") {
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

  // ------------------------------------------------------- AMD-ADT-04 ------
  app.post(
    "/v1/adult/sessions/:sessionId/dispute",
    {
      config: { rateLimit: ADULT_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("sessionId") },
    },
    async (req, reply) => {
      const { sessionId } = req.params as { sessionId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_adult_session($1) AS outcome`,
          [sessionId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_session") {
        return reply.code(404).send({ error: outcome });
      }
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.get(
    "/v1/moderation/adult/disputed",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT s.session_id AS "sessionId",
                  s.provider_id AS "providerId", s.client,
                  s.agreed_minor AS "agreedMinor",
                  s.slot_start AS "slotStart",
                  s.slot_minutes AS "slotMinutes",
                  s.escrow_id AS "escrowId", s.state,
                  s.created_at AS "createdAt", s.confirmed_at AS "confirmedAt",
                  s.disputed_at AS "disputedAt",
                  p.provider, p.category
             FROM adult_sessions s
             JOIN adult_providers p ON p.provider_id = s.provider_id
            WHERE s.state = 'disputed'
            ORDER BY s.disputed_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ disputed: rows });
    },
  );

  app.post(
    "/v1/moderation/adult/sessions/:sessionId/resolve",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("sessionId") },
    },
    async (req, reply) => {
      const parsed = parseSessionResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { sessionId } = req.params as { sessionId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT resolve_adult_session($1, $2) AS outcome`,
              [sessionId, parsed.decision],
            );
            return r.rows[0].outcome as string;
          },
          "app.moderator",
        );
        if (outcome === "resolved") return reply.send({ state: "resolved" });
        // AMD-ESC-01: above the four-eyes threshold the request is
        // recorded and no value moves — a second moderator must approve.
        if (outcome === "approval_required") {
          return reply.code(202).send({ state: "approval_required" });
        }
        if (outcome === "invalid_decision") {
          return reply.code(400).send({ error: outcome });
        }
        if (outcome === "unknown_session") {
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
