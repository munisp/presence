/**
 * Member-to-member micro-cover routes (SRS Addendum 001 — AMD-INS-01..06).
 *
 *   POST /v1/insurance/requests                  — AMD-INS-01: post a cover
 *     request (cover amount, premium, category, term days). No value
 *     moves; the definer re-proves KYC + adult at use.
 *   GET  /v1/insurance/requests/open             — open requests (the
 *     underwriting surface; RLS limits to state='open'), newest first.
 *   GET  /v1/insurance/requests/mine             — the caller's own
 *     requests (as covered), newest first.
 *   GET  /v1/insurance/requests/:policyId        — one policy plus its
 *     claims and the append-only event stream. RLS-null answers 404.
 *   POST /v1/insurance/requests/:policyId/cancel — the covered withdraws
 *     an open request. No value moves.
 *   POST /v1/insurance/requests/:policyId/underwrite — AMD-INS-02: atomic
 *     two-sided escrow — the provider's stake hold (collateral) and the
 *     covered's premium hold are placed in one definer; if the premium
 *     hold fails the stake hold is voided before the outcome returns, so
 *     a policy is never half-underwritten.
 *   GET  /v1/insurance/policies/mine             — the caller's
 *     underwritten policies (either side), newest first.
 *   POST /v1/insurance/policies/:policyId/claims — AMD-INS-03: the covered
 *     files a claim (reason code, incident date). Always available — no
 *     settlement gate; a live claim pauses the term clock.
 *   POST /v1/insurance/claims/:claimId/accept    — AMD-INS-04: the provider
 *     pays the claim — stake hold pays to the covered, premium hold pays
 *     to the provider, the policy is paid_out.
 *   POST /v1/insurance/claims/:claimId/reject    — the provider declines;
 *     the covered may dispute or re-file.
 *   POST /v1/insurance/claims/:claimId/dispute   — the covered escalates a
 *     rejected claim. Always available — no settlement gate.
 *   GET  /v1/moderation/insurance/disputed       — the dispute queue.
 *   POST /v1/moderation/insurance/claims/:claimId/resolve — AMD-INS-04:
 *     "payout" pays the stake to the covered and the premium to the
 *     provider (claim paid, policy paid_out); "uphold" voids the stake
 *     back to the provider and pays the premium (claim upheld, policy
 *     settled). Audited.
 *
 * AMD-INS-05 (request expiry and the term clock) is a scheduled definer,
 * not a route: expire_stale_insurance() runs on the same housekeeping
 * cadence as the estate, savings, service, swap and lending expirers.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly three
 * routes: underwrite, accept and resolve; the definers repeat every
 * gate. No route ever names a raw wallet table. Platform moderation sees
 * the queues through wallet_reconciliation (AMD-ESC-02).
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
  parseClaimBody,
  parseCoverRequestBody,
  parseInsuranceResolutionBody,
} from "../insurance.js";

const INSURANCE_WRITE_RATE_LIMIT = {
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

const POLICY_PROJECTION = `policy_id AS "policyId", covered, provider,
       cover_amount_minor AS "coverAmountMinor",
       premium_minor AS "premiumMinor", category,
       term_days AS "termDays", currency, state,
       stake_hold_id AS "stakeHoldId",
       premium_hold_id AS "premiumHoldId",
       created_at AS "createdAt", underwritten_at AS "underwrittenAt",
       term_ends_at AS "termEndsAt", settled_at AS "settledAt",
       paid_out_at AS "paidOutAt", expired_at AS "expiredAt",
       cancelled_at AS "cancelledAt"`;

const CLAIM_PROJECTION = `claim_id AS "claimId", policy_id AS "policyId",
       reason_code AS "reasonCode", occurred_on AS "occurredOn", state,
       created_at AS "createdAt", decided_at AS "decidedAt",
       disputed_at AS "disputedAt", resolved_at AS "resolvedAt"`;

const EVENT_PROJECTION = `event_id AS "eventId", actor,
       from_state AS "fromState", to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerInsuranceRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-INS-01 ------
  app.post(
    "/v1/insurance/requests",
    { config: { rateLimit: INSURANCE_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseCoverRequestBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, policy_id AS "policyId"
             FROM create_cover_request($1, $2, $3, $4)`,
          [
            parsed.coverAmountMinor,
            parsed.premiumMinor,
            parsed.category,
            parsed.termDays,
          ],
        );
        return r.rows[0] as { outcome: string; policyId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ policyId: out.policyId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required"
          || out.outcome === "adult_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      // invalid_cover | invalid_premium | invalid_category | invalid_term
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/insurance/requests/open", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${POLICY_PROJECTION}
           FROM insurance_policies
          WHERE state = 'open'
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ requests: rows });
  });

  app.get("/v1/insurance/requests/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${POLICY_PROJECTION}
           FROM insurance_policies
          WHERE covered = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ requests: rows });
  });

  app.get(
    "/v1/insurance/requests/:policyId",
    { schema: { params: uuidParam("policyId") } },
    async (req, reply) => {
      const { policyId } = req.params as { policyId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${POLICY_PROJECTION}
             FROM insurance_policies
            WHERE policy_id = $1`,
          [policyId],
        );
        if (b.rows.length === 0) return null;
        const p = await c.query(
          `SELECT ${CLAIM_PROJECTION}
             FROM insurance_claims
            WHERE policy_id = $1
            ORDER BY created_at ASC`,
          [policyId],
        );
        const e = await c.query(
          `SELECT ${EVENT_PROJECTION}
             FROM insurance_events
            WHERE policy_id = $1
            ORDER BY at ASC, event_id ASC`,
          [policyId],
        );
        return { policy: b.rows[0], claims: p.rows, events: e.rows };
      });
      // RLS-null answers 404 — policy existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_policy" });
      }
      return reply.send(out);
    },
  );

  app.post(
    "/v1/insurance/requests/:policyId/cancel",
    {
      config: { rateLimit: INSURANCE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("policyId") },
    },
    async (req, reply) => {
      const { policyId } = req.params as { policyId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT cancel_cover_request($1) AS outcome`,
          [policyId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "cancelled") return reply.send({ state: "cancelled" });
      if (outcome === "unknown_policy") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-INS-02 ------
  app.post(
    "/v1/insurance/requests/:policyId/underwrite",
    {
      config: { rateLimit: INSURANCE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("policyId") },
    },
    async (req, reply) => {
      const { policyId } = req.params as { policyId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT underwrite_policy($1) AS outcome`,
            [policyId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "underwritten") {
          return reply.code(201).send({ state: "underwritten" });
        }
        if (outcome === "unknown_policy") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden" || outcome === "kyc_required"
            || outcome === "adult_required") {
          return reply.code(403).send({ error: outcome });
        }
        if (outcome === "wallet_unavailable"
            || outcome === "insufficient_funds") {
          return reply.code(422).send({ error: outcome });
        }
        // illegal_state | self_underwriting | blocked
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get("/v1/insurance/policies/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${POLICY_PROJECTION}
           FROM insurance_policies
          WHERE provider = app_user()
             OR (covered = app_user() AND state <> 'open')
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ policies: rows });
  });

  // ------------------------------------------------------- AMD-INS-03 ------
  app.post(
    "/v1/insurance/policies/:policyId/claims",
    {
      config: { rateLimit: INSURANCE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("policyId") },
    },
    async (req, reply) => {
      const parsed = parseClaimBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { policyId } = req.params as { policyId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, claim_id AS "claimId"
             FROM file_claim($1, $2, $3)`,
          [policyId, parsed.reasonCode, parsed.occurredOn],
        );
        return r.rows[0] as { outcome: string; claimId: string | null };
      });
      if (out.outcome === "filed") {
        return reply.code(201).send({ claimId: out.claimId });
      }
      if (out.outcome === "unknown_policy") {
        return reply.code(404).send({ error: out.outcome });
      }
      if (out.outcome === "forbidden") {
        return reply.code(403).send({ error: out.outcome });
      }
      if (out.outcome === "invalid_reason"
          || out.outcome === "invalid_incident_date"
          || out.outcome === "cover_ended") {
        return reply.code(422).send({ error: out.outcome });
      }
      // illegal_state | claim_pending
      return reply.code(409).send({ error: out.outcome });
    },
  );

  // ------------------------------------------------------- AMD-INS-04 ------
  app.post(
    "/v1/insurance/claims/:claimId/accept",
    {
      config: { rateLimit: INSURANCE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("claimId") },
    },
    async (req, reply) => {
      const { claimId } = req.params as { claimId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT accept_claim($1) AS outcome`,
            [claimId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "accepted") return reply.send({ state: "accepted" });
        if (outcome === "unknown_claim") return reply.code(404).send({ error: outcome });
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
    "/v1/insurance/claims/:claimId/reject",
    {
      config: { rateLimit: INSURANCE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("claimId") },
    },
    async (req, reply) => {
      const { claimId } = req.params as { claimId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT reject_claim($1) AS outcome`,
          [claimId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "rejected") return reply.send({ state: "rejected" });
      if (outcome === "unknown_claim") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.post(
    "/v1/insurance/claims/:claimId/dispute",
    {
      config: { rateLimit: INSURANCE_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("claimId") },
    },
    async (req, reply) => {
      const { claimId } = req.params as { claimId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_claim($1) AS outcome`,
          [claimId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_claim") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.get(
    "/v1/moderation/insurance/disputed",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT r.claim_id AS "claimId",
                  r.policy_id AS "policyId",
                  r.reason_code AS "reasonCode",
                  r.occurred_on AS "occurredOn", r.state,
                  r.created_at AS "createdAt",
                  r.decided_at AS "decidedAt",
                  r.disputed_at AS "disputedAt",
                  l.covered, l.provider,
                  l.cover_amount_minor AS "coverAmountMinor",
                  l.premium_minor AS "premiumMinor",
                  l.category, l.term_ends_at AS "termEndsAt"
             FROM insurance_claims r
             JOIN insurance_policies l ON l.policy_id = r.policy_id
            WHERE r.state = 'disputed'
            ORDER BY r.disputed_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ disputed: rows });
    },
  );

  app.post(
    "/v1/moderation/insurance/claims/:claimId/resolve",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("claimId") },
    },
    async (req, reply) => {
      const parsed = parseInsuranceResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { claimId } = req.params as { claimId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT resolve_insurance_claim($1, $2) AS outcome`,
              [claimId, parsed.decision],
            );
            return r.rows[0].outcome as string;
          },
          "app.moderator",
        );
        if (outcome === "resolved") return reply.send({ state: "resolved" });
        if (outcome === "invalid_decision") {
          return reply.code(400).send({ error: outcome });
        }
        if (outcome === "unknown_claim") {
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
