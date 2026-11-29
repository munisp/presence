/**
 * Health routes (SRS Addendum 001 — AMD-HEA-01..06).
 *
 *   POST /v1/health/providers                      — AMD-HEA-01: list as
 *     a clinician (headline, specialty, fee, slot minutes). No value
 *     moves; the definer re-proves KYC and age at use.
 *   GET  /v1/health/providers/active               — the directory
 *     (active listings; RLS limits to state='active'), newest first.
 *   GET  /v1/health/providers/mine                 — the caller's own
 *     listings (as clinician), newest first.
 *   GET  /v1/health/providers/:providerId          — one listing plus
 *     its appointments (party-scoped by RLS) and the append-only log.
 *     RLS-null answers 404.
 *   POST /v1/health/providers/:providerId/deactivate — AMD-HEA-01: the
 *     clinician stops taking bookings; live appointments run on. No
 *     value moves.
 *   POST /v1/health/providers/:providerId/appointments — AMD-HEA-02:
 *     book a slot — {slotStart} is the WHOLE request: the booking
 *     carries no free text of any kind (AMD-VXT-03). The FULL fee
 *     moves into an AMD-INN-03 single-milestone escrow in the same
 *     call (the escrow IS the appointment). One live booking per
 *     patient per provider (the partial unique).
 *   GET  /v1/health/appointments/mine              — the caller's own
 *     appointments (either role), newest first.
 *   GET  /v1/health/appointments/:appointmentId    — one appointment
 *     plus its log, party only (RLS-null answers 404).
 *   POST /v1/health/appointments/:appointmentId/confirm — AMD-HEA-03:
 *     the clinician accepts; confirming stops the ghost clock. No
 *     value moves.
 *   POST /v1/health/appointments/:appointmentId/decline — AMD-HEA-03:
 *     the clinician declines; the escrow walks active → disputed →
 *     refunded inside the call, so the money always comes home.
 *   POST /v1/health/appointments/:appointmentId/complete — AMD-HEA-03:
 *     the patient confirms the visit happened; the single release
 *     completes the escrow and the appointment together.
 *   POST /v1/health/appointments/:appointmentId/dispute — AMD-HEA-04:
 *     either party; the escrow freezes until moderation resolves.
 *     Always available — no settlement gate.
 *   GET  /v1/moderation/health/disputed            — the dispute queue.
 *   POST /v1/moderation/health/appointments/:appointmentId/resolve —
 *     AMD-HEA-04: "refund" cancels and returns the fee; "release"
 *     completes the appointment. The AMD-ESC-01 four-eyes gate applies
 *     unchanged above 1,000,000 minor of remaining value —
 *     approval_required answers 202. Audited.
 *
 * AMD-HEA-05 (the lifecycle clocks) is a scheduled definer, not a
 * route: expire_stale_appointments() runs on the same housekeeping
 * cadence as the education, service, swap, estate, savings, lending,
 * insurance, event and job expirers.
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
  parseAppointmentResolutionBody,
  parseBookAppointmentBody,
  parseCreateProviderBody,
} from "../health.js";

const HEALTH_WRITE_RATE_LIMIT = {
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

const PROVIDER_PROJECTION = `provider_id AS "providerId", clinician,
       headline, specialty, fee_minor AS "feeMinor",
       slot_minutes AS "slotMinutes", currency, state,
       created_at AS "createdAt", deactivated_at AS "deactivatedAt"`;

const APPOINTMENT_PROJECTION = `appointment_id AS "appointmentId",
       provider_id AS "providerId", patient,
       agreed_minor AS "agreedMinor", slot_start AS "slotStart",
       slot_minutes AS "slotMinutes", escrow_id AS "escrowId", state,
       created_at AS "createdAt", confirmed_at AS "confirmedAt",
       declined_at AS "declinedAt", disputed_at AS "disputedAt",
       completed_at AS "completedAt", cancelled_at AS "cancelledAt"`;

const LOG_PROJECTION = `entry_id AS "entryId", provider_id AS "providerId",
       appointment_id AS "appointmentId", actor, from_state AS "fromState",
       to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerHealthRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-HEA-01 ------
  app.post(
    "/v1/health/providers",
    { config: { rateLimit: HEALTH_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseCreateProviderBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, provider_id AS "providerId"
             FROM create_health_provider($1, $2, $3, $4::smallint)`,
          [
            parsed.headline,
            parsed.specialty,
            parsed.feeMinor,
            parsed.slotMinutes,
          ],
        );
        return r.rows[0] as { outcome: string; providerId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ providerId: out.providerId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required"
          || out.outcome === "adult_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      if (out.outcome === "duplicate_listing") {
        return reply.code(409).send({ error: out.outcome });
      }
      // invalid_headline | invalid_specialty | invalid_fee |
      // invalid_slot_minutes
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/health/providers/active", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${PROVIDER_PROJECTION}
           FROM health_providers
          WHERE state = 'active'
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ providers: rows });
  });

  app.get("/v1/health/providers/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${PROVIDER_PROJECTION}
           FROM health_providers
          WHERE clinician = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ providers: rows });
  });

  app.get(
    "/v1/health/providers/:providerId",
    { schema: { params: uuidParam("providerId") } },
    async (req, reply) => {
      const { providerId } = req.params as { providerId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${PROVIDER_PROJECTION}
             FROM health_providers
            WHERE provider_id = $1`,
          [providerId],
        );
        if (b.rows.length === 0) return null;
        const n = await c.query(
          `SELECT ${APPOINTMENT_PROJECTION}
             FROM health_appointments
            WHERE provider_id = $1
            ORDER BY created_at ASC`,
          [providerId],
        );
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM health_log
            WHERE provider_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [providerId],
        );
        return { provider: b.rows[0], appointments: n.rows, log: e.rows };
      });
      // RLS-null answers 404 — listing existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_provider" });
      }
      return reply.send(out);
    },
  );

  app.post(
    "/v1/health/providers/:providerId/deactivate",
    {
      config: { rateLimit: HEALTH_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("providerId") },
    },
    async (req, reply) => {
      const { providerId } = req.params as { providerId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT deactivate_health_provider($1) AS outcome`,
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

  // ------------------------------------------------------- AMD-HEA-02 ------
  app.post(
    "/v1/health/providers/:providerId/appointments",
    {
      config: { rateLimit: HEALTH_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("providerId") },
    },
    async (req, reply) => {
      const { providerId } = req.params as { providerId: string };
      const parsed = parseBookAppointmentBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, appointment_id AS "appointmentId"
               FROM book_appointment($1, $2::timestamptz)`,
            [providerId, parsed.slotStart],
          );
          return r.rows[0] as { outcome: string; appointmentId: string | null };
        });
        if (out.outcome === "booked") {
          return reply.code(201).send({ appointmentId: out.appointmentId });
        }
        if (out.outcome === "unknown_provider") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required"
            || out.outcome === "adult_required") {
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

  app.get("/v1/health/appointments/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${APPOINTMENT_PROJECTION}
           FROM health_appointments
          WHERE patient = app_user()
             OR EXISTS (SELECT 1 FROM health_providers p
                         WHERE p.provider_id = health_appointments.provider_id
                           AND p.clinician = app_user())
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ appointments: rows });
  });

  app.get(
    "/v1/health/appointments/:appointmentId",
    { schema: { params: uuidParam("appointmentId") } },
    async (req, reply) => {
      const { appointmentId } = req.params as { appointmentId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${APPOINTMENT_PROJECTION}
             FROM health_appointments
            WHERE appointment_id = $1`,
          [appointmentId],
        );
        if (b.rows.length === 0) return null;
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM health_log
            WHERE appointment_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [appointmentId],
        );
        return { appointment: b.rows[0], log: e.rows };
      });
      // RLS-null answers 404 — appointment existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_appointment" });
      }
      return reply.send(out);
    },
  );

  // ------------------------------------------------------- AMD-HEA-03 ------
  app.post(
    "/v1/health/appointments/:appointmentId/confirm",
    {
      config: { rateLimit: HEALTH_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("appointmentId") },
    },
    async (req, reply) => {
      const { appointmentId } = req.params as { appointmentId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT confirm_appointment($1) AS outcome`,
          [appointmentId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "confirmed") return reply.send({ state: "confirmed" });
      if (outcome === "unknown_appointment") {
        return reply.code(404).send({ error: outcome });
      }
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/health/appointments/:appointmentId/decline",
    {
      config: { rateLimit: HEALTH_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("appointmentId") },
    },
    async (req, reply) => {
      const { appointmentId } = req.params as { appointmentId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT decline_appointment($1) AS outcome`,
            [appointmentId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "declined") return reply.send({ state: "declined" });
        if (outcome === "unknown_appointment") {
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
    "/v1/health/appointments/:appointmentId/complete",
    {
      config: { rateLimit: HEALTH_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("appointmentId") },
    },
    async (req, reply) => {
      const { appointmentId } = req.params as { appointmentId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT complete_appointment($1) AS outcome`,
            [appointmentId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "completed") return reply.send({ state: "completed" });
        if (outcome === "unknown_appointment" || outcome === "unknown_escrow"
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

  // ------------------------------------------------------- AMD-HEA-04 ------
  app.post(
    "/v1/health/appointments/:appointmentId/dispute",
    {
      config: { rateLimit: HEALTH_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("appointmentId") },
    },
    async (req, reply) => {
      const { appointmentId } = req.params as { appointmentId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_appointment($1) AS outcome`,
          [appointmentId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_appointment") {
        return reply.code(404).send({ error: outcome });
      }
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.get(
    "/v1/moderation/health/disputed",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT a.appointment_id AS "appointmentId",
                  a.provider_id AS "providerId", a.patient,
                  a.agreed_minor AS "agreedMinor",
                  a.slot_start AS "slotStart",
                  a.slot_minutes AS "slotMinutes",
                  a.escrow_id AS "escrowId", a.state,
                  a.created_at AS "createdAt", a.confirmed_at AS "confirmedAt",
                  a.disputed_at AS "disputedAt",
                  p.clinician, p.headline, p.specialty
             FROM health_appointments a
             JOIN health_providers p ON p.provider_id = a.provider_id
            WHERE a.state = 'disputed'
            ORDER BY a.disputed_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ disputed: rows });
    },
  );

  app.post(
    "/v1/moderation/health/appointments/:appointmentId/resolve",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("appointmentId") },
    },
    async (req, reply) => {
      const parsed = parseAppointmentResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { appointmentId } = req.params as { appointmentId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT resolve_appointment($1, $2) AS outcome`,
              [appointmentId, parsed.decision],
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
        if (outcome === "unknown_appointment") {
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
