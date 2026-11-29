"""Batch 75 invariants — member-to-member micro-cover, the insurance
vertical (SRS Addendum 001, AMD-INS-01..06):

  AMD-INS-01  the policy and its terms: insurance_policies pins the
              covered member, a cover amount (1..5,000,000 minor NGN), a
              premium (> 0, strictly < cover), a category (health,
              device, travel, asset, event, other) and a term (7..365
              days); the state machine is open->active->settled|paid_out
              with open->expired|cancelled — terms immutable,
              underwriting facts frozen once stamped, the transition
              table DB-enforced. The catalogue marks insurance
              requires_kyc + requires_adult and the definers re-prove
              both standings at use; blocks gate underwriting in either
              direction; a member never underwrites their own request.
  AMD-INS-02  the two-sided escrow: underwrite_policy is settlement-
              gated and atomic — the provider's stake hold (the full
              cover, collateral) and the covered's premium hold (earned
              at underwriting) are placed in one definer; if the premium
              hold fails the stake hold is voided before the outcome
              returns, so a policy is never half-underwritten. The stake
              pays to the covered on a paid claim and voids back on a
              clean settle; the premium pays to the provider at every
              resolution past underwriting. The ungranted internal
              _insurance_pay_held does the paying.
  AMD-INS-03  claims: file_claim is deliberately NOT settlement-gated —
              the covered claims at any time against an active policy:
              a reason code and an incident date, never future, never
              before underwriting, never past the term end; at most one
              LIVE claim per policy (a rejected claim frees re-filing).
              The claim ladder is filed->accepted|rejected,
              rejected->disputed, disputed->paid|upheld.
  AMD-INS-04  decisions and disputes: accept_claim is provider-plus-
              settlement (stake pays the covered, premium pays the
              provider, policy paid_out); reject_claim and dispute_claim
              move no value; resolve_insurance_claim is moderator-plus-
              settlement — payout pays the stake over, uphold voids it
              back; the premium pays the provider either way. A dispute
              only ever sits over a policy whose escrows both hold —
              value resolvable both ways.
  AMD-INS-05  the clocks: expire_stale_insurance refuses to run without
              the settlement gate; an ununderwritten request expires at
              30 days; an active policy past its term end settles (stake
              voided, premium paid) — never with a live claim.
  AMD-INS-06  record-keeping: insurance_events append-only; open
              requests discoverable, claims and events party-or-
              moderator; the DSAR export gains the 'insurance' key and
              reconciliation gains openInsuranceDisputes,
              oldestInsuranceDisputeSeconds and stuckInsurancePolicies.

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
MIGRATION = (ROOT / "db/migrations/0045_insurance.sql").read_text()
EDGE_INSURANCE = (EDGE / "src/insurance.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/insurance.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/insurance.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/insurance.md").read_text()

PUBLIC_DEFINERS = (
    "create_cover_request", "cancel_cover_request", "underwrite_policy",
    "file_claim", "accept_claim", "reject_claim", "dispute_claim",
    "resolve_insurance_claim", "expire_stale_insurance",
)

INSURANCE_TABLES = (
    "insurance_policies", "insurance_claims", "insurance_events",
)


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 75 — Member-to-member micro-cover" in ADDENDUM
    for amd in ("AMD-INS-01", "AMD-INS-02", "AMD-INS-03", "AMD-INS-04",
                "AMD-INS-05", "AMD-INS-06"):
        assert f"**{amd} " in ADDENDUM, amd
    assert "AMD-INS-01..06 added alongside batch 75" in ADDENDUM
    assert "tests/test_batch75.py` pins the member-to-member micro-cover" \
        in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    # The cover ceiling, the term band, the two clocks.
    assert "5,000,000 minor units" in ADDENDUM
    assert "7 to 365 days" in ADDENDUM
    assert "30 days" in ADDENDUM
    assert "term-end-plus-7-day window" in ADDENDUM
    # The v1 scope notes are documented: member-to-member only, no
    # partial claim, no actuarial pricing.
    assert "member-to-member" in ADDENDUM
    assert "no partial claim" in ADDENDUM
    assert "no actuarial pricing" in ADDENDUM


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in INSURANCE_TABLES:
        assert f"CREATE TABLE {table}" in MIGRATION, table
        assert f"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY" \
            in MIGRATION, table


def test_policy_and_claim_contract():
    assert "CHECK (cover_amount_minor BETWEEN 1 AND 5000000)" in MIGRATION
    assert "CHECK (term_days BETWEEN 7 AND 365)" in MIGRATION
    assert "CHECK (premium_minor > 0 AND premium_minor < cover_amount_minor)" \
        in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(
        r"CHECK \(state IN \('open', 'active', 'settled',\s*'paid_out',"
        r" 'expired',\s*'cancelled'\)\)", MIGRATION)
    assert re.search(
        r"CHECK \(category IN \('health', 'device', 'travel',\s*'asset',"
        r" 'event', 'other'\)\)", MIGRATION)
    assert re.search(
        r"CHECK \(reason_code IN \('damage', 'loss', 'theft',\s*'accident',"
        r" 'cancellation',\s*'other'\)\)", MIGRATION)
    assert re.search(
        r"CHECK \(state IN \('filed', 'accepted', 'rejected',\s*'disputed',"
        r" 'paid', 'upheld'\)\)", MIGRATION)
    # Both escrow back-references are unique, and at most one LIVE claim
    # per policy — a rejected claim frees re-filing.
    assert MIGRATION.count("UNIQUE REFERENCES wallet_holds (hold_id)") == 2
    assert re.search(
        r"CREATE UNIQUE INDEX insurance_claims_live_idx\s+"
        r"ON insurance_claims \(policy_id\)\s+"
        r"WHERE state IN \('filed', 'disputed'\)", MIGRATION)
    # The event ledger is a bigserial.
    assert "GENERATED ALWAYS AS IDENTITY PRIMARY KEY" in MIGRATION


def test_transition_tables_are_guarded():
    assert re.search(
        r"IF NOT \(\(OLD\.state = 'open' AND NEW\.state IN \('active',\s*"
        r"'expired',\s*'cancelled'\)\)\s*"
        r"OR \(OLD\.state = 'active' AND NEW\.state IN \('settled',\s*"
        r"'paid_out'\)\)\) THEN", MIGRATION)
    assert "illegal policy transition % -> % (AMD-INS-01)" in MIGRATION
    assert re.search(
        r"IF NOT \(\(OLD\.state = 'filed' AND NEW\.state IN \('accepted',\s*"
        r"'rejected'\)\)\s*"
        r"OR \(OLD\.state = 'rejected' AND NEW\.state = 'disputed'\)\s*"
        r"OR \(OLD\.state = 'disputed' AND NEW\.state IN \('paid',\s*"
        r"'upheld'\)\)\) THEN", MIGRATION)
    assert "illegal claim transition % -> % (AMD-INS-03)" in MIGRATION
    # Terms are immutable; underwriting facts freeze once stamped.
    assert "policy terms are immutable (AMD-INS-01)" in MIGRATION
    assert "policy underwriting facts are immutable (AMD-INS-01)" \
        in MIGRATION
    assert "claim terms are immutable (AMD-INS-03)" in MIGRATION


def test_insurance_events_are_append_only():
    assert "insurance_events is append-only (AMD-INS-06)" in MIGRATION
    assert re.search(
        r"BEFORE UPDATE OR DELETE ON insurance_events", MIGRATION)


def test_read_rls_policies():
    # Open requests are discoverable; everything past underwriting is
    # party-or-moderator. No write policies anywhere.
    assert re.search(
        r"CREATE POLICY insurance_policies_read ON insurance_policies\s+"
        r"FOR SELECT USING \(state = 'open' OR app_moderator\(\)\s+"
        r"OR covered = app_user\(\) OR provider = app_user\(\)\)",
        MIGRATION)
    for table in ("insurance_claims", "insurance_events"):
        assert re.search(
            rf"CREATE POLICY {table}_read ON {table}\s+"
            rf"FOR SELECT USING \(app_moderator\(\) OR EXISTS \(\s+"
            rf"SELECT 1 FROM insurance_policies p\s+"
            rf"WHERE p\.policy_id = {table}\.policy_id\s+"
            rf"AND \(p\.covered = app_user\(\)"
            rf" OR p\.provider = app_user\(\)\)\)\)",
            MIGRATION), table
    assert "CREATE POLICY" in MIGRATION
    assert not re.search(
        r"CREATE POLICY \w+ ON insurance_\w+\s+FOR (INSERT|UPDATE|DELETE)",
        MIGRATION)


def test_create_and_cancel_definers():
    body = _fn_body(MIGRATION, "create_cover_request")
    # The catalogue's requires_kyc + requires_adult are re-proved at use.
    assert "u.kyc_state = 'verified'" in body
    assert "u.birth_year <= extract(year FROM now())::int - 18" in body
    assert "'kyc_required'" in body
    assert "'adult_required'" in body
    assert "'invalid_cover'" in body
    assert "'invalid_premium'" in body
    assert "'invalid_category'" in body
    assert "'invalid_term'" in body
    assert "INSERT INTO insurance_policies (covered, cover_amount_minor," \
        in body
    assert "VALUES (v_id, v_user, NULL, 'open')" in body
    # No value moves at create — no settlement gate.
    assert "app.transfer_settlement" not in body
    cancel = _fn_body(MIGRATION, "cancel_cover_request")
    assert "v_p.covered <> v_user" in cancel
    assert "v_p.state <> 'open'" in cancel
    assert "'cancelled'" in cancel


def test_underwriting_is_atomic_and_blocks_gated():
    body = _fn_body(MIGRATION, "underwrite_policy")
    assert "app.transfer_settlement" in body
    assert "u.kyc_state = 'verified'" in body
    assert "u.birth_year <= extract(year FROM now())::int - 18" in body
    assert "RETURN 'self_underwriting'" in body
    # A block in either direction is an absolute refusal.
    assert "LEAST(v_user, v_p.covered)" in body
    assert "GREATEST(v_user, v_p.covered)" in body
    assert "RETURN 'blocked'" in body
    # Both holds are placed inside the same definer — stake first, then
    # premium; a premium failure voids the stake before returning.
    assert "place_wallet_hold(v_wallet, v_p.cover_amount_minor, NULL)" \
        in body
    assert "place_wallet_hold(v_covered_wallet, v_p.premium_minor, NULL)" \
        in body
    assert "PERFORM void_wallet_hold(v_stake_hold)" in body
    assert "make_interval(days => v_p.term_days)" in body
    assert "VALUES (p_policy, v_user, 'open', 'active')" in body


def test_pay_held_internal_posts_paired_entries():
    body = _fn_body(MIGRATION, "_insurance_pay_held")
    assert "void_wallet_hold(p_hold)" in body
    assert "'transfer_out'" in body
    assert "'transfer_in'" in body
    assert "payer wallet unavailable (AMD-INS-02)" in body
    assert "recipient wallet unavailable (AMD-INS-02)" in body
    # Internal only — never granted.
    assert "GRANT EXECUTE ON FUNCTION _insurance_pay_held" not in MIGRATION


def test_file_claim_never_gated_and_date_checked():
    body = _fn_body(MIGRATION, "file_claim")
    assert "app.transfer_settlement" not in body
    assert "v_p.covered <> v_user" in body
    assert "v_p.state <> 'active'" in body
    assert "'cover_ended'" in body
    assert "'invalid_reason'" in body
    assert "p_occurred_on > current_date" in body
    assert "p_occurred_on < v_p.underwritten_at::date" in body
    assert "'invalid_incident_date'" in body
    assert "'claim_pending'" in body
    assert "VALUES (p_policy, v_user, 'active', 'claim_filed')" in body


def test_accept_pays_both_holds():
    body = _fn_body(MIGRATION, "accept_claim")
    assert "app.transfer_settlement" in body
    assert "v_p.provider IS DISTINCT FROM v_user" in body
    assert "v_c.state <> 'filed'" in body
    # The stake pays the covered; the premium pays the provider.
    assert "_insurance_pay_held(v_p.stake_hold_id, v_p.provider," in body
    assert "_insurance_pay_held(v_p.premium_hold_id, v_p.covered," in body
    assert "VALUES (v_c.policy_id, v_user, 'active', 'paid_out')" in body


def test_reject_and_dispute_move_no_value():
    reject = _fn_body(MIGRATION, "reject_claim")
    assert "app.transfer_settlement" not in reject
    assert "v_p.provider IS DISTINCT FROM v_user" in reject
    assert "v_c.state <> 'filed'" in reject
    dispute = _fn_body(MIGRATION, "dispute_claim")
    assert "app.transfer_settlement" not in dispute
    assert "v_p.covered <> v_user" in dispute
    assert "v_c.state <> 'rejected'" in dispute


def test_resolution_is_moderated_and_two_way():
    body = _fn_body(MIGRATION, "resolve_insurance_claim")
    assert "NOT app_moderator()" in body
    assert "app.transfer_settlement" in body
    assert "p_decision NOT IN ('payout', 'uphold')" in body
    assert "v_c.state <> 'disputed'" in body
    # Payout: the stake pays the covered, the premium the provider.
    assert "_insurance_pay_held(v_p.stake_hold_id, v_p.provider," in body
    # Uphold: the stake voids back, the premium still pays the provider.
    assert "PERFORM void_wallet_hold(v_p.stake_hold_id)" in body


def test_expiry_clocks():
    body = _fn_body(MIGRATION, "expire_stale_insurance")
    assert "settlement gate required (AMD-INS-05)" in body
    assert "p.created_at < now() - interval '30 days'" in body
    assert "p.term_ends_at < now()" in body
    # A live claim shields the policy from the settle clock.
    assert re.search(
        r"NOT EXISTS \(SELECT 1 FROM insurance_claims c\s+"
        r"WHERE c\.policy_id = p\.policy_id\s+"
        r"AND c\.state IN \('filed', 'disputed'\)\)", body)
    # The settle voids the stake and pays the earned premium.
    assert "PERFORM void_wallet_hold(r.stake_hold_id)" in body
    assert "_insurance_pay_held(r.premium_hold_id, r.covered," in body


def test_dsar_export_and_reconciliation_carry_insurance():
    start = MIGRATION.index("CREATE OR REPLACE FUNCTION dsar_export")
    end = MIGRATION.index("$$;", start)
    dsar = MIGRATION[start:end]
    assert "'insurance', COALESCE(" in dsar
    assert "'policyId', p.policy_id" in dsar
    assert "'premiumMinor', p.premium_minor" in dsar
    assert "'claims', COALESCE(" in dsar
    # The earlier surfaces survive the redefinition.
    for key in ("'user'", "'transfers'", "'swaps'", "'services'",
                "'savings'", "'estates'", "'lending'",
                "'onboardingApplications'", "'whatsapp'"):
        assert key in dsar, key
    for key in ("'openInsuranceDisputes'", "'oldestInsuranceDisputeSeconds'",
                "'stuckInsurancePolicies'"):
        assert key in MIGRATION, key
    # The earlier queues survive the redefinition.
    for key in ("'openEstateDueDisputes'", "'openSavingsDisputes'",
                "'openServiceDisputes'", "'openSwapDisputes'",
                "'stuckEstateDuePeriods'", "'stuckLendingLoans'"):
        assert key in MIGRATION, key


def test_grants():
    assert re.search(r"GRANT SELECT ON insurance_policies, insurance_claims,"
                     r"\s+insurance_events\s+TO presence_app", MIGRATION)
    for name, sig in (
            ("create_cover_request", "bigint, bigint, text, integer"),
            ("cancel_cover_request", "uuid"),
            ("underwrite_policy", "uuid"),
            ("file_claim", "uuid, text, date"),
            ("accept_claim", "uuid"),
            ("reject_claim", "uuid"),
            ("dispute_claim", "uuid"),
            ("resolve_insurance_claim", "uuid, text"),
            ("expire_stale_insurance", "")):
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
    assert "INSURANCE_MAX_COVER_MINOR = 5_000_000" in EDGE_INSURANCE
    assert "INSURANCE_MIN_TERM_DAYS = 7" in EDGE_INSURANCE
    assert "INSURANCE_MAX_TERM_DAYS = 365" in EDGE_INSURANCE
    assert "INSURANCE_REQUEST_TTL_DAYS = 30" in EDGE_INSURANCE
    assert 'INSURANCE_CURRENCY = "NGN"' in EDGE_INSURANCE
    assert '"open", "active", "settled", "paid_out", "expired", "cancelled"' \
        in EDGE_INSURANCE
    assert '"filed", "accepted", "rejected", "disputed", "paid", "upheld"' \
        in EDGE_INSURANCE
    assert '"health", "device", "travel", "asset", "event", "other"' \
        in EDGE_INSURANCE
    assert '"damage", "loss", "theft", "accident", "cancellation", "other"' \
        in EDGE_INSURANCE


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/insurance/requests"',
        '"/v1/insurance/requests/open"',
        '"/v1/insurance/requests/mine"',
        '"/v1/insurance/requests/:policyId"',
        '"/v1/insurance/requests/:policyId/cancel"',
        '"/v1/insurance/requests/:policyId/underwrite"',
        '"/v1/insurance/policies/mine"',
        '"/v1/insurance/policies/:policyId/claims"',
        '"/v1/insurance/claims/:claimId/accept"',
        '"/v1/insurance/claims/:claimId/reject"',
        '"/v1/insurance/claims/:claimId/dispute"',
        '"/v1/moderation/insurance/disputed"',
        '"/v1/moderation/insurance/claims/:claimId/resolve"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — the three value-touching
    # routes (underwrite, accept, resolve); requests, cancel, claims,
    # reject, dispute and the reads ride withRls.
    assert EDGE_ROUTES.count("withSettlement(") == 3
    # The moderation resolve runs under the moderator GUC.
    assert '"app.moderator"' in EDGE_ROUTES
    assert EDGE_ROUTES.count("preHandler: requireModerator") == 2
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the insurance vertical.
    assert 'import { registerInsuranceRoutes } from "./routes/insurance.js"' \
        in EDGE_APP
    assert "registerInsuranceRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/insurance(\\/|$)/, "insurance"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    for count in ("1", "2", "4"):
        assert f"keys.length !== {count}" in EDGE_INSURANCE
    # The parsers pin the ceiling, the premium-under-cover rule and the
    # term band.
    assert "INSURANCE_MAX_COVER_MINOR" in EDGE_INSURANCE
    assert "premiumMinor >= coverAmountMinor" in EDGE_INSURANCE
    assert "INSURANCE_MIN_TERM_DAYS" in EDGE_INSURANCE
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_INSURANCE.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_insurance_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; batch
    # 75 lands the fourth feature surface — the mirrors must not move.
    assert '{"/v1/insurance", VerticalInsurance}' in GO
    assert '("/v1/insurance", Vertical::Insurance)' in RUST
    assert '("/v1/insurance", "insurance")' in PYREF
    assert '("insurance", False, True, True, True, 120)' in PYREF
    assert "[CatalogueEntry; 22]" in RUST
    assert "[(&str, Vertical); 31]" in RUST


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "INSURANCE_MAX_COVER_MINOR = 5_000_000" in CLIENT
    assert "INSURANCE_REQUEST_TTL_DAYS = 30" in CLIENT
    assert 'INSURANCE_CURRENCY = "NGN"' in CLIENT
    # The wire parsers refuse any smuggled field — exact key counts keyed
    # to the edge projections (policy 18, claim 9, event 5).
    for count in ("18", "9", "5"):
        assert f"keys.length !== {count}" in CLIENT
    # The transition tables mirror the guards.
    assert '["open", "active"]' in CLIENT
    assert '["active", "paid_out"]' in CLIENT
    assert '["filed", "rejected"]' in CLIENT
    assert '["rejected", "disputed"]' in CLIENT
    assert '["disputed", "upheld"]' in CLIENT
    # The 32 copy keys land in the registry.
    assert COPY.count('"ui.insurance.') == 32
    for key in ("ui.insurance.title", "ui.insurance.request",
                "ui.insurance.underwrite", "ui.insurance.file-claim",
                "ui.insurance.accept", "ui.insurance.reject",
                "ui.insurance.dispute", "ui.insurance.adult-required"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/insurance/requests",
        "/v1/insurance/requests/open",
        "/v1/insurance/requests/mine",
        "/v1/insurance/requests/{policyId}",
        "/v1/insurance/requests/{policyId}/cancel",
        "/v1/insurance/requests/{policyId}/underwrite",
        "/v1/insurance/policies/mine",
        "/v1/insurance/policies/{policyId}/claims",
        "/v1/insurance/claims/{claimId}/accept",
        "/v1/insurance/claims/{claimId}/reject",
        "/v1/insurance/claims/{claimId}/dispute",
        "/v1/moderation/insurance/disputed",
        "/v1/moderation/insurance/claims/{claimId}/resolve",
    ):
        assert path in paths, path
    # Eight POSTs: create, cancel, underwrite, file, accept, reject,
    # dispute, resolve. Five GETs: open, mine-requests, one policy,
    # mine-policies, the moderation queue.
    ins_paths = [p for p in paths if "insurance" in p]
    assert len(ins_paths) == 13
    posts = sum(1 for p in ins_paths if "post" in paths[p])
    assert posts == 8
    gets = sum(1 for p in ins_paths if "get" in paths[p])
    assert gets == 5
    # The create schema is closed and pins the bounds.
    schema = paths["/v1/insurance/requests"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {
        "coverAmountMinor", "premiumMinor", "category", "termDays"}
    assert schema["properties"]["coverAmountMinor"]["maximum"] == 5000000
    assert schema["properties"]["premiumMinor"]["minimum"] == 1
    assert schema["properties"]["category"]["enum"] == [
        "health", "device", "travel", "asset", "event", "other"]
    assert schema["properties"]["termDays"]["minimum"] == 7
    assert schema["properties"]["termDays"]["maximum"] == 365
    # The claim schema is closed with the reason codes and a date.
    claim = paths["/v1/insurance/policies/{policyId}/claims"]["post"][
        "requestBody"]["content"]["application/json"]["schema"]
    assert claim["additionalProperties"] is False
    assert claim["properties"]["reasonCode"]["enum"] == [
        "damage", "loss", "theft", "accident", "cancellation", "other"]
    assert claim["properties"]["occurredOn"]["format"] == "date"
    # The resolve schema is closed with the two decisions.
    resolve = paths[
        "/v1/moderation/insurance/claims/{claimId}/resolve"][
        "post"]["requestBody"]["content"]["application/json"]["schema"]
    assert resolve["additionalProperties"] is False
    assert resolve["properties"]["decision"]["enum"] == ["payout",
                                                         "uphold"]


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components window
    # grew to 29 with batch 70, then by exactly the seven batch-72 savings
    # POSTs, the nineteen batch-73 estates POSTs, the eight batch-74
    # lending POSTs, the eight batch-75 insurance POSTs and the seven
    # batch-76 events POSTs (36 -> 55 -> 63 -> 71 -> 78).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 116


def test_every_insurance_openapi_post_declares_idempotency():
    # The insurance block lands between the batch-74 lending block and
    # the batch-76 events block; the window ends at the first events
    # path.
    start = OPENAPI.index("  /v1/insurance/requests:")
    section = OPENAPI[start:OPENAPI.index("  /v1/events:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    assert len(posts) == 8  # create, cancel, underwrite, file, accept,
                            # reject, dispute, resolve
    misses = []
    for i, s in enumerate(posts):
        end = posts[i + 1] if i + 1 < len(posts) else len(section)
        if "IdempotencyKey" not in section[s:end]:
            heading = section[:s].rsplit("\n  /v1/", 1)[-1].splitlines()[0]
            misses.append(heading)
    assert misses == [], misses


# ------------------------------------------------------------------ deploy ---

def test_migration_rides_both_initdb_mounts():
    assert "/docker-entrypoint-initdb.d/47_insurance.sql:ro" in COMPOSE
    assert "../db/migrations/0045_insurance.sql" in COMPOSE
    assert "--from-file=47_insurance.sql=db/migrations/0045_insurance.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-INS-01..06" in UX_DOC
    assert "insurance" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
