/**
 * Investments routes (SRS Addendum 001 — AMD-INV-01..06).
 *
 *   GET  /v1/investments/products                — AMD-INV-01: the
 *     active product catalogue (RLS limits to active=true), category
 *     then slug order.
 *   GET  /v1/investments/products/:slug          — one product, with
 *     its declared risk, term, yield and bounds so the client can
 *     pre-check. RLS-null answers 404.
 *   POST /v1/investments/positions               — AMD-INV-03:
 *     subscribe (productSlug, amountMinor) — the amount moves into an
 *     AMD-PAY-12 hold on the investor's own wallet; KYC, age and the
 *     explicit opt-in are re-proved.
 *   GET  /v1/investments/positions/mine          — the caller's own
 *     positions, newest first.
 *   GET  /v1/investments/positions/:positionId   — one position plus
 *     the append-only investment log. RLS-null answers 404.
 *   POST /v1/investments/positions/:positionId/cancel — AMD-INV-05:
 *     the investor cancels while held — the hold voids, nothing moved.
 *   GET  /v1/moderation/investments/pending      — the confirmation
 *     queue (held positions, oldest first).
 *   POST /v1/moderation/investments/settle       — AMD-INV-04: run the
 *     settlement sweep — the held queue confirms or fails, the
 *     maturity queue pays what the product wallets cover,
 *     deterministically.
 *   POST /v1/moderation/investments/positions/:positionId/reverse —
 *     AMD-INV-05: reverse a paid position — the paired entries move
 *     the exact payout back member -> product wallet. Audited.
 *
 * AMD-INV-06 (the 24-hour confirmation timeout) rides the sweep — a
 * held position the sweep cannot confirm inside 24 hours fails
 * 'confirmation_timeout' with a full refund.
 *
 * Every POST is rate-limited (AMD-OPS-03). Value moves only inside
 * withSettlement behind the WALLET_RAIL kill switch — exactly four
 * routes: subscribe, cancel, settle and reverse; the definers repeat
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
import { parseSubscribeBody } from "../investments.js";

const INVEST_WRITE_RATE_LIMIT = {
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

const PRODUCT_PROJECTION = `slug, label, category, risk,
       term_days AS "termDays", yield_bps AS "yieldBps",
       min_minor AS "minMinor", max_minor AS "maxMinor"`;

const POSITION_PROJECTION = `p.position_id AS "positionId", p.investor,
       pr.slug AS "productSlug", pr.label AS "productLabel",
       pr.category, pr.risk,
       pr.term_days AS "termDays", pr.yield_bps AS "yieldBps",
       p.amount_minor AS "amountMinor",
       p.payout_minor AS "payoutMinor",
       p.currency, p.state, p.receipt_ref AS "receiptRef",
       p.failure_reason AS "failureReason",
       p.created_at AS "createdAt", p.active_at AS "activeAt",
       p.maturity_at AS "maturityAt", p.paid_at AS "paidAt",
       p.failed_at AS "failedAt", p.cancelled_at AS "cancelledAt",
       p.reversed_at AS "reversedAt"`;

const LOG_PROJECTION = `entry_id AS "entryId", position_id AS "positionId",
       actor, from_state AS "fromState", to_state AS "toState", at`;

function railUnavailable(reply: { code: (n: number) => { send: (b: unknown) => unknown } }) {
  return reply.code(503).send({ error: "wallet rail disabled (AMD-PAY-15)" });
}

export function registerInvestmentsRoutes(app: FastifyInstance, ctx: EdgeContext): void {
  // ------------------------------------------------------- AMD-INV-01 ------
  app.get("/v1/investments/products", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${PRODUCT_PROJECTION}
           FROM investment_products
          ORDER BY category ASC, slug ASC`,
      );
      return r.rows;
    });
    return reply.send({ products: rows });
  });

  app.get(
    "/v1/investments/products/:slug",
    { schema: { params: slugParam } },
    async (req, reply) => {
      const { slug } = req.params as { slug: string };
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${PRODUCT_PROJECTION}
             FROM investment_products
            WHERE slug = $1`,
          [slug],
        );
        return r.rows;
      });
      // RLS-null answers 404 — an inactive product is never leaked.
      if (rows.length === 0) {
        return reply.code(404).send({ error: "unknown_product" });
      }
      return reply.send({ product: rows[0] });
    },
  );

  // ------------------------------------------------------- AMD-INV-03 ------
  app.post(
    "/v1/investments/positions",
    { config: { rateLimit: INVEST_WRITE_RATE_LIMIT } },
    async (req, reply) => {
      const parsed = parseSubscribeBody(req.body);
      if (!parsed) return reply.code(400).send({ error: "invalid body" });
      try {
        const out = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT outcome, position_id AS "positionId"
               FROM subscribe_investment($1, $2)`,
            [parsed.productSlug, parsed.amountMinor],
          );
          return r.rows[0] as { outcome: string; positionId: string | null };
        });
        if (out.outcome === "held") {
          return reply.code(201).send({ positionId: out.positionId });
        }
        if (out.outcome === "unknown_product") {
          return reply.code(404).send({ error: out.outcome });
        }
        if (out.outcome === "forbidden" || out.outcome === "kyc_required"
            || out.outcome === "adult_required"
            || out.outcome === "opt_in_required") {
          return reply.code(403).send({ error: out.outcome });
        }
        // product_inactive | invalid_amount | wallet_unavailable |
        // insufficient_funds
        return reply.code(422).send({ error: out.outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  app.get("/v1/investments/positions/mine", async (req, reply) => {
    const rows = await withRls(ctx.pg, req.userId, async (c) => {
      const r = await c.query(
        `SELECT ${POSITION_PROJECTION}
           FROM investment_positions p
           JOIN investment_products pr ON pr.product_id = p.product_id
          WHERE p.investor = app_user()
          ORDER BY p.created_at DESC`,
      );
      return r.rows;
    });
    return reply.send({ positions: rows });
  });

  app.get(
    "/v1/investments/positions/:positionId",
    { schema: { params: uuidParam("positionId") } },
    async (req, reply) => {
      const { positionId } = req.params as { positionId: string };
      const out = await withRls(ctx.pg, req.userId, async (c) => {
        const b = await c.query(
          `SELECT ${POSITION_PROJECTION}
             FROM investment_positions p
             JOIN investment_products pr ON pr.product_id = p.product_id
            WHERE p.position_id = $1`,
          [positionId],
        );
        if (b.rows.length === 0) return null;
        const e = await c.query(
          `SELECT ${LOG_PROJECTION}
             FROM investment_log
            WHERE position_id = $1
            ORDER BY at ASC, entry_id ASC`,
          [positionId],
        );
        return { position: b.rows[0], log: e.rows };
      });
      // RLS-null answers 404 — position existence is never leaked.
      if (out === null) {
        return reply.code(404).send({ error: "unknown_position" });
      }
      return reply.send(out);
    },
  );

  // ------------------------------------------------------- AMD-INV-05 ------
  app.post(
    "/v1/investments/positions/:positionId/cancel",
    {
      config: { rateLimit: INVEST_WRITE_RATE_LIMIT },
      schema: { params: uuidParam("positionId") },
    },
    async (req, reply) => {
      const { positionId } = req.params as { positionId: string };
      try {
        const outcome = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(
            `SELECT cancel_investment($1) AS outcome`,
            [positionId],
          );
          return r.rows[0].outcome as string;
        });
        if (outcome === "cancelled") return reply.send({ state: "cancelled" });
        if (outcome === "unknown_position") return reply.code(404).send({ error: outcome });
        if (outcome === "forbidden") return reply.code(403).send({ error: outcome });
        // illegal_state
        return reply.code(409).send({ error: outcome });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-INV-04 ------
  app.get(
    "/v1/moderation/investments/pending",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      const rows = await withRls(ctx.pg, req.userId, async (c) => {
        const r = await c.query(
          `SELECT ${POSITION_PROJECTION}
             FROM investment_positions p
             JOIN investment_products pr ON pr.product_id = p.product_id
            WHERE p.state = 'held'
            ORDER BY p.created_at ASC`,
        );
        return r.rows;
      });
      return reply.send({ pending: rows });
    },
  );

  app.post(
    "/v1/moderation/investments/settle",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
    },
    async (req, reply) => {
      try {
        const moved = await withSettlement(ctx.pg, req.userId, async (c) => {
          const r = await c.query(`SELECT settle_investments() AS moved`);
          return r.rows[0].moved as number;
        });
        return reply.send({ moved });
      } catch (err) {
        if (err instanceof WalletRailUnavailable) return railUnavailable(reply);
        throw err;
      }
    },
  );

  // ------------------------------------------------------- AMD-INV-05 ------
  app.post(
    "/v1/moderation/investments/positions/:positionId/reverse",
    {
      preHandler: requireModerator,
      config: { rateLimit: MODERATION_RATE_LIMIT },
      schema: { params: uuidParam("positionId") },
    },
    async (req, reply) => {
      const { positionId } = req.params as { positionId: string };
      try {
        const outcome = await withSettlement(
          ctx.pg,
          req.userId,
          async (c) => {
            const r = await c.query(
              `SELECT reverse_investment($1) AS outcome`,
              [positionId],
            );
            return r.rows[0].outcome as string;
          },
          "app.moderator",
        );
        if (outcome === "reversed") return reply.send({ state: "reversed" });
        if (outcome === "unknown_position") return reply.code(404).send({ error: outcome });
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
