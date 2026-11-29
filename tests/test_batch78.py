"""Batch 78 invariants — bills and utilities, the utilities vertical
(SRS Addendum 001, AMD-BIL-01..06):

  AMD-BIL-01  the biller directory: billers pins the platform-managed
              catalogue — slug (^[a-z0-9-]{2,40}$), label, category
              (power, water, data, tv), the account reference's label
              and machine-checked format, per-biller amount bounds
              (never above 10,000,000 minor NGN) and the biller's own
              settlement wallet (a new wallet kind 'biller', owner
              NULL — invisible to application reads, the AMD-PAY-13
              fee-wallet discipline) with pinned ids. Append-only — a
              biller is deactivated, never deleted; every term but the
              active flag immutable. Six starter billers seeded.
  AMD-BIL-02  the payment: bill_payments pins the payer, the biller,
              the bounded account reference (1..40 chars, matched
              against the biller's format at pay time), the amount
              (inside the biller's bounds) and a unique hold_id
              back-reference. NO free text anywhere. The state machine
              pending -> settled|failed|cancelled and settled ->
              reversed, DB-enforced, stamps required. pay_bill is
              settlement-gated and re-proves KYC (utilities is
              requires_kyc, NOT requires_adult — all-ages).
  AMD-BIL-03  the settlement sweep: settle_bill_payments RAISES
              without the settlement gate and walks every pending
              payment deterministically — settlement_timeout (24 h),
              biller_inactive and account_ref_rejected fail with full
              refunds; everything else settles through the ungranted
              internal _bill_settle_held (hold voids, paired entries
              member -> biller wallet) with a BIL- receipt reference,
              plus a deterministic 20-digit prepaid token for power.
  AMD-BIL-04  cancellation: cancel_bill_payment is payer-plus-
              settlement, pending only — the hold voids, nothing ever
              moved.
  AMD-BIL-05  reversal: reverse_bill_payment is moderator-plus-
              settlement, settled only — the paired entries move the
              exact amount back biller wallet -> member; a reversal is
              always resolvable because biller wallets never pay out
              in v1. No member dispute surface (the biller is a
              platform account, not a member).
  AMD-BIL-06  the clock and the record: 24 h settlement_timeout;
              bill_log append-only; active billers discoverable,
              payments and log payer-or-moderator; the DSAR export
              gains the 'utilities' key and reconciliation gains
              pendingBillPayments, oldestPendingBillSeconds and
              stuckBillPayments.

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
MIGRATION = (ROOT / "db/migrations/0048_utilities.sql").read_text()
EDGE_UTILITIES = (EDGE / "src/utilities.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/utilities.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/utilities.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/utilities.md").read_text()

PUBLIC_DEFINERS = (
    "pay_bill", "cancel_bill_payment", "settle_bill_payments",
    "reverse_bill_payment",
)

BILL_TABLES = (
    "billers", "bill_payments", "bill_log",
)


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 78 — Bills and utilities" in ADDENDUM
    for i in range(1, 7):
        assert f"AMD-BIL-0{i}" in ADDENDUM
    assert "AMD-BIL-01..06 added alongside batch 78" in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    assert "10,000,000" in ADDENDUM and "10000000" in MIGRATION
    assert "24" in ADDENDUM and "interval '24 hours'" in MIGRATION
    # Six seeded billers with pinned wallet and biller ids (each wallet
    # id appears twice: the wallets INSERT and the billers FK).
    assert "Six starter billers" in ADDENDUM
    assert len(re.findall(r"00000000-0000-0000-0000-00000000b10[1-6]",
                          MIGRATION)) == 12
    assert len(re.findall(r"00000000-0000-0000-0000-00000000b11[1-6]",
                          MIGRATION)) == 6
    # No free text, no member dispute, no fee, masked on screen.
    assert "no free text" in ADDENDUM.lower()
    assert "masked" in ADDENDUM.lower()
    assert "no platform fee" in ADDENDUM.lower()


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in BILL_TABLES:
        assert f"CREATE TABLE {table} (" in MIGRATION
        assert re.search(rf"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY",
                         MIGRATION)


def test_biller_and_payment_contract():
    # The wallet kind grows to admit biller settlement accounts.
    assert "ALTER TABLE wallets DROP CONSTRAINT wallets_kind_check" \
        in MIGRATION
    assert "CHECK (kind IN ('user', 'platform', 'biller'))" in MIGRATION
    # The biller row.
    assert "CHECK (slug ~ '^[a-z0-9-]{2,40}$')" in MIGRATION
    assert re.search(r"CHECK \(category IN \('power', 'water', 'data',"
                     r"\s*'tv'\)\)", MIGRATION)
    assert "wallet_id       uuid NOT NULL UNIQUE REFERENCES wallets" \
        in MIGRATION
    # The payment row.
    assert "CHECK (char_length(account_ref) BETWEEN 1 AND 40)" in MIGRATION
    assert "CHECK (amount_minor BETWEEN 1 AND 10000000)" in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(r"CHECK \(state IN \('pending', 'settled', 'failed',"
                     r"\s*'cancelled', 'reversed'\)\)", MIGRATION)
    assert re.search(r"CHECK \(failure_reason IN \('biller_inactive',"
                     r"\s*'account_ref_rejected',"
                     r"\s*'settlement_timeout'\)\)", MIGRATION)
    assert "hold_id        uuid UNIQUE REFERENCES wallet_holds" in MIGRATION
    # The seeded directory.
    for slug in ("eko-power", "ibadan-power", "lagos-water",
                 "nairatel-data", "cellicom-data", "starview-tv"):
        assert f"'{slug}'" in MIGRATION


def test_transition_tables_are_guarded():
    body = _fn_body(MIGRATION, "bill_payments_guard")
    assert "bill_payments is append-only (AMD-BIL-02)" in body
    assert "bill payment terms are immutable (AMD-BIL-02)" in body
    assert re.search(r"OLD\.state = 'pending'\s*\n\s*AND NEW\.state IN "
                     r"\('settled', 'failed', 'cancelled'\)", body)
    assert "OLD.state = 'settled' AND NEW.state = 'reversed'" in body
    assert "settled payment requires settled_at and receipt_ref" in body
    assert "failed payment requires failed_at and failure_reason" in body
    assert "cancelled payment requires cancelled_at" in body
    assert "reversed payment requires reversed_at" in body
    # Billers: append-only, every term but active immutable.
    bbody = _fn_body(MIGRATION, "billers_guard")
    assert "billers is append-only" in bbody
    assert "biller terms are immutable (AMD-BIL-01)" in bbody
    assert "NEW.active" not in bbody.split("immutable")[1].split(
        "RETURN NEW")[0]


def test_bill_log_is_append_only():
    body = _fn_body(MIGRATION, "bill_log_guard")
    assert "bill_log is append-only (AMD-BIL-06)" in body
    assert "entry_id   bigint GENERATED ALWAYS AS IDENTITY" in MIGRATION


def test_read_rls_policies():
    assert re.search(r"CREATE POLICY billers_read ON billers\s*\n\s*"
                     r"FOR SELECT USING \(active OR app_moderator\(\)\)",
                     MIGRATION)
    assert re.search(r"CREATE POLICY bill_payments_read ON bill_payments"
                     r"\s*\n\s*FOR SELECT USING \(payer = app_user\(\) OR "
                     r"app_moderator\(\)\)", MIGRATION)
    assert re.search(r"CREATE POLICY bill_log_read ON bill_log"
                     r"\s*\n\s*FOR SELECT USING \(app_moderator\(\) OR "
                     r"EXISTS", MIGRATION)
    # No write policies anywhere — definer-only writes.
    for m in re.finditer(r"CREATE POLICY (\w+) ON (billers|bill_payments"
                         r"|bill_log)([^;]*);", MIGRATION):
        assert "FOR SELECT" in m.group(3), m.group(1)


def test_pay_definer_reproves_kyc_and_checks_bounds():
    body = _fn_body(MIGRATION, "pay_bill")
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in body
    assert "kyc_state = 'verified'" in body
    assert "requires_adult" not in body
    for outcome in ("unknown_biller", "biller_inactive",
                    "invalid_account_ref", "invalid_amount",
                    "wallet_unavailable"):
        assert f"'{outcome}'" in body, outcome
    # The hold lands on the PAYER's own user wallet in the same call.
    assert "WHERE w.owner = v_user AND w.kind = 'user'" in body
    assert "place_wallet_hold(v_wallet, p_amount_minor, NULL)" in body
    assert "VALUES (v_id, v_user, NULL, 'pending')" in body


def test_settle_sweep_is_gated_and_deterministic():
    body = _fn_body(MIGRATION, "settle_bill_payments")
    assert "RAISE EXCEPTION 'settlement gate required (AMD-BIL-03)'" \
        in body
    # The failure ladder: timeout, then inactive, then the re-check.
    timeout = body.index("v_reason := 'settlement_timeout'")
    inactive = body.index("v_reason := 'biller_inactive'")
    rejected = body.index("v_reason := 'account_ref_rejected'")
    assert timeout < inactive < rejected
    assert "interval '24 hours'" in body
    assert "FOR UPDATE OF pay" in body
    # The receipt and the power token.
    assert "'BIL-' || upper(substr(md5(p.payment_id::text)" in body
    assert "get_byte(v_hash" in body and "% 10000" in body
    # The internal payer is ungranted and posts paired entries.
    internal = _fn_body(MIGRATION, "_bill_settle_held")
    assert "'transfer_out'" in internal and "'transfer_in'" in internal
    assert "void_wallet_hold(p_hold)" in internal
    grants = MIGRATION[MIGRATION.index("-- " + "-" * 60 + " grants"):]
    assert "_bill_settle_held" not in grants


def test_cancel_is_payer_only_and_pending_only():
    body = _fn_body(MIGRATION, "cancel_bill_payment")
    assert "v_p.payer <> v_user" in body
    assert "v_p.state <> 'pending'" in body
    assert "void_wallet_hold(v_p.hold_id)" in body
    assert "'cancelled'" in body and "'illegal_state'" in body
    # Cancelling releases a reservation — settlement-gated.
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in body


def test_reverse_is_moderated_and_exact():
    body = _fn_body(MIGRATION, "reverse_bill_payment")
    assert "app_moderator()" in body
    assert "v_p.state <> 'settled'" in body
    # The exact amount moves back biller wallet -> member.
    assert "v_biller_wallet, 'transfer_out', v_p.amount_minor" in body
    assert "v_payer_wallet, 'transfer_in', v_p.amount_minor" in body
    assert "'reversed'" in body and "'illegal_state'" in body


def test_dsar_export_and_reconciliation_carry_utilities():
    body = _fn_body(MIGRATION, "dsar_export")
    assert "'utilities', COALESCE" in body
    assert body.index("'jobs', COALESCE") < body.index(
        "'utilities', COALESCE") < body.index("'onboardingApplications'")
    for key in ("paymentId", "billerSlug", "accountRef", "amountMinor",
                "receiptRef", "receiptToken", "failureReason",
                "reversedAt"):
        assert f"'{key}'" in body, key
    for earlier in ("savings", "estates", "lending", "insurance",
                    "events", "jobs", "whatsapp"):
        assert f"'{earlier}'" in body, earlier
    recon = _fn_body(MIGRATION, "wallet_reconciliation")
    for key in ("pendingBillPayments", "oldestPendingBillSeconds",
                "stuckBillPayments"):
        assert f"'{key}'" in recon, key
    for earlier in ("openJobDisputes", "stuckJobEngagements",
                    "openEventDisputes", "openInsuranceDisputes"):
        assert f"'{earlier}'" in recon, earlier


def test_grants():
    assert re.search(r"GRANT SELECT ON billers, bill_payments,"
                     r"\s+bill_log\s+TO presence_app", MIGRATION)
    for name, sig in (
            ("pay_bill", "text, text, bigint"),
            ("cancel_bill_payment", "uuid"),
            ("settle_bill_payments", ""),
            ("reverse_bill_payment", "uuid")):
        assert re.search(
            rf"GRANT EXECUTE ON FUNCTION {name}\({sig}\) TO presence_app",
            MIGRATION,
        ), name


def test_no_banned_vocabulary():
    # FR-17: the word "intent" never appears in SQL.
    assert "intent" not in MIGRATION.lower()
    # SEC-17: no government-identifier vocabulary in the migration.
    assert not re.search(r"passport|\bnin\b|\bbvn\b", MIGRATION.lower())


# -------------------------------------------------------------------- edge ---

def test_edge_constants_mirror_the_migration():
    assert "BILL_MAX_AMOUNT_MINOR = 10_000_000" in EDGE_UTILITIES
    assert "BILL_PENDING_TIMEOUT_HOURS = 24" in EDGE_UTILITIES
    assert 'BILL_CURRENCY = "NGN"' in EDGE_UTILITIES
    assert '"pending", "settled", "failed", "cancelled", "reversed"' \
        in EDGE_UTILITIES
    assert '"power", "water", "data", "tv"' in EDGE_UTILITIES
    assert '"biller_inactive", "account_ref_rejected", "settlement_timeout"' \
        in EDGE_UTILITIES


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/utilities/billers"',
        '"/v1/utilities/billers/:slug"',
        '"/v1/utilities/payments"',
        '"/v1/utilities/payments/mine"',
        '"/v1/utilities/payments/:paymentId"',
        '"/v1/utilities/payments/:paymentId/cancel"',
        '"/v1/moderation/utilities/pending"',
        '"/v1/moderation/utilities/settle"',
        '"/v1/moderation/utilities/payments/:paymentId/reverse"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — the four value-touching
    # routes (pay, cancel, settle, reverse); the directory and the
    # reads ride withRls.
    assert EDGE_ROUTES.count("withSettlement(") == 4
    # The moderation reverse runs under the moderator GUC.
    assert '"app.moderator"' in EDGE_ROUTES
    assert EDGE_ROUTES.count("preHandler: requireModerator") == 3
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the utilities vertical.
    assert 'import { registerUtilitiesRoutes } from "./routes/utilities.js"' \
        in EDGE_APP
    assert "registerUtilitiesRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/utilities(\\/|$)/, "utilities"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key count — a smuggled field refuses the body (FR-96/SEC-37).
    assert "keys.length !== 3" in EDGE_UTILITIES
    # The parser pins the ceiling, the slug format and the ref band.
    assert "BILL_MAX_AMOUNT_MINOR" in EDGE_UTILITIES
    assert "accountRef.length > 40" in EDGE_UTILITIES
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b",
                         EDGE_UTILITIES.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_utilities_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; batch
    # 78 lands the seventh feature surface — the mirrors must not move.
    assert '{"/v1/utilities", VerticalUtilities}' in GO
    assert '("/v1/utilities", Vertical::Utilities)' in RUST
    assert '("/v1/utilities", "utilities")' in PYREF


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "BILL_MAX_AMOUNT_MINOR = 10_000_000" in CLIENT
    assert "BILL_PENDING_TIMEOUT_HOURS = 24" in CLIENT
    assert '["pending", "settled"],' in CLIENT
    assert '["settled", "reversed"],' in CLIENT
    # Fail-closed wire parsers with exact key counts.
    for count in ("7", "17", "6"):
        assert f"keys.length !== {count}" in CLIENT
    # The draft builder re-checks the biller's own format.
    assert "new RegExp(biller.accountPattern)" in CLIENT
    # Masking, formatting and the cancel rule.
    assert "maskAccountRef" in CLIENT and "••••" in CLIENT
    assert "canCancelBillPayment" in CLIENT
    # The copy registry carries the utilities keys.
    for key in ("ui.utilities.title", "ui.utilities.pay",
                "ui.utilities.state.pending", "ui.utilities.state.reversed",
                "ui.utilities.failure.settlement_timeout",
                "ui.utilities.category.power", "ui.utilities.token"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/utilities/billers",
        "/v1/utilities/billers/{slug}",
        "/v1/utilities/payments",
        "/v1/utilities/payments/mine",
        "/v1/utilities/payments/{paymentId}",
        "/v1/utilities/payments/{paymentId}/cancel",
        "/v1/moderation/utilities/pending",
        "/v1/moderation/utilities/settle",
        "/v1/moderation/utilities/payments/{paymentId}/reverse",
    ):
        assert path in paths, path
    # Four POSTs: pay, cancel, settle, reverse. Five GETs: the
    # directory, one biller, mine, one payment, the moderation queue.
    bill_paths = [p for p in paths
                  if p.startswith(("/v1/utilities",
                                   "/v1/moderation/utilities"))]
    assert len(bill_paths) == 9
    posts = sum(1 for p in bill_paths if "post" in paths[p])
    assert posts == 4
    gets = sum(1 for p in bill_paths if "get" in paths[p])
    assert gets == 5
    # The pay schema is closed and pins the bounds.
    schema = paths["/v1/utilities/payments"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {
        "billerSlug", "accountRef", "amountMinor"}
    assert schema["properties"]["accountRef"]["maxLength"] == 40
    assert schema["properties"]["amountMinor"]["minimum"] == 1
    assert schema["properties"]["amountMinor"]["maximum"] == 10000000
    assert schema["properties"]["billerSlug"]["pattern"] == \
        "^[a-z0-9-]{2,40}$"


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components window
    # grew to 29 with batch 70, then by exactly the seven batch-72 savings
    # POSTs, the nineteen batch-73 estates POSTs, the eight batch-74
    # lending POSTs, the eight batch-75 insurance POSTs, the seven
    # batch-76 events POSTs, the seven batch-77 jobs POSTs and the four
    # batch-78 utilities POSTs (36 -> 55 -> 63 -> 71 -> 78 -> 85 -> 89).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 100


def test_every_utilities_openapi_post_declares_idempotency():
    # The utilities block lands between the batch-77 jobs block and the
    # batch-79 investments block; the window ends at the first
    # investments path.
    start = OPENAPI.index("  /v1/utilities/billers:")
    section = OPENAPI[start:OPENAPI.index("  /v1/investments/products:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    # pay, cancel, settle, reverse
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
    assert "/docker-entrypoint-initdb.d/50_utilities.sql:ro" in COMPOSE
    assert "../db/migrations/0048_utilities.sql" in COMPOSE
    assert "--from-file=50_utilities.sql=db/migrations/0048_utilities.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-BIL-01..06" in UX_DOC
    assert "utilities" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
