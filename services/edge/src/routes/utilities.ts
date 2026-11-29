/**
 * Bills-and-utilities routes (SRS Addendum 001 — AMD-BIL-01..06).
 *
 *   GET  /v1/utilities/billers                  — AMD-BIL-01: the
 *     active biller directory (RLS limits to active=true), category
 *     then slug order.
 *   GET  /v1/utilities/billers/:slug            — one biller, with its
 *     account-reference label and format so the client can pre-check.
 *     RLS-null answers 404.
 *   POST /v1/utilities/payments                 — AMD-BIL-02: pay a
 *     bill (billerSlug, accountRef, amountMinor) — the amount moves
 *     into an AMD-PAY-12 hold on the payer's own wallet.
 *   GET  /v1/utilities/payments/mine            — the caller's own
 *     payments, newest first.
 *   GET  /v1/utilities/payments/:paymentId      — one payment plus the
 *     append-only bill log. RLS-null answers 404.
 *   POST /v1/utilities/payments/:paymentId/cancel — AMD-BIL-04: the
 *     payer cancels while pending — the hold voids, nothing moved.
 *   GET  /v1/moderation/utilities/pending       — the settlement queue.
 *   POST /v1/moderation/utilities/settle        — AMD-BIL-03: run the
 *     settlement sweep — every pending payment confirms with its
 *     receipt or fails with a full refund, deterministically.
 *   POST /v1/moderation/utilities/payments/:paymentId/reverse —
 *     AMD-BIL-05: reverse a settled payment — the paired entries move
 *     the exact amount back biller wallet -> member. Audited.
 *
 * AMD-BIL-06 (the 24-hour settlement timeout) rides the sweep — a
 * pending payment the sweep cannot confirm inside 24 hours fails
 * 'settlement_timeout' with a full refund.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly four
 * routes: pay, cancel, settle and reverse; the definers repeat every
 * gate. No route ever names a raw wallet table. Platform moderation
 * sees the queues through wallet_reconciliation (AMD-ESC-02).
 */

import { FastifyInstance } from "fastify";
import {
  requireModerator,
  WalletRailUnavailable,
  withRls,
  withSettlement,
} from "../auth.js";
import { EdgeContext } from "../context.js";
import { parsePayBillBody } from "../utilities.js";

const BILL_WRITE_RATE_LIMIT = {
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

const slugParam = {
  type: "object",
  required: ["slug"],
  additionalProperties: false,
  properties: { slug: { type: "string", pattern: "^[a-z0-9-]{2,40}$" } },
} as const;

const BILLER_PROJECTION = `slug, label, category,
       account_label AS "accountLabel",
       account_pattern AS "accountPattern",
       min_minor AS "minMinor", max_minor AS "maxMinor"`;

const PAYMENT_PROJECTION = `p.payment_id AS "paymentId", p.payer,
       b.slug AS "billerSlug", b.label AS "billerLabel", b.category,
       p.account_ref AS "accountRef", p.amount_minor AS "amountMinor",
       p.currency, p.state, p.receipt_ref AS "receiptRef",
       p.receipt_token AS "receiptToken",
       p.failure_reason AS "failureReason",
       p.created_at AS "createdAt", p.settled_at AS "settledAt",
       p.failed_at AS "failedAt", p.cancelled_at AS "cancelledAt",
       p.reversed_at AS "reversedAt"`;

const LOG_PROJECTION = `entry_id AS "entryId", payment_id AS "paymentId",
       actor, from_state AS "fromState", to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerUtilitiesRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-BIL-01 ------
  app.get("/v1/utilities/billers", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${BILLER_PROJECTION}
           FROM billers
          ORDER BY category ASC, slug ASC`,
      );
      return r.rows;
    });
    return reply.send({ billers: rows });
  });

  app.get(
    "/v1/utilities/billers/:slug",
    { schema: { params: slugParam } },
    async (req, reply) => {
      const { slug } = req.params as { slug: string };
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${BILLER_PROJECTION}
             FROM billers
            WHERE slug = $1`,
          [slug],
        );
        return r.rows;
      });
      // RLS-null answers 404 — an inactive biller is never leaked.
      if (rows.length === 0) {
        return reply.code(404).send({ error: "unknown_biller" });
      }
      return reply.send({ biller: rows[0] });
    },
  );

  // ------------------------------------------------------- AMD-BIL-02 ------
  app.post(
    "/v1/utilities/payments",
    { config: { rateLimit: BILL_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parsePayBillBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, payment_id AS "paymentId"
               FROM pay_bill($1, $2, $3)`,
            [parsed.billerSlug, parsed.accountRef, parsed.amountMinor],
          );
          return r.rows[0] as { outcome: string; paymentId: string | null };
        });
        if (out.outcome === "pending") {
          return reply.code(201).send({ paymentId: out.paymentId });
        }
        if (out.outcome === "unknown_biller") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        // biller_inactive | invalid_account_ref | invalid_amount |
        // wallet_unavailable | insufficient_funds
        return reply.code(422).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get("/v1/utilities/payments/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${PAYMENT_PROJECTION}
           FROM bill_payments p
           JOIN billers b ON b.biller_id = p.biller_id
          WHERE p.payer = app_user()
          ORDER BY p.created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ payments: rows });
  });

  app.get(
    "/v1/utilities/payments/:paymentId",
    { schema: { params: uuidParam("paymentId") } },
    async (req, reply) => {
      const { paymentId } = req.params as { paymentId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${PAYMENT_PROJECTION}
             FROM bill_payments p
             JOIN billers b ON b.biller_id = p.biller_id
            WHERE p.payment_id = $1`,
          [paymentId],
        );
        if (b.rows.length === 0) return null;
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM bill_log
            WHERE payment_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [paymentId],
        );
        return { payment: b.rows[0], log: e.rows };
      });
      // RLS-null answers 404 — payment existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_payment" });
      }
      return reply.send(out);
    },
  );

  // ------------------------------------------------------- AMD-BIL-04 ------
  app.post(
    "/v1/utilities/payments/:paymentId/cancel",
    {
      config: { rateLimit: BILL_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("paymentId") },
    },
    async (req, reply) => {
      const { paymentId } = req.params as { paymentId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT cancel_bill_payment($1) AS outcome`,
            [paymentId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "cancelled") return reply.send({ state: "cancelled" });
        if (outcome === "unknown_payment") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-BIL-03 ------
  app.get(
    "/v1/moderation/utilities/pending",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${PAYMENT_PROJECTION}
             FROM bill_payments p
             JOIN billers b ON b.biller_id = p.biller_id
            WHERE p.state = 'pending'
            ORDER BY p.created_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ pending: rows });
    },
  );

  app.post(
    "/v1/moderation/utilities/settle",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      try {
        const moved = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(`SELECT settle_bill_payments() AS moved`);
          return r.rows[0].moved as number;
        });
        return reply.send({ moved });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-BIL-05 ------
  app.post(
    "/v1/moderation/utilities/payments/:paymentId/reverse",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("paymentId") },
    },
    async (req, reply) => {
      const { paymentId } = req.params as { paymentId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT reverse_bill_payment($1) AS outcome`,
              [paymentId],
            );
            return r.rows[0].outcome as string;
          },
          "app.moderator",
        );
        if (outcome === "reversed") return reply.send({ state: "reversed" });
        if (outcome === "unknown_payment") return reply.code(404).send({ error: outcome });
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
