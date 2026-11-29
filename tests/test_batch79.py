"""Batch 79 invariants — investments, the investments vertical
(SRS Addendum 001, AMD-INV-01..06):

  AMD-INV-01  the product catalogue: investment_products pins the
              platform-managed catalogue — slug (^[a-z0-9-]{2,40}$),
              label, category (money-market, fixed-income, agri,
              real-estate), declared risk (low, moderate, high), term
              (30..365 days), the DECLARED per-term yield (1..2000
              bps — never guaranteed), per-product amount bounds
              (never above 10,000,000 minor NGN) and the product's own
              settlement wallet (a new wallet kind 'product', owner
              NULL — invisible to application reads, the AMD-PAY-13
              fee-wallet discipline) with pinned ids. Append-only — a
              product is deactivated, never deleted; every term but
              the active flag immutable. Four starter products seeded.
  AMD-INV-02  the position: investment_positions pins the investor,
              the product, the amount (inside the product's bounds)
              and a unique hold_id back-reference. NO free text
              anywhere. The payout pins at activation, never
              recomputes. The state machine held ->
              active|failed|cancelled, active -> paid and paid ->
              reversed, DB-enforced, stamps required.
  AMD-INV-03  the subscription: subscribe_investment is
              settlement-gated and re-proves KYC, age AND the
              default-OFF opt-in at use (investments is the first
              default-OFF vertical) — refusing opt_in_required before
              unknown_product, product_inactive, invalid_amount and
              wallet_unavailable, propagating the raw hold outcomes.
  AMD-INV-04  the settlement sweep: settle_investments RAISES without
              the settlement gate and walks two queues
              deterministically — the held queue (confirmation_timeout
              24 h before product_inactive; everything else activates
              through the ungranted _inv_activate_held with payout and
              maturity pinned) and the maturity queue (pays through
              the ungranted _inv_pay_matured with an INV- receipt; a
              position the product wallet cannot cover STAYS ACTIVE —
              no partial payouts).
  AMD-INV-05  cancellation and reversal: cancel_investment is
              investor-plus-settlement, held only (no early exit);
              reverse_investment is moderator-plus-settlement, paid
              only — the exact payout moves back member -> product
              wallet, raising when the balance no longer covers it.
  AMD-INV-06  the clock and the record: 24 h confirmation_timeout;
              investment_log append-only; active products
              discoverable, positions and log investor-or-moderator;
              the DSAR export gains the 'investments' key and
              reconciliation gains pendingInvestments,
              oldestPendingInvestmentSeconds, stuckInvestments,
              maturedUnpaidPositions and oldestMaturedUnpaidSeconds.

The 306-requirement ledger stays untouched; amendments carry AMD-
identifiers in docs/spec/srs-addendum-001.md.
"""

from __future__ import annotations

import re
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
EDGE = ROOT / "services/edge"

ADDENDUM = (ROOT / "docs/spec/srs-addendum-001.md").read_text()
MIGRATION = (ROOT / "db/migrations/0049_investments.sql").read_text()
EDGE_INVESTMENTS = (EDGE / "src/investments.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/investments.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/investments.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/investments.md").read_text()

PUBLIC_DEFINERS = (
    "subscribe_investment", "cancel_investment", "settle_investments",
    "reverse_investment",
)

INV_TABLES = (
    "investment_products", "investment_positions", "investment_log",
)


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 79 — Investments" in ADDENDUM
    for i in range(1, 7):
        assert f"AMD-INV-0{i}" in ADDENDUM
    assert "AMD-INV-01..06 added alongside batch 79" in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    assert "10,000,000" in ADDENDUM and "10000000" in MIGRATION
    assert "24" in ADDENDUM and "interval '24 hours'" in MIGRATION
    # Four seeded products with pinned wallet and product ids (each
    # wallet id appears twice: the wallets INSERT and the products FK).
    assert "Four starter products" in ADDENDUM
    assert len(re.findall(r"00000000-0000-0000-0000-00000000c10[1-4]",
                          MIGRATION)) == 8
    assert len(re.findall(r"00000000-0000-0000-0000-00000000c11[1-4]",
                          MIGRATION)) == 4
    # No free text, default-OFF, no early exit, declared yields.
    assert "no free text" in ADDENDUM.lower()
    assert "default-off" in ADDENDUM.lower()
    assert "no early exit" in ADDENDUM.lower()
    assert "never guaranteed" in ADDENDUM.lower()


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in INV_TABLES:
        assert f"CREATE TABLE {table} (" in MIGRATION
        assert re.search(rf"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY",
                         MIGRATION)


def test_product_and_position_contract():
    # The wallet kind grows to admit product settlement accounts.
    assert "ALTER TABLE wallets DROP CONSTRAINT wallets_kind_check" \
        in MIGRATION
    assert "CHECK (kind IN ('user', 'platform', 'biller', 'product'))" \
        in MIGRATION
    # The product row.
    assert "CHECK (slug ~ '^[a-z0-9-]{2,40}$')" in MIGRATION
    assert re.search(r"CHECK \(category IN \('money-market', 'fixed-income',"
                     r"\s*'agri', 'real-estate'\)\)", MIGRATION)
    assert "CHECK (risk IN ('low', 'moderate', 'high'))" in MIGRATION
    assert "CHECK (term_days BETWEEN 30 AND 365)" in MIGRATION
    assert "CHECK (yield_bps BETWEEN 1 AND 2000)" in MIGRATION
    assert "wallet_id       uuid NOT NULL UNIQUE REFERENCES wallets" \
        in MIGRATION
    # The position row.
    assert "CHECK (amount_minor BETWEEN 1 AND 10000000)" in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(r"CHECK \(state IN \('held', 'active', 'paid', 'failed',"
                     r"\s*'cancelled', 'reversed'\)\)", MIGRATION)
    assert re.search(r"CHECK \(failure_reason IN \('product_inactive',"
                     r"\s*'confirmation_timeout'\)\)", MIGRATION)
    assert "hold_id        uuid UNIQUE REFERENCES wallet_holds" in MIGRATION
    # The seeded catalogue.
    for slug in ("mmf-naira", "treasury-note", "agri-cycle",
                 "estate-yield"):
        assert f"'{slug}'" in MIGRATION


def test_transition_tables_are_guarded():
    body = _fn_body(MIGRATION, "investment_positions_guard")
    assert "investment_positions is append-only (AMD-INV-02)" in body
    assert "investment position terms are immutable (AMD-INV-02)" in body
    assert re.search(r"OLD\.state = 'held'\s*\n\s*AND NEW\.state IN "
                     r"\('active', 'failed', 'cancelled'\)", body)
    assert "OLD.state = 'active' AND NEW.state = 'paid'" in body
    assert "OLD.state = 'paid' AND NEW.state = 'reversed'" in body
    assert "active position requires active_at, maturity_at and " \
        "payout_minor" in body
    assert "paid position requires paid_at and receipt_ref" in body
    assert "failed position requires failed_at and failure_reason" in body
    assert "cancelled position requires cancelled_at" in body
    assert "reversed position requires reversed_at" in body
    # Products: append-only, every term but active immutable.
    bbody = _fn_body(MIGRATION, "investment_products_guard")
    assert "investment_products is append-only" in bbody
    assert "product terms are immutable (AMD-INV-01)" in bbody
    assert "NEW.active" not in bbody.split("immutable")[1].split(
        "RETURN NEW")[0]


def test_investment_log_is_append_only():
    body = _fn_body(MIGRATION, "investment_log_guard")
    assert "investment_log is append-only (AMD-INV-06)" in body
    assert "entry_id    bigint GENERATED ALWAYS AS IDENTITY" in MIGRATION


def test_read_rls_policies():
    assert re.search(r"CREATE POLICY investment_products_read ON "
                     r"investment_products\s*\n\s*"
                     r"FOR SELECT USING \(active OR app_moderator\(\)\)",
                     MIGRATION)
    assert re.search(r"CREATE POLICY investment_positions_read ON "
                     r"investment_positions"
                     r"\s*\n\s*FOR SELECT USING \(investor = app_user\(\) OR "
                     r"app_moderator\(\)\)", MIGRATION)
    assert re.search(r"CREATE POLICY investment_log_read ON investment_log"
                     r"\s*\n\s*FOR SELECT USING \(app_moderator\(\) OR "
                     r"EXISTS", MIGRATION)
    # No write policies anywhere — definer-only writes.
    for m in re.finditer(r"CREATE POLICY (\w+) ON (investment_products"
                         r"|investment_positions|investment_log)([^;]*);",
                         MIGRATION):
        assert "FOR SELECT" in m.group(3), m.group(1)


def test_subscribe_reproves_kyc_adult_and_opt_in():
    body = _fn_body(MIGRATION, "subscribe_investment")
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in body
    assert "kyc_state = 'verified'" in body
    # The adult gate (the AMD-LND idiom) lands BEFORE the opt-in check.
    assert "u.birth_year <= extract(year FROM now())::int - 18" in body
    adult = body.index("'adult_required'")
    optin = body.index("'opt_in_required'")
    kyc = body.index("'kyc_required'")
    assert kyc < adult < optin
    # The default-OFF opt-in is re-proved at use through the resolver.
    assert "vertical_enabled('investments')" in body
    for outcome in ("unknown_product", "product_inactive",
                    "invalid_amount", "wallet_unavailable"):
        assert f"'{outcome}'" in body, outcome
    # The hold lands on the INVESTOR's own user wallet in the same call.
    assert "WHERE w.owner = v_user AND w.kind = 'user'" in body
    assert "place_wallet_hold(v_wallet, p_amount_minor, NULL)" in body
    assert "VALUES (v_id, v_user, NULL, 'held')" in body


def test_settle_sweep_is_gated_and_deterministic():
    body = _fn_body(MIGRATION, "settle_investments")
    assert "RAISE EXCEPTION 'settlement gate required (AMD-INV-04)'" \
        in body
    # The failure ladder: the timeout, then the inactive product.
    timeout = body.index("v_reason := 'confirmation_timeout'")
    inactive = body.index("v_reason := 'product_inactive'")
    assert timeout < inactive
    assert "interval '24 hours'" in body
    assert body.count("FOR UPDATE OF pos") == 2
    # The payout pins at activation: principal + declared yield floored.
    assert "payout_minor = p.amount_minor" in body
    assert "(p.amount_minor * p.yield_bps) / 10000" in body
    assert "maturity_at = now()" in body
    # The receipt.
    assert "'INV-' || upper(substr(md5(p.position_id::text)" in body
    # The internals are ungranted and post paired entries.
    internal = _fn_body(MIGRATION, "_inv_activate_held")
    assert "'transfer_out'" in internal and "'transfer_in'" in internal
    assert "void_wallet_hold(p_hold)" in internal
    payer = _fn_body(MIGRATION, "_inv_pay_matured")
    assert "IF v_balance < v_pos.payout_minor THEN" in payer
    assert "RETURN false" in payer
    grants = MIGRATION[MIGRATION.index("-- " + "-" * 60 + " grants"):]
    assert "_inv_activate_held" not in grants
    assert "_inv_pay_matured" not in grants


def test_cancel_is_investor_only_and_held_only():
    body = _fn_body(MIGRATION, "cancel_investment")
    assert "v_p.investor <> v_user" in body
    assert "v_p.state <> 'held'" in body
    assert "void_wallet_hold(v_p.hold_id)" in body
    assert "'cancelled'" in body and "'illegal_state'" in body
    # Cancelling releases a reservation — settlement-gated.
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in body


def test_reverse_is_moderated_and_exact():
    body = _fn_body(MIGRATION, "reverse_investment")
    assert "app_moderator()" in body
    assert "v_p.state <> 'paid'" in body
    # The exact payout moves back member -> product wallet.
    assert "v_investor_wallet, 'transfer_out', v_p.payout_minor" in body
    assert "v_product_wallet, 'transfer_in', v_p.payout_minor" in body
    assert "reversal exceeds the investor balance (AMD-INV-05)" in body
    assert "'reversed'" in body and "'illegal_state'" in body


def test_dsar_export_and_reconciliation_carry_investments():
    body = _fn_body(MIGRATION, "dsar_export")
    assert "'investments', COALESCE" in body
    assert body.index("'utilities', COALESCE") < body.index(
        "'investments', COALESCE") < body.index("'onboardingApplications'")
    for key in ("positionId", "productSlug", "category", "risk",
                "amountMinor", "payoutMinor", "receiptRef",
                "failureReason", "activeAt", "maturityAt", "paidAt",
                "reversedAt"):
        assert f"'{key}'" in body, key
    for earlier in ("savings", "estates", "lending", "insurance",
                    "events", "jobs", "utilities", "whatsapp"):
        assert f"'{earlier}'" in body, earlier
    recon = _fn_body(MIGRATION, "wallet_reconciliation")
    for key in ("pendingInvestments", "oldestPendingInvestmentSeconds",
                "stuckInvestments", "maturedUnpaidPositions",
                "oldestMaturedUnpaidSeconds"):
        assert f"'{key}'" in recon, key
    assert recon.index("'stuckBillPayments'") < recon.index(
        "'pendingInvestments'")
    for earlier in ("openJobDisputes", "stuckJobEngagements",
                    "pendingBillPayments", "stuckBillPayments"):
        assert f"'{earlier}'" in recon, earlier


def test_grants():
    assert re.search(r"GRANT SELECT ON investment_products, "
                     r"investment_positions,\s+investment_log\s+"
                     r"TO presence_app", MIGRATION)
    for name, sig in (
            ("subscribe_investment", "text, bigint"),
            ("cancel_investment", "uuid"),
            ("settle_investments", ""),
            ("reverse_investment", "uuid")):
        assert re.search(
            rf"GRANT EXECUTE ON FUNCTION {name}\({sig}\) TO presence_app",
            MIGRATION,
        ), name


def test_no_banned_vocabulary():
    # FR-17: the word "intent" never appears in SQL.
    assert "intent" not in MIGRATION.lower()
    # SEC-17: no government-identifier vocabulary in the migration.
    assert not re.search(r"passport|\bnin\b|\bbvn\b", MIGRATION.lower())
    # INV: the migration never promises a return — no guarantee language.
    assert "guarantee" not in MIGRATION.lower() or \
        "never guaranteed" in MIGRATION.lower()


# -------------------------------------------------------------------- edge ---

def test_edge_constants_mirror_the_migration():
    assert "INVEST_MAX_AMOUNT_MINOR = 10_000_000" in EDGE_INVESTMENTS
    assert "INVEST_CONFIRMATION_TIMEOUT_HOURS = 24" in EDGE_INVESTMENTS
    assert 'INVEST_CURRENCY = "NGN"' in EDGE_INVESTMENTS
    assert '"held", "active", "paid", "failed", "cancelled", "reversed"' \
        in EDGE_INVESTMENTS
    assert '"money-market", "fixed-income", "agri", "real-estate"' \
        in EDGE_INVESTMENTS
    assert '"low", "moderate", "high"' in EDGE_INVESTMENTS
    assert '"product_inactive", "confirmation_timeout"' in EDGE_INVESTMENTS


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/investments/products"',
        '"/v1/investments/products/:slug"',
        '"/v1/investments/positions"',
        '"/v1/investments/positions/mine"',
        '"/v1/investments/positions/:positionId"',
        '"/v1/investments/positions/:positionId/cancel"',
        '"/v1/moderation/investments/pending"',
        '"/v1/moderation/investments/settle"',
        '"/v1/moderation/investments/positions/:positionId/reverse"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — the four value-touching
    # routes (subscribe, cancel, settle, reverse); the catalogue and
    # the reads ride withRls.
    assert EDGE_ROUTES.count("withSettlement(") == 4
    # The moderation reverse runs under the moderator GUC.
    assert '"app.moderator"' in EDGE_ROUTES
    assert EDGE_ROUTES.count("preHandler: requireModerator") == 3
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the investments vertical.
    assert 'import { registerInvestmentsRoutes } from "./routes/investments.js"' \
        in EDGE_APP
    assert "registerInvestmentsRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/investments(\\/|$)/, "investments"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key count — a smuggled field refuses the body (FR-96/SEC-37).
    assert "keys.length !== 2" in EDGE_INVESTMENTS
    # The parser pins the ceiling and the slug format.
    assert "INVEST_MAX_AMOUNT_MINOR" in EDGE_INVESTMENTS
    assert "/^[a-z0-9-]{2,40}$/.test(productSlug)" in EDGE_INVESTMENTS
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b",
                         EDGE_INVESTMENTS.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_investments_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; batch
    # 79 lands the eighth feature surface — the mirrors must not move.
    assert '{"/v1/investments", VerticalInvestments}' in GO
    assert '("/v1/investments", Vertical::Investments)' in RUST
    assert '("/v1/investments", "investments")' in PYREF


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "INVEST_MAX_AMOUNT_MINOR = 10_000_000" in CLIENT
    assert "INVEST_CONFIRMATION_TIMEOUT_HOURS = 24" in CLIENT
    assert '["held", "active"],' in CLIENT
    assert '["active", "paid"],' in CLIENT
    assert '["paid", "reversed"],' in CLIENT
    # Fail-closed wire parsers with exact key counts.
    for count in ("8", "21", "6"):
        assert f"keys.length !== {count}" in CLIENT
    # The payout projection mirrors the migration's integer arithmetic.
    assert "Math.floor((amountMinor * yieldBps) / 10_000)" in CLIENT
    # Formatting, labels and the cancel rule.
    assert "investPositionBadge" in CLIENT
    assert "canCancelInvestment" in CLIENT
    # The copy registry carries the investments keys.
    for key in ("ui.investments.title", "ui.investments.subscribe",
                "ui.investments.opt-in-required",
                "ui.investments.state.held", "ui.investments.state.paid",
                "ui.investments.failure.confirmation_timeout",
                "ui.investments.category.money-market",
                "ui.investments.risk.low",
                "ui.investments.declared-yield"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/investments/products",
        "/v1/investments/products/{slug}",
        "/v1/investments/positions",
        "/v1/investments/positions/mine",
        "/v1/investments/positions/{positionId}",
        "/v1/investments/positions/{positionId}/cancel",
        "/v1/moderation/investments/pending",
        "/v1/moderation/investments/settle",
        "/v1/moderation/investments/positions/{positionId}/reverse",
    ):
        assert path in paths, path
    # Four POSTs: subscribe, cancel, settle, reverse. Five GETs: the
    # catalogue, one product, mine, one position, the moderation queue.
    inv_paths = [p for p in paths
                 if p.startswith(("/v1/investments",
                                  "/v1/moderation/investments"))]
    assert len(inv_paths) == 9
    posts = sum(1 for p in inv_paths if "post" in paths[p])
    assert posts == 4
    gets = sum(1 for p in inv_paths if "get" in paths[p])
    assert gets == 5
    # The subscribe schema is closed and pins the bounds.
    schema = paths["/v1/investments/positions"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {"productSlug", "amountMinor"}
    assert schema["properties"]["amountMinor"]["minimum"] == 1
    assert schema["properties"]["amountMinor"]["maximum"] == 10000000
    assert schema["properties"]["productSlug"]["pattern"] == \
        "^[a-z0-9-]{2,40}$"


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components window
    # grew to 29 with batch 70, then by exactly the seven batch-72 savings
    # POSTs, the nineteen batch-73 estates POSTs, the eight batch-74
    # lending POSTs, the eight batch-75 insurance POSTs, the seven
    # batch-76 events POSTs, the seven batch-77 jobs POSTs, the four
    # batch-78 utilities POSTs and the four batch-79 investments POSTs
    # (36 -> 55 -> 63 -> 71 -> 78 -> 85 -> 89 -> 93).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 108


def test_every_investments_openapi_post_declares_idempotency():
    # The investments block lands between the batch-78 utilities block
    # and the batch-80 education block; the window ends at the first
    # education path (batch 80 pins the education POSTs separately).
    start = OPENAPI.index("  /v1/investments/products:")
    section = OPENAPI[start:OPENAPI.index("  /v1/education/courses:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    # subscribe, cancel, settle, reverse
    assert len(posts) == 4
    misses = []
    for i, s in enumerate(posts):
        end = posts[i + 1] if i + 1 < len(posts) else len(section)
        if "IdempotencyKey" not in section[s:end]:
            heading = section[:s].rsplit("\n  /v1/", 1)[-1].splitlines()[0]
            misses.append(heading)
    assert misses == [], misses


# ------------------------------------------------------------------ deploy ---

def test_migration_rides_both_initdb_mounts():
    assert "/docker-entrypoint-initdb.d/51_investments.sql:ro" in COMPOSE
    assert "../db/migrations/0049_investments.sql" in COMPOSE
    assert "--from-file=51_investments.sql=db/migrations/0049_investments.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-INV-01..06" in UX_DOC
    assert "investments" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
