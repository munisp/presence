/**
 * Member-to-member lending routes (SRS Addendum 001 — AMD-LND-01..06).
 *
 *   POST /v1/lending/requests                    — AMD-LND-01: post a loan
 *     request (principal, interest bps, term days). No value moves; the
 *     definer re-proves KYC + adult at use.
 *   GET  /v1/lending/requests/open               — open requests (the
 *     funding surface; RLS limits to state='open'), newest first.
 *   GET  /v1/lending/requests/mine               — the caller's own
 *     requests (as borrower), newest first.
 *   GET  /v1/lending/requests/:loanId            — one loan plus its
 *     repayments and the append-only event stream. RLS-null answers 404.
 *   POST /v1/lending/requests/:loanId/cancel     — the borrower withdraws
 *     an unfunded request. No value moves.
 *   POST /v1/lending/requests/:loanId/fund       — AMD-LND-02: atomic —
 *     the lender's hold is placed and released to the borrower in one
 *     definer.
 *   GET  /v1/lending/loans/mine                  — the caller's funded
 *     loans (either side), newest first.
 *   POST /v1/lending/loans/:loanId/repay         — AMD-LND-02: one shot,
 *     principal + interest; the borrower's wallet hold IS the repayment.
 *   POST /v1/lending/loans/:loanId/confirm       — the lender confirms a
 *     held repayment; the hold pays over and the loan is repaid.
 *   POST /v1/lending/loans/:loanId/forgive       — AMD-LND-04: the lender
 *     forgives an active or defaulted loan. No value moves.
 *   POST /v1/lending/repayments/:repaymentId/dispute — AMD-LND-03: the
 *     borrower disputes a held repayment. Always available — no
 *     settlement gate.
 *   GET  /v1/moderation/lending/disputed         — the dispute queue.
 *   POST /v1/moderation/lending/repayments/:repaymentId/resolve —
 *     AMD-LND-03: "refund" voids the hold back to the borrower (the loan
 *     stays active); "release" pays the lender and the loan is repaid.
 *     Audited.
 *
 * AMD-LND-05 (request expiry and the default clock) is a scheduled
 * definer, not a route: expire_stale_lending() runs on the same
 * housekeeping cadence as the estate, savings, service and swap
 * expirers.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly four
 * routes: fund, repay, confirm and resolve; the definers repeat every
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
  parseLendingResolutionBody,
  parseLoanRequestBody,
} from "../lending.js";

const LENDING_WRITE_RATE_LIMIT = {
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

const LOAN_PROJECTION = `loan_id AS "loanId", borrower, lender,
       principal_minor AS "principalMinor",
       interest_bps AS "interestBps", term_days AS "termDays", currency,
       state, created_at AS "createdAt", funded_at AS "fundedAt",
       due_at AS "dueAt", repaid_at AS "repaidAt",
       defaulted_at AS "defaultedAt", forgiven_at AS "forgivenAt",
       expired_at AS "expiredAt", cancelled_at AS "cancelledAt"`;

const REPAYMENT_PROJECTION = `repayment_id AS "repaymentId",
       loan_id AS "loanId", hold_id AS "holdId",
       amount_minor AS "amountMinor", state, created_at AS "createdAt",
       settled_at AS "settledAt", disputed_at AS "disputedAt"`;

const EVENT_PROJECTION = `event_id AS "eventId", actor,
       from_state AS "fromState", to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerLendingRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-LND-01 ------
  app.post(
    "/v1/lending/requests",
    { config: { rateLimit: LENDING_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseLoanRequestBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT outcome, loan_id AS "loanId"
             FROM create_loan_request($1, $2, $3)`,
          [parsed.principalMinor, parsed.interestBps, parsed.termDays],
        );
        return r.rows[0] as { outcome: string; loanId: string | null };
      });
      if (out.outcome === "created") {
        return reply.code(201).send({ loanId: out.loanId });
      }
      if (out.outcome === "forbidden" || out.outcome === "kyc_required"
          || out.outcome === "adult_required") {
        return reply.code(403).send({ error: out.outcome });
      }
      // invalid_principal | invalid_interest | invalid_term
      return reply.code(422).send({ error: out.outcome });
    },
  );

  app.get("/v1/lending/requests/open", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${LOAN_PROJECTION}
           FROM lending_loans
          WHERE state = 'open'
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ requests: rows });
  });

  app.get("/v1/lending/requests/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${LOAN_PROJECTION}
           FROM lending_loans
          WHERE borrower = app_user()
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ requests: rows });
  });

  app.get(
    "/v1/lending/requests/:loanId",
    { schema: { params: uuidParam("loanId") } },
    async (req, reply) => {
      const { loanId } = req.params as { loanId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${LOAN_PROJECTION}
             FROM lending_loans
            WHERE loan_id = $1`,
          [loanId],
        );
        if (b.rows.length === 0) return null;
        const p = await c.query(
          `SELECT ${REPAYMENT_PROJECTION}
             FROM lending_repayments
            WHERE loan_id = $1
            ORDER BY created_at ASC`,
          [loanId],
        );
        const e = await c.query(
          `SELECT ${EVENT_PROJECTION}
             FROM lending_events
            WHERE loan_id = $1
            ORDER BY at ASC, event_id ASC`,
          [loanId],
        );
        return { loan: b.rows[0], repayments: p.rows, events: e.rows };
      });
      // RLS-null answers 404 — loan existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_loan" });
      }
      return reply.send(out);
    },
  );

  app.post(
    "/v1/lending/requests/:loanId/cancel",
    {
      config: { rateLimit: LENDING_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("loanId") },
    },
    async (req, reply) => {
      const { loanId } = req.params as { loanId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT cancel_loan_request($1) AS outcome`,
          [loanId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "cancelled") return reply.send({ state: "cancelled" });
      if (outcome === "unknown_loan") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-LND-02 ------
  app.post(
    "/v1/lending/requests/:loanId/fund",
    {
      config: { rateLimit: LENDING_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("loanId") },
    },
    async (req, reply) => {
      const { loanId } = req.params as { loanId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT fund_loan($1) AS outcome`,
            [loanId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "funded") return reply.code(201).send({ state: "funded" });
        if (outcome === "unknown_loan") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden" || outcome === "kyc_required"
            || outcome === "adult_required") {
          return reply.code(403).send({ error: outcome });
        }
        if (outcome === "wallet_unavailable"
            || outcome === "insufficient_funds") {
          return reply.code(422).send({ error: outcome });
        }
        // illegal_state | self_funding | blocked
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get("/v1/lending/loans/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${LOAN_PROJECTION}
           FROM lending_loans
          WHERE lender = app_user()
             OR (borrower = app_user() AND state <> 'open')
          ORDER BY created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ loans: rows });
  });

  app.post(
    "/v1/lending/loans/:loanId/repay",
    {
      config: { rateLimit: LENDING_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("loanId") },
    },
    async (req, reply) => {
      const { loanId } = req.params as { loanId: string };
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, repayment_id AS "repaymentId"
               FROM repay_loan($1)`,
            [loanId],
          );
          return r.rows[0] as { outcome: string; repaymentId: string | null };
        });
        if (out.outcome === "held") {
          return reply.code(201).send({ repaymentId: out.repaymentId });
        }
        if (out.outcome === "unknown_loan") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        if (out.outcome === "wallet_unavailable"
            || out.outcome === "insufficient_funds") {
          return reply.code(422).send({ error: out.outcome });
        }
        // illegal_state | repayment_pending
        return reply.code(409).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.post(
    "/v1/lending/loans/:loanId/confirm",
    {
      config: { rateLimit: LENDING_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("loanId") },
    },
    async (req, reply) => {
      const { loanId } = req.params as { loanId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT confirm_repayment($1) AS outcome`,
            [loanId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "confirmed") return reply.send({ state: "confirmed" });
        if (outcome === "unknown_loan") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state | no_repayment
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-LND-04 ------
  app.post(
    "/v1/lending/loans/:loanId/forgive",
    {
      config: { rateLimit: LENDING_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("loanId") },
    },
    async (req, reply) => {
      const { loanId } = req.params as { loanId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT forgive_loan($1) AS outcome`,
          [loanId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "forgiven") return reply.send({ state: "forgiven" });
      if (outcome === "unknown_loan") return reply.code(404).send({ error: outcome });
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state | repayment_pending
      return reply.code(409).send({ error: outcome });
    },
  );

  // ------------------------------------------------------- AMD-LND-03 ------
  app.post(
    "/v1/lending/repayments/:repaymentId/dispute",
    {
      config: { rateLimit: LENDING_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("repaymentId") },
    },
    async (req, reply) => {
      const { repaymentId } = req.params as { repaymentId: string };
      const outcome = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT dispute_repayment($1) AS outcome`,
          [repaymentId],
        );
        return r.rows[0].outcome as string;
      });
      if (outcome === "disputed") return reply.send({ state: "disputed" });
      if (outcome === "unknown_repayment") {
        return reply.code(404).send({ error: outcome });
      }
      if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
      // illegal_state
      return reply.code(409).send({ error: outcome });
    },
  );

  app.get(
    "/v1/moderation/lending/disputed",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT r.repayment_id AS "repaymentId",
                  r.loan_id AS "loanId", r.hold_id AS "holdId",
                  r.amount_minor AS "amountMinor", r.state,
                  r.created_at AS "createdAt",
                  r.settled_at AS "settledAt",
                  r.disputed_at AS "disputedAt",
                  l.borrower, l.lender,
                  l.principal_minor AS "principalMinor",
                  l.interest_bps AS "interestBps", l.due_at AS "dueAt"
             FROM lending_repayments r
             JOIN lending_loans l ON l.loan_id = r.loan_id
            WHERE r.state = 'disputed'
            ORDER BY r.disputed_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ disputed: rows });
    },
  );

  app.post(
    "/v1/moderation/lending/repayments/:repaymentId/resolve",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("repaymentId") },
    },
    async (req, reply) => {
      const parsed = parseLendingResolutionBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      const { repaymentId } = req.params as { repaymentId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT resolve_loan_repayment($1, $2) AS outcome`,
              [repaymentId, parsed.decision],
            );
            return r.rows[0].outcome as string;
          },
          "app.moderator",
        );
        if (outcome === "resolved") return reply.send({ state: "resolved" });
        if (outcome === "invalid_decision") {
          return reply.code(400).send({ error: outcome });
        }
        if (outcome === "unknown_repayment") {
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
