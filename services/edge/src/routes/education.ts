/**
 * Education routes (SRS Addendum 001 — AMD-EDU-01..06).
 *
 *   POST /v1/education/courses                     — AMD-EDU-01: list a
 *     course (title, category, price, milestones, capacity). No value
 *     moves; the definer re-proves KYC at use.
 *   GET  /v1/education/courses/open                — open courses (the
 *     catalogue surface; RLS limits to state='open'), newest first.
 *   GET  /v1/education/courses/mine                — the caller's own
 *     courses (as tutor), newest first.
 *   GET  /v1/education/courses/:courseId           — one course plus its
 *     enrollments and the append-only log. RLS-null answers 404.
 *   POST /v1/education/courses/:courseId/close     — AMD-EDU-01: the
 *     tutor stops selling seats; live enrollments run on. No value
 *     moves.
 *   POST /v1/education/courses/:courseId/enrollments — AMD-EDU-02:
 *     enroll — the FULL price moves into an AMD-INN-03 milestone escrow
 *     in the same call (the escrow IS the enrollment). One live
 *     enrollment per learner per course (the partial unique).
 *   GET  /v1/education/enrollments/mine            — the caller's own
 *     enrollments (either role), newest first.
 *   GET  /v1/education/enrollments/:enrollmentId   — one enrollment plus
 *     its log, party only (RLS-null answers 404).
 *   POST /v1/education/enrollments/:enrollmentId/start — AMD-EDU-03: the
 *     tutor marks delivery begun; starting stops the 168 h ghosting
 *     clock. No value moves.
 *   POST /v1/education/enrollments/:enrollmentId/milestones/:milestone/confirm
 *     — AMD-EDU-03: the learner releases one milestone; the last
 *     release completes the escrow and the enrollment together.
 *   POST /v1/education/enrollments/:enrollmentId/dispute — AMD-EDU-04:
 *     either party; the escrow freezes until moderation resolves.
 *     Always available — no settlement gate.
 *   GET  /v1/moderation/education/disputed         — the dispute queue.
 *   POST /v1/moderation/education/enrollments/:enrollmentId/resolve —
 *     AMD-EDU-04: "refund" cancels and returns the remaining milestones;
 *     "release" completes the enrollment. The AMD-ESC-01 four-eyes gate
 *     applies unchanged above 1,000,000 minor of remaining value —
 *     approval_required answers 202. Audited.
 *
 * AMD-EDU-05 (the lifecycle clocks) is a scheduled definer, not a
 * route: expire_stale_enrollments() runs on the same housekeeping
 * cadence as the service, swap, estate, savings, lending, insurance,
 * event and job expirers.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly three
 * routes: enroll, confirm and resolve; the definers repeat every gate.
 * No route ever names a raw wallet table. Platform moderation sees the
 * queues through wallet_reconciliation (AMD-ESC-02).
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
  COURSE_MAX_MILESTONES,
  parseCreateCourseBody,
  parseEnrollmentResolutionBody,
} from "../education.js";

const EDUCATION_WRITE_RATE_LIMIT = {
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

const milestoneParams = {
  type: "object",
  required: ["enrollmentId", "milestone"],
  additionalProperties: false,
  properties: {
    enrollmentId: { type: "string", format: "uuid" },
    milestone: { type: "integer", minimum: 1, maximum: COURSE_MAX_MILESTONES },
  },
} as const;

const COURSE_PROJECTION = `course_id AS "courseId", tutor, title, category,
       price_minor AS "priceMinor", milestones, capacity, currency, state,
       created_at AS "createdAt", closed_at AS "closedAt"`;

const ENROLLMENT_PROJECTION = `enrollment_id AS "enrollmentId",
       course_id AS "courseId", learner, agreed_minor AS "agreedMinor",
       milestones, escrow_id AS "escrowId", state,
       created_at AS "createdAt", started_at AS "startedAt",
       disputed_at AS "disputedAt", completed_at AS "completedAt",
       cancelled_at AS "cancelledAt"`;

const LOG_PROJECTION = `entry_id AS "entryId", course_id AS "courseId",
       enrollment_id AS "enrollmentId", actor, from_state AS "fromState",
       to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerEducationRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-EDU-01 ------
  app.post(
    "/v1/education/courses",
    { config: { rateLimit: EDUCATION_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseCreateCourseBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, course_id AS "courseId"
             FROM create_course($1, $2, $3, $4::smallint, $5)`,
          [
            parsed.title,
            parsed.category,
            parsed.priceMinor,
            parsed.milestones,
            parsed.capacity,
          ],
        );
        return r.rows[0] as { outcome: string; courseId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ courseId: out.courseId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      // invalid_title | invalid_category | invalid_price |
      // invalid_milestones | invalid_capacity
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/education/courses/open", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${COURSE_PROJECTION}
           FROM edu_courses
          WHERE state = 'open'
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ courses: rows });
  });

  app.get("/v1/education/courses/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${COURSE_PROJECTION}
           FROM edu_courses
          WHERE tutor = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ courses: rows });
  });

  app.get(
    "/v1/education/courses/:courseId",
    { schema: { params: uuidParam("courseId") } },
    async (req, reply) => {
      const { courseId } = req.params as { courseId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${COURSE_PROJECTION}
             FROM edu_courses
            WHERE course_id = $1`,
          [courseId],
        );
        if (b.rows.length === 0) return null;
        const n = await c.query(
          `SELECT ${ENROLLMENT_PROJECTION}
             FROM edu_enrollments
            WHERE course_id = $1
            ORDER BY created_at ASC`,
          [courseId],
        );
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM edu_log
            WHERE course_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [courseId],
        );
        return { course: b.rows[0], enrollments: n.rows, log: e.rows };
      });
      // RLS-null answers 404 — course existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_course" });
      }
      return reply.send(out);
    },
  );

  app.post(
    "/v1/education/courses/:courseId/close",
    {
      config: { rateLimit: EDUCATION_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("courseId") },
    },
    async (req, reply) => {
      const { courseId } = req.params as { courseId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT close_course($1) AS outcome`,
          [courseId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "closed") return reply.send({ state: "closed" });
      if (outcome === "unknown_course") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-EDU-02 ------
  app.post(
    "/v1/education/courses/:courseId/enrollments",
    {
      config: { rateLimit: EDUCATION_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("courseId") },
    },
    async (req, reply) => {
      const { courseId } = req.params as { courseId: string };
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, enrollment_id AS "enrollmentId"
               FROM enroll_course($1)`,
            [courseId],
          );
          return r.rows[0] as { outcome: string; enrollmentId: string | null };
        });
        if (out.outcome === "enrolled") {
          return reply.code(201).send({ enrollmentId: out.enrollmentId });
        }
        if (out.outcome === "unknown_course") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        if (out.outcome === "wallet_unavailable"
            || out.outcome === "insufficient_funds"
            || out.outcome === "invalid_amounts") {
          return reply.code(422).send({ error: out.outcome });
        }
        // illegal_state | self_enrollment | blocked | sold_out |
        // duplicate_enrollment
        return reply.code(409).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get("/v1/education/enrollments/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${ENROLLMENT_PROJECTION}
           FROM edu_enrollments
          WHERE learner = app_user()
             OR EXISTS (SELECT 1 FROM edu_courses ec
                         WHERE ec.course_id = edu_enrollments.course_id
                           AND ec.tutor = app_user())
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ enrollments: rows });
  });

  app.get(
    "/v1/education/enrollments/:enrollmentId",
    { schema: { params: uuidParam("enrollmentId") } },
    async (req, reply) => {
      const { enrollmentId } = req.params as { enrollmentId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${ENROLLMENT_PROJECTION}
             FROM edu_enrollments
            WHERE enrollment_id = $1`,
          [enrollmentId],
        );
        if (b.rows.length === 0) return null;
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM edu_log
            WHERE enrollment_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [enrollmentId],
        );
        return { enrollment: b.rows[0], log: e.rows };
      });
      // RLS-null answers 404 — enrollment existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_enrollment" });
      }
      return reply.send(out);
    },
  );

  // ------------------------------------------------------- AMD-EDU-03 ------
  app.post(
    "/v1/education/enrollments/:enrollmentId/start",
    {
      config: { rateLimit: EDUCATION_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("enrollmentId") },
    },
    async (req, reply) => {
      const { enrollmentId } = req.params as { enrollmentId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT start_enrollment($1) AS outcome`,
          [enrollmentId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "started") return reply.send({ state: "started" });
      if (outcome === "unknown_enrollment") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/education/enrollments/:enrollmentId/milestones/:milestone/confirm",
    {
      config: { rateLimit: EDUCATION_WRITE_RATE_LIMIT },
      schema: { params: milestoneParams },
    },
    async (req, reply) => {
      const { enrollmentId, milestone } = req.params as {
        enrollmentId: string;
        milestone: number;
      };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT confirm_enrollment_milestone($1, $2::smallint) AS outcome`,
            [enrollmentId, milestone],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "confirmed") return reply.send({ state: "confirmed" });
        if (outcome === "completed") return reply.send({ state: "completed" });
        if (outcome === "unknown_enrollment" || outcome === "unknown_escrow"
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

  // ------------------------------------------------------- AMD-EDU-04 ------
  app.post(
    "/v1/education/enrollments/:enrollmentId/dispute",
    {
      config: { rateLimit: EDUCATION_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("enrollmentId") },
    },
    async (req, reply) => {
      const { enrollmentId } = req.params as { enrollmentId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_enrollment($1) AS outcome`,
          [enrollmentId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_enrollment") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.get(
    "/v1/moderation/education/disputed",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT n.enrollment_id AS "enrollmentId",
                  n.course_id AS "courseId", n.learner,
                  n.agreed_minor AS "agreedMinor", n.milestones,
                  n.escrow_id AS "escrowId", n.state,
                  n.created_at AS "createdAt", n.started_at AS "startedAt",
                  n.disputed_at AS "disputedAt",
                  ec.tutor, ec.title, ec.category
             FROM edu_enrollments n
             JOIN edu_courses ec ON ec.course_id = n.course_id
            WHERE n.state = 'disputed'
            ORDER BY n.disputed_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ disputed: rows });
    },
  );

  app.post(
    "/v1/moderation/education/enrollments/:enrollmentId/resolve",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("enrollmentId") },
    },
    async (req, reply) => {
      const parsed = parseEnrollmentResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { enrollmentId } = req.params as { enrollmentId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT resolve_enrollment($1, $2) AS outcome`,
              [enrollmentId, parsed.decision],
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
        if (outcome === "unknown_enrollment") {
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
