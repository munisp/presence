"""Batch 74 invariants — member-to-member lending, the lending vertical
(SRS Addendum 001, AMD-LND-01..06):

  AMD-LND-01  the loan and its terms: lending_loans pins the borrower, a
              principal (1..5,000,000 minor NGN), an interest rate
              (0..2000 bps — at most 20%) and a term (7..365 days); the
              state machine is open->active->repaid|defaulted|forgiven
              with open->expired|cancelled and defaulted->forgiven —
              terms immutable, funding facts frozen once stamped, the
              transition table DB-enforced. The catalogue marks lending
              requires_kyc + requires_adult and the definers re-prove
              both standings at use; blocks gate funding in either
              direction; a member never funds their own request.
  AMD-LND-02  the value flow: fund_loan is settlement-gated and atomic —
              the lender's hold is placed and released to the borrower in
              one definer via the ungranted _lending_pay_held, so a loan
              is never half-funded. repay_loan is one shot, principal +
              interest with truncating integer bps maths — the displayed
              amount IS the held amount; the hold IS the repayment with
              at most one live repayment per loan (a refunded repayment
              frees the loan). confirm_repayment is lender-plus-
              settlement: the held repayment pays over, the loan repaid.
  AMD-LND-03  disputes: dispute_repayment is deliberately NOT
              settlement-gated — the borrower flags a held repayment at
              any time. Moderation resolves deterministically: refund
              voids the hold back (the loan stays active), release pays
              the lender (the loan is repaid). A dispute only ever sits
              over a HELD repayment — value resolvable both ways.
  AMD-LND-04  forgiveness: forgive_loan is the lender's one-way gift
              over an active or defaulted loan — no value moves, no
              settlement gate; a live repayment refuses
              repayment_pending.
  AMD-LND-05  the clocks: expire_stale_lending refuses to run without
              the settlement gate; an unfunded request expires at 30
              days; an active loan past due + 7 days of grace defaults —
              never with a live repayment.
  AMD-LND-06  record-keeping: lending_events append-only; open requests
              discoverable, repayments and events party-or-moderator; the
              DSAR export gains the 'lending' key and reconciliation
              gains openLendingDisputes, oldestLendingDisputeSeconds and
              stuckLendingLoans.

The 306-requirement ledger stays untouched; amendments carry AMD-
identifiers in docs/spec/srs-addendum-001.md.
"""

from __future__ import annotations

import re

import yaml
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EDGE = ROOT / "services/edge"

ADDENDUM = (ROOT / "docs/spec/srs-addendum-001.md").read_text()
MIGRATION = (ROOT / "db/migrations/0044_lending.sql").read_text()
EDGE_LENDING = (EDGE / "src/lending.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/lending.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/lending.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/lending.md").read_text()

PUBLIC_DEFINERS = (
    "create_loan_request", "cancel_loan_request", "fund_loan",
    "repay_loan", "confirm_repayment", "dispute_repayment",
    "resolve_loan_repayment", "forgive_loan", "expire_stale_lending",
)

LENDING_TABLES = (
    "lending_loans", "lending_repayments", "lending_events",
)


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 74 — Member-to-member lending" in ADDENDUM
    for amd in ("AMD-LND-01", "AMD-LND-02", "AMD-LND-03", "AMD-LND-04",
                "AMD-LND-05", "AMD-LND-06"):
        assert f"**{amd} " in ADDENDUM, amd
    assert "AMD-LND-01..06 added alongside batch 74" in ADDENDUM
    assert "tests/test_batch74.py` pins the member-to-member lending" \
        in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    # The principal ceiling, the interest cap, the term band, the two
    # clocks.
    assert "5,000,000 minor units" in ADDENDUM
    assert "0 to 2000 basis points" in ADDENDUM
    assert "7 to 365 days" in ADDENDUM
    assert "30 days" in ADDENDUM
    assert "7-day grace" in ADDENDUM
    # The v1 scope notes are documented: member-to-member only, no
    # partial repayment, no rescheduling, no credit scoring.
    assert "member-to-member" in ADDENDUM
    assert "no partial repayment" in ADDENDUM
    assert "no credit scoring" in ADDENDUM


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in LENDING_TABLES:
        assert f"CREATE TABLE {table}" in MIGRATION, table
        assert f"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY" \
            in MIGRATION, table


def test_loan_and_repayment_contract():
    assert "CHECK (principal_minor BETWEEN 1 AND 5000000)" in MIGRATION
    assert "CHECK (interest_bps BETWEEN 0 AND 2000)" in MIGRATION
    assert "CHECK (term_days BETWEEN 7 AND 365)" in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(
        r"CHECK \(state IN \('open', 'active', 'repaid',\s*'defaulted',"
        r" 'forgiven',\s*'expired', 'cancelled'\)\)", MIGRATION)
    # The repayment: amount bounded, the hold back-reference unique, and
    # at most one LIVE repayment per loan.
    assert "CHECK (amount_minor > 0)" in MIGRATION
    assert "UNIQUE REFERENCES wallet_holds (hold_id)" in MIGRATION
    assert re.search(
        r"CREATE UNIQUE INDEX lending_repayments_live_idx\s+"
        r"ON lending_repayments \(loan_id\)\s+"
        r"WHERE state IN \('held', 'disputed'\)", MIGRATION)
    assert re.search(
        r"CHECK \(state IN \('held', 'settled', 'refunded',\s*'disputed'"
        r"\)\)", MIGRATION)
    # The event ledger is a bigserial.
    assert "GENERATED ALWAYS AS IDENTITY PRIMARY KEY" in MIGRATION


def test_transition_tables_are_guarded():
    assert re.search(
        r"IF NOT \(\(OLD\.state = 'open' AND NEW\.state IN \('active',"
        r"\s*'expired',\s*'cancelled'\)\)\s*"
        r"OR \(OLD\.state = 'active' AND NEW\.state IN \('repaid',\s*"
        r"'defaulted',\s*'forgiven'\)\)\s*"
        r"OR \(OLD\.state = 'defaulted' AND NEW\.state = 'forgiven'\)\)"
        r" THEN", MIGRATION)
    assert "illegal loan transition % -> % (AMD-LND-01)" in MIGRATION
    assert re.search(
        r"IF NOT \(\(OLD\.state = 'held' AND NEW\.state IN \('settled',"
        r"\s*'refunded',\s*'disputed'\)\)\s*"
        r"OR \(OLD\.state = 'disputed' AND NEW\.state IN \('settled',\s*"
        r"'refunded'\)\)\) THEN", MIGRATION)
    assert "illegal repayment transition % -> % (AMD-LND-02)" in MIGRATION
    # Terms are immutable; funding facts freeze once stamped.
    assert "loan terms are immutable (AMD-LND-01)" in MIGRATION
    assert "loan funding facts are immutable (AMD-LND-01)" in MIGRATION
    assert "repayment terms are immutable (AMD-LND-02)" in MIGRATION


def test_lending_events_are_append_only():
    assert "lending_events is append-only (AMD-LND-06)" in MIGRATION
    assert re.search(
        r"BEFORE UPDATE OR DELETE ON lending_events", MIGRATION)


def test_read_rls_policies():
    # Open requests are discoverable; everything past funding is
    # party-or-moderator. No write policies anywhere.
    assert re.search(
        r"CREATE POLICY lending_loans_read ON lending_loans\s+"
        r"FOR SELECT USING \(state = 'open' OR app_moderator\(\)\s+"
        r"OR borrower = app_user\(\) OR lender = app_user\(\)\)",
        MIGRATION)
    for table in ("lending_repayments", "lending_events"):
        assert re.search(
            rf"CREATE POLICY {table}_read ON {table}\s+"
            rf"FOR SELECT USING \(app_moderator\(\) OR EXISTS \(\s+"
            rf"SELECT 1 FROM lending_loans l\s+"
            rf"WHERE l\.loan_id = {table}\.loan_id\s+"
            rf"AND \(l\.borrower = app_user\(\)"
            rf" OR l\.lender = app_user\(\)\)\)\)",
            MIGRATION), table
    assert "CREATE POLICY" in MIGRATION
    assert not re.search(r"CREATE POLICY \w+ ON lending_\w+\s+FOR (INSERT|UPDATE|DELETE)", MIGRATION)


def test_create_and_cancel_definers():
    body = _fn_body(MIGRATION, "create_loan_request")
    # The catalogue's requires_kyc + requires_adult are re-proved at use.
    assert "u.kyc_state = 'verified'" in body
    assert "u.birth_year <= extract(year FROM now())::int - 18" in body
    assert "'kyc_required'" in body
    assert "'adult_required'" in body
    assert "'invalid_principal'" in body
    assert "'invalid_interest'" in body
    assert "'invalid_term'" in body
    assert "INSERT INTO lending_loans (borrower, principal_minor," in body
    assert "VALUES (v_id, v_user, NULL, 'open')" in body
    # No value moves at create — no settlement gate.
    assert "app.transfer_settlement" not in body
    cancel = _fn_body(MIGRATION, "cancel_loan_request")
    assert "v_l.borrower <> v_user" in cancel
    assert "v_l.state <> 'open'" in cancel
    assert "'cancelled'" in cancel


def test_funding_is_atomic_and_blocks_gated():
    body = _fn_body(MIGRATION, "fund_loan")
    assert "app.transfer_settlement" in body
    assert "u.kyc_state = 'verified'" in body
    assert "u.birth_year <= extract(year FROM now())::int - 18" in body
    assert "RETURN 'self_funding'" in body
    # A block in either direction is an absolute refusal.
    assert "LEAST(v_user, v_l.borrower)" in body
    assert "GREATEST(v_user, v_l.borrower)" in body
    assert "RETURN 'blocked'" in body
    # The hold is placed and released inside the same definer.
    assert "place_wallet_hold(v_wallet, v_l.principal_minor, NULL)" in body
    assert "_lending_pay_held(v_hold, v_user, v_l.borrower," in body
    assert "make_interval(days => v_l.term_days)" in body
    assert "VALUES (p_loan, v_user, 'open', 'active')" in body


def test_pay_held_internal_posts_paired_entries():
    body = _fn_body(MIGRATION, "_lending_pay_held")
    assert "void_wallet_hold(p_hold)" in body
    assert "'transfer_out'" in body
    assert "'transfer_in'" in body
    assert "payer wallet unavailable (AMD-LND-02)" in body
    assert "recipient wallet unavailable (AMD-LND-02)" in body
    # Internal only — never granted.
    assert "GRANT EXECUTE ON FUNCTION _lending_pay_held" not in MIGRATION


def test_repay_is_one_shot_truncating_maths():
    body = _fn_body(MIGRATION, "repay_loan")
    assert "app.transfer_settlement" in body
    assert "v_l.borrower <> v_user" in body
    assert "v_l.state <> 'active'" in body
    assert "'repayment_pending'" in body
    # The displayed amount IS the held amount.
    assert "(v_l.principal_minor * v_l.interest_bps) / 10000" in body
    assert "place_wallet_hold(v_wallet, v_amount, NULL)" in body
    assert "VALUES (p_loan, v_user, 'active', 'repayment_held')" in body
    confirm = _fn_body(MIGRATION, "confirm_repayment")
    assert "v_l.lender IS DISTINCT FROM v_user" in confirm
    assert "'no_repayment'" in confirm
    assert "_lending_pay_held(v_r.hold_id, v_l.borrower, v_l.lender," \
        in confirm
    assert "VALUES (p_loan, v_user, 'active', 'repaid')" in confirm


def test_dispute_never_gated_and_resolution_is_moderated():
    dispute = _fn_body(MIGRATION, "dispute_repayment")
    assert "app.transfer_settlement" not in dispute
    assert "v_user <> v_l.borrower" in dispute
    assert "v_r.state <> 'held'" in dispute
    resolve = _fn_body(MIGRATION, "resolve_loan_repayment")
    assert "NOT app_moderator()" in resolve
    assert "app.transfer_settlement" in resolve
    assert "p_decision NOT IN ('refund', 'release')" in resolve
    assert "v_r.state <> 'disputed'" in resolve
    # Refund voids the hold back — the loan stays active.
    assert "void_wallet_hold(v_r.hold_id)" in resolve
    assert "'active', 'repayment_refunded'" in resolve
    # Release pays the lender — the loan is repaid.
    assert "_lending_pay_held(v_r.hold_id, v_l.borrower, v_l.lender," \
        in resolve


def test_forgiveness_moves_no_value():
    body = _fn_body(MIGRATION, "forgive_loan")
    assert "app.transfer_settlement" not in body
    assert "v_l.lender IS DISTINCT FROM v_user" in body
    assert "v_l.state NOT IN ('active', 'defaulted')" in body
    assert "'repayment_pending'" in body
    assert "wallet" not in body.replace("repayment_pending", "")


def test_expiry_clocks():
    body = _fn_body(MIGRATION, "expire_stale_lending")
    assert "settlement gate required (AMD-LND-05)" in body
    assert "l.created_at < now() - interval '30 days'" in body
    assert "l.due_at < now() - interval '7 days'" in body
    # A live repayment shields the loan from the default clock.
    assert re.search(
        r"NOT EXISTS \(SELECT 1 FROM lending_repayments rp\s+"
        r"WHERE rp\.loan_id = l\.loan_id\s+"
        r"AND rp\.state IN \('held', 'disputed'\)\)", body)


def test_dsar_export_and_reconciliation_carry_lending():
    start = MIGRATION.index("CREATE OR REPLACE FUNCTION dsar_export")
    end = MIGRATION.index("$$;", start)
    dsar = MIGRATION[start:end]
    assert "'lending', COALESCE(" in dsar
    assert "'loanId', l.loan_id" in dsar
    assert "'principalMinor', l.principal_minor" in dsar
    assert "'repayments', COALESCE(" in dsar
    # The earlier surfaces survive the redefinition.
    for key in ("'user'", "'transfers'", "'swaps'", "'services'",
                "'savings'", "'estates'", "'onboardingApplications'",
                "'whatsapp'"):
        assert key in dsar, key
    for key in ("'openLendingDisputes'", "'oldestLendingDisputeSeconds'",
                "'stuckLendingLoans'"):
        assert key in MIGRATION, key
    # The earlier queues survive the redefinition.
    for key in ("'openEstateDueDisputes'", "'openSavingsDisputes'",
                "'openServiceDisputes'", "'openSwapDisputes'",
                "'stuckEstateDuePeriods'"):
        assert key in MIGRATION, key


def test_grants():
    assert re.search(r"GRANT SELECT ON lending_loans, lending_repayments,"
                     r"\s+lending_events\s+TO presence_app", MIGRATION)
    for name, sig in (
            ("create_loan_request", "bigint, integer, integer"),
            ("cancel_loan_request", "uuid"),
            ("fund_loan", "uuid"),
            ("repay_loan", "uuid"),
            ("confirm_repayment", "uuid"),
            ("dispute_repayment", "uuid"),
            ("resolve_loan_repayment", "uuid, text"),
            ("forgive_loan", "uuid"),
            ("expire_stale_lending", "")):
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
    assert "LENDING_MAX_PRINCIPAL_MINOR = 5_000_000" in EDGE_LENDING
    assert "LENDING_MIN_TERM_DAYS = 7" in EDGE_LENDING
    assert "LENDING_MAX_TERM_DAYS = 365" in EDGE_LENDING
    assert "LENDING_MAX_INTEREST_BPS = 2_000" in EDGE_LENDING
    assert "LENDING_REQUEST_TTL_DAYS = 30" in EDGE_LENDING
    assert "LENDING_GRACE_DAYS = 7" in EDGE_LENDING
    assert 'LENDING_CURRENCY = "NGN"' in EDGE_LENDING
    assert '"open", "active", "repaid", "defaulted", "forgiven",' \
        in EDGE_LENDING
    assert '"held", "settled", "refunded", "disputed"' in EDGE_LENDING


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/lending/requests"',
        '"/v1/lending/requests/open"',
        '"/v1/lending/requests/mine"',
        '"/v1/lending/requests/:loanId"',
        '"/v1/lending/requests/:loanId/cancel"',
        '"/v1/lending/requests/:loanId/fund"',
        '"/v1/lending/loans/mine"',
        '"/v1/lending/loans/:loanId/repay"',
        '"/v1/lending/loans/:loanId/confirm"',
        '"/v1/lending/loans/:loanId/forgive"',
        '"/v1/lending/repayments/:repaymentId/dispute"',
        '"/v1/moderation/lending/disputed"',
        '"/v1/moderation/lending/repayments/:repaymentId/resolve"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — the four value-touching
    # routes (fund, repay, confirm, resolve); requests, cancel, forgive,
    # dispute and the reads ride withRls.
    assert EDGE_ROUTES.count("withSettlement(") == 4
    # The moderation resolve runs under the moderator GUC.
    assert '"app.moderator"' in EDGE_ROUTES
    assert EDGE_ROUTES.count("preHandler: requireModerator") == 2
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the lending vertical.
    assert 'import { registerLendingRoutes } from "./routes/lending.js"' \
        in EDGE_APP
    assert "registerLendingRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/lending(\\/|$)/, "lending"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    for count in ("1", "3"):
        assert f"keys.length !== {count}" in EDGE_LENDING
    # The parsers pin the ceiling, the cap and the term band.
    assert "LENDING_MAX_PRINCIPAL_MINOR" in EDGE_LENDING
    assert "LENDING_MAX_INTEREST_BPS" in EDGE_LENDING
    assert "LENDING_MIN_TERM_DAYS" in EDGE_LENDING
    # The displayed repayment is the definer's truncating maths.
    assert "Math.floor((principalMinor * interestBps) / 10_000)" \
        in EDGE_LENDING
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_LENDING.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_lending_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; batch
    # 74 lands the third feature surface — the mirrors must not move.
    assert '{"/v1/lending", VerticalLending}' in GO
    assert '("/v1/lending", Vertical::Lending)' in RUST
    assert '("/v1/lending", "lending")' in PYREF
    assert '("lending", False, True, True, True, 110)' in PYREF
    assert "[CatalogueEntry; 22]" in RUST
    assert "[(&str, Vertical); 31]" in RUST


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "LENDING_MAX_PRINCIPAL_MINOR = 5_000_000" in CLIENT
    assert "LENDING_MAX_INTEREST_BPS = 2_000" in CLIENT
    assert "LENDING_REQUEST_TTL_DAYS = 30" in CLIENT
    assert "LENDING_GRACE_DAYS = 7" in CLIENT
    assert 'LENDING_CURRENCY = "NGN"' in CLIENT
    # The wire parsers refuse any smuggled field — exact key counts keyed
    # to the edge projections (loan 16, repayment 8, event 5).
    for count in ("16", "8", "5"):
        assert f"keys.length !== {count}" in CLIENT
    # The transition tables mirror the guards.
    assert '["open", "active"]' in CLIENT
    assert '["defaulted", "forgiven"]' in CLIENT
    assert '["held", "disputed"]' in CLIENT
    assert '["disputed", "settled"]' in CLIENT
    # The truncating bps maths mirrors the definer.
    assert "Math.floor((principalMinor * interestBps) / 10_000)" in CLIENT
    # The 25 copy keys land in the registry.
    assert COPY.count('"ui.lending.') == 25
    for key in ("ui.lending.title", "ui.lending.request",
                "ui.lending.fund", "ui.lending.repay",
                "ui.lending.confirm", "ui.lending.forgive",
                "ui.lending.dispute", "ui.lending.adult-required"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/lending/requests",
        "/v1/lending/requests/open",
        "/v1/lending/requests/mine",
        "/v1/lending/requests/{loanId}",
        "/v1/lending/requests/{loanId}/cancel",
        "/v1/lending/requests/{loanId}/fund",
        "/v1/lending/loans/mine",
        "/v1/lending/loans/{loanId}/repay",
        "/v1/lending/loans/{loanId}/confirm",
        "/v1/lending/loans/{loanId}/forgive",
        "/v1/lending/repayments/{repaymentId}/dispute",
        "/v1/moderation/lending/disputed",
        "/v1/moderation/lending/repayments/{repaymentId}/resolve",
    ):
        assert path in paths, path
    # Eight POSTs: create, cancel, fund, repay, confirm, forgive,
    # dispute, resolve. Five GETs: open, mine-requests, one loan,
    # mine-loans, the moderation queue.
    lnd_paths = [p for p in paths if "lending" in p]
    assert len(lnd_paths) == 13
    posts = sum(1 for p in lnd_paths if "post" in paths[p])
    assert posts == 8
    gets = sum(1 for p in lnd_paths if "get" in paths[p])
    assert gets == 5
    # The create schema is closed and pins the bounds.
    schema = paths["/v1/lending/requests"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {
        "principalMinor", "interestBps", "termDays"}
    assert schema["properties"]["principalMinor"]["maximum"] == 5000000
    assert schema["properties"]["interestBps"]["maximum"] == 2000
    assert schema["properties"]["termDays"]["minimum"] == 7
    assert schema["properties"]["termDays"]["maximum"] == 365
    # The resolve schema is closed with the two decisions.
    resolve = paths[
        "/v1/moderation/lending/repayments/{repaymentId}/resolve"][
        "post"]["requestBody"]["content"]["application/json"]["schema"]
    assert resolve["additionalProperties"] is False
    assert resolve["properties"]["decision"]["enum"] == ["refund",
                                                         "release"]


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components window
    # grew to 29 with batch 70, then by exactly the seven batch-72 savings
    # POSTs, the nineteen batch-73 estates POSTs, and the eight batch-74
    # lending POSTs (36 -> 55 -> 63).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 63


def test_every_lending_openapi_post_declares_idempotency():
    # The lending block lands between the batch-73 estates block and the
    # batch-62 onboarding paths; the window ends at the first onboarding
    # path.
    start = OPENAPI.index("  /v1/lending/requests:")
    section = OPENAPI[start:OPENAPI.index("  /v1/account/onboarding:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    assert len(posts) == 8  # create, cancel, fund, repay, confirm,
                            # forgive, dispute, resolve
    misses = []
    for i, s in enumerate(posts):
        end = posts[i + 1] if i + 1 < len(posts) else len(section)
        if "IdempotencyKey" not in section[s:end]:
            heading = section[:s].rsplit("\n  /v1/", 1)[-1].splitlines()[0]
            misses.append(heading)
    assert misses == [], misses


# ------------------------------------------------------------------ deploy ---

def test_migration_rides_both_initdb_mounts():
    assert "/docker-entrypoint-initdb.d/46_lending.sql:ro" in COMPOSE
    assert "../db/migrations/0044_lending.sql" in COMPOSE
    assert "--from-file=46_lending.sql=db/migrations/0044_lending.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-LND-01..06" in UX_DOC
    assert "lending" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
