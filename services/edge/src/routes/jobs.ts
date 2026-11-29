/**
 * Gig-work routes (SRS Addendum 001 — AMD-JOB-01..06).
 *
 *   POST /v1/jobs                            — AMD-JOB-01: post a gig
 *     (title, category, pay, needed-by). No value moves; the definer
 *     re-proves KYC at use.
 *   GET  /v1/jobs/open                       — open listings (the job
 *     board surface; RLS limits to state='open'), soonest needed-by
 *     first.
 *   GET  /v1/jobs/mine                       — the caller's own listings
 *     (as poster), newest first.
 *   GET  /v1/jobs/:jobId                     — one listing plus its
 *     engagements and the append-only job log. RLS-null answers 404.
 *   POST /v1/jobs/:jobId/cancel              — AMD-JOB-04: the poster
 *     cancels — every live engagement (engaged + disputed) is refunded
 *     in one atomic definer call inside the settlement gate.
 *   POST /v1/jobs/:jobId/accept              — AMD-JOB-02: accept the
 *     gig — the POSTER's pay moves into an AMD-PAY-12 hold as work
 *     escrow. One live engagement per job (AMD-JOB-02 partial unique).
 *   GET  /v1/jobs/engagements/mine           — the caller's own
 *     engagements (as worker), newest first.
 *   POST /v1/jobs/engagements/:engagementId/mark-done — AMD-JOB-03: the
 *     worker stamps the work done — once, only while engaged. Always
 *     available — no settlement gate; no value moves.
 *   POST /v1/jobs/engagements/:engagementId/dispute — AMD-JOB-05: EITHER
 *     party escalates a live engagement. Always available — no
 *     settlement gate.
 *   POST /v1/jobs/:jobId/complete            — AMD-JOB-04: once every
 *     live engagement is done-stamped, the poster completes — every
 *     ENGAGED engagement pays out to its worker atomically; disputed
 *     engagements stay put for moderation.
 *   GET  /v1/moderation/jobs/disputed        — the dispute queue.
 *   POST /v1/moderation/jobs/engagements/:engagementId/resolve —
 *     AMD-JOB-05: "refund" voids the hold back to the poster; "release"
 *     pays the hold to the worker. Audited.
 *
 * AMD-JOB-06 (auto-cancel) is a scheduled definer, not a route:
 * expire_stale_jobs() runs on the same housekeeping cadence as the
 * event, estate, savings, service, swap, lending and insurance
 * expirers, and refunds every live engagement on any job still open 30
 * days after its needed-by.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly four
 * routes: cancel, accept, complete and resolve; the definers repeat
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
  parseCreateJobBody,
  parseJobResolutionBody,
} from "../jobs.js";

const JOB_WRITE_RATE_LIMIT = {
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

const LISTING_PROJECTION = `job_id AS "jobId", poster, title, category,
       pay_minor AS "payMinor", needed_by AS "neededBy", currency, state,
       created_at AS "createdAt", completed_at AS "completedAt",
       cancelled_at AS "cancelledAt"`;

const ENGAGEMENT_PROJECTION = `engagement_id AS "engagementId",
       job_id AS "jobId", worker, pay_minor AS "payMinor",
       hold_id AS "holdId", state, created_at AS "createdAt",
       done_at AS "doneAt", disputed_at AS "disputedAt",
       resolved_at AS "resolvedAt"`;

const LOG_PROJECTION = `entry_id AS "entryId", job_id AS "jobId",
       engagement_id AS "engagementId", actor, from_state AS "fromState",
       to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerJobsRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-JOB-01 ------
  app.post(
    "/v1/jobs",
    { config: { rateLimit: JOB_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseCreateJobBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, job_id AS "jobId"
             FROM create_job($1, $2, $3, $4)`,
          [
            parsed.title,
            parsed.category,
            parsed.payMinor,
            parsed.neededBy,
          ],
        );
        return r.rows[0] as { outcome: string; jobId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ jobId: out.jobId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      // invalid_title | invalid_category | invalid_pay |
      // invalid_needed_by
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/jobs/open", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${LISTING_PROJECTION}
           FROM job_listings
          WHERE state = 'open'
          ORDER BY needed_by ASC`,
      );
      return r.rows;
    });
    return reply.send({ jobs: rows });
  });

  app.get("/v1/jobs/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${LISTING_PROJECTION}
           FROM job_listings
          WHERE poster = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ jobs: rows });
  });

  app.get(
    "/v1/jobs/:jobId",
    { schema: { params: uuidParam("jobId") } },
    async (req, reply) => {
      const { jobId } = req.params as { jobId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${LISTING_PROJECTION}
             FROM job_listings
            WHERE job_id = $1`,
          [jobId],
        );
        if (b.rows.length === 0) return null;
        const g = await c.query(
          `SELECT ${ENGAGEMENT_PROJECTION}
             FROM job_engagements
            WHERE job_id = $1
            ORDER BY created_at ASC`,
          [jobId],
        );
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM job_log
            WHERE job_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [jobId],
        );
        return { job: b.rows[0], engagements: g.rows, log: e.rows };
      });
      // RLS-null answers 404 — listing existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_job" });
      }
      return reply.send(out);
    },
  );

  // ------------------------------------------------------- AMD-JOB-04 ------
  app.post(
    "/v1/jobs/:jobId/cancel",
    {
      config: { rateLimit: JOB_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("jobId") },
    },
    async (req, reply) => {
      const { jobId } = req.params as { jobId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT cancel_job($1) AS outcome`,
            [jobId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "cancelled") return reply.send({ state: "cancelled" });
        if (outcome === "unknown_job") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-JOB-02 ------
  app.post(
    "/v1/jobs/:jobId/accept",
    {
      config: { rateLimit: JOB_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("jobId") },
    },
    async (req, reply) => {
      const { jobId } = req.params as { jobId: string };
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, engagement_id AS "engagementId"
               FROM accept_job($1)`,
            [jobId],
          );
          return r.rows[0] as { outcome: string; engagementId: string | null };
        });
        if (out.outcome === "accepted") {
          return reply.code(201).send({ engagementId: out.engagementId });
        }
        if (out.outcome === "unknown_job") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        if (out.outcome === "poster_wallet_unavailable"
            || out.outcome === "insufficient_funds") {
          return reply.code(422).send({ error: out.outcome });
        }
        // illegal_state | listing_expired | self_accept | blocked |
        // job_taken
        return reply.code(409).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get("/v1/jobs/engagements/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${ENGAGEMENT_PROJECTION}
           FROM job_engagements
          WHERE worker = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ engagements: rows });
  });

  // ------------------------------------------------------- AMD-JOB-03 ------
  app.post(
    "/v1/jobs/engagements/:engagementId/mark-done",
    {
      config: { rateLimit: JOB_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("engagementId") },
    },
    async (req, reply) => {
      const { engagementId } = req.params as { engagementId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT mark_job_done($1) AS outcome`,
          [engagementId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "marked_done") return reply.send({ state: "marked_done" });
      if (outcome === "unknown_engagement") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state | already_marked_done
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-JOB-05 ------
  app.post(
    "/v1/jobs/engagements/:engagementId/dispute",
    {
      config: { rateLimit: JOB_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("engagementId") },
    },
    async (req, reply) => {
      const { engagementId } = req.params as { engagementId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_job($1) AS outcome`,
          [engagementId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_engagement") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-JOB-04 ------
  app.post(
    "/v1/jobs/:jobId/complete",
    {
      config: { rateLimit: JOB_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("jobId") },
    },
    async (req, reply) => {
      const { jobId } = req.params as { jobId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT complete_job($1) AS outcome`,
            [jobId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "completed") return reply.send({ state: "completed" });
        if (outcome === "unknown_job") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state | not_marked_done
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-JOB-05 ------
  app.get(
    "/v1/moderation/jobs/disputed",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT g.engagement_id AS "engagementId", g.job_id AS "jobId",
                  g.worker, g.pay_minor AS "payMinor",
                  g.hold_id AS "holdId", g.state,
                  g.created_at AS "createdAt",
                  g.done_at AS "doneAt",
                  g.disputed_at AS "disputedAt",
                  l.poster, l.title, l.category, l.needed_by AS "neededBy"
             FROM job_engagements g
             JOIN job_listings l ON l.job_id = g.job_id
            WHERE g.state = 'disputed'
            ORDER BY g.disputed_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ disputed: rows });
    },
  );

  app.post(
    "/v1/moderation/jobs/engagements/:engagementId/resolve",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("engagementId") },
    },
    async (req, reply) => {
      const parsed = parseJobResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { engagementId } = req.params as { engagementId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT resolve_job($1, $2) AS outcome`,
              [engagementId, parsed.decision],
            );
            return r.rows[0].outcome as string;
          },
          "app.moderator",
        );
        if (outcome === "resolved") return reply.send({ state: "resolved" });
        if (outcome === "invalid_decision") {
          return reply.code(400).send({ error: outcome });
        }
        if (outcome === "unknown_engagement") {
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
