"""Batch 72 invariants — rotating savings circles, the savings vertical
(SRS Addendum 001, AMD-SAV-01..06):

  AMD-SAV-01  the roster: savings_circles pins the creator, the per-round
              contribution (1..5,000,000 minor NGN, the AMD-PAY-05 cap),
              the cadence (weekly|monthly), the capacity (2..24 slots) and
              the open|active|completed|cancelled|disputed machine — terms
              immutable, transitions DB-enforced. savings_memberships pins
              each member's payout slot (join order, creator takes slot
              1); the only state move is active -> defaulted. v1 carries no
              leave definer and no creator cancel definer, deliberately.
  AMD-SAV-02  the money: contribute_savings_round is settlement-gated and
              places a wallet hold with a NULL transfer reference — the
              hold IS the commitment, exactly like the escrow hold. One
              contribution per member per round; held -> settled|refunded
              only; terms immutable.
  AMD-SAV-03  the rotation: the slot order IS the payout order — round N
              pays the active member holding slot N. settle_savings_round
              refuses incomplete_round until every active member's held
              contribution is present, then pays the whole pot atomically
              through the internal (ungranted) _savings_pay_held; the last
              round completes the circle, every earlier round advances
              and restamps the window.
  AMD-SAV-04  disputes: any member may dispute an active circle — no
              settlement gate, a dispute is always available. Moderation
              plus settlement resolves: refund voids the current round's
              held contributions and cancels; release pays the held
              (possibly partial) pot to the slot holder, marks
              non-contributors defaulted and resumes or completes;
              recipient_defaulted refuses when the slot holder is no
              longer active.
  AMD-SAV-05  lifecycle clocks: an open circle ghost-cancels at 168 h;
              an active round exceeding its cadence window (weekly 7 days,
              monthly 31 days) escalates to disputed. The expirer refuses
              to run without the settlement gate.
  AMD-SAV-06  record-keeping: savings_events append-only; RLS reads
              member-or-moderator with open circles discoverable; the
              DSAR export gains the 'savings' key and reconciliation
              gains openSavingsDisputes, oldestSavingsDisputeSeconds and
              stuckSavingsRounds beside the batch-59/60/61 keys.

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
MIGRATION = (ROOT / "db/migrations/0042_savings.sql").read_text()
EDGE_SAVINGS = (EDGE / "src/savings.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/savings.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/savingsCircles.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/savings-circles.md").read_text()

PUBLIC_DEFINERS = (
    "create_savings_circle", "join_savings_circle", "start_savings_circle",
    "contribute_savings_round", "settle_savings_round",
    "dispute_savings_circle", "resolve_savings_circle",
    "expire_stale_savings",
)


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 72 — Rotating savings circles" in ADDENDUM
    for amd in ("AMD-SAV-01", "AMD-SAV-02", "AMD-SAV-03", "AMD-SAV-04",
                "AMD-SAV-05", "AMD-SAV-06"):
        assert f"**{amd} " in ADDENDUM, amd
    assert "AMD-SAV-01..06 added alongside batch 72" in ADDENDUM
    assert "tests/test_batch72.py` pins the rotating savings circles" \
        in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    # 5,000,000 ceiling, 2..24 roster, 168 h ghost clock, 7 d / 31 d
    # cadence windows.
    assert "5,000,000 minor" in ADDENDUM
    assert "2 to 24 members" in ADDENDUM
    assert "168 hours" in ADDENDUM
    assert "7 days weekly, 31 days monthly" in ADDENDUM
    # v1 carries no leave / creator-cancel surface, deliberately.
    assert "no leave definer and no creator cancel definer" in ADDENDUM


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_four_tables():
    for table in ("savings_circles", "savings_memberships",
                  "savings_contributions", "savings_events"):
        assert f"CREATE TABLE {table}" in MIGRATION, table
        assert f"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY" in MIGRATION, table


def test_savings_circle_contract():
    # State machine vocabulary and the pinned caps.
    assert re.search(r"CHECK \(state IN \('open', 'active', 'completed',\s+"
                     r"'cancelled', 'disputed'\)\)", MIGRATION)
    assert re.search(r"CHECK \(contribution_minor > 0\s+"
                     r"AND contribution_minor <= 5000000\)", MIGRATION)
    assert "CHECK (capacity BETWEEN 2 AND 24)" in MIGRATION
    assert "CHECK (cadence IN ('weekly', 'monthly'))" in MIGRATION
    assert re.search(r"currency\s+text NOT NULL DEFAULT 'NGN'"
                     r" CHECK \(currency = 'NGN'\)", MIGRATION)
    # The roster: one row per member, a unique slot in 1..24.
    assert "UNIQUE (circle_id, slot)" in MIGRATION
    assert "CHECK (slot BETWEEN 1 AND 24)" in MIGRATION
    # The contribution: one row per (circle, round, member) with a unique
    # hold back-reference.
    assert "UNIQUE (circle_id, round_no, member)" in MIGRATION
    assert re.search(r"hold_id\s+uuid NOT NULL UNIQUE REFERENCES"
                     r" wallet_holds \(hold_id\)", MIGRATION)
    assert re.search(r"CHECK \(amount_minor > 0 AND amount_minor <= 5000000\)",
                     MIGRATION)
    # The v1 scope note is documented in the migration header.
    assert "no leave definer" in MIGRATION and "cancel definer" in MIGRATION


def test_transition_table_is_guarded():
    guard = _fn_body(MIGRATION, "savings_circles_guard")
    assert "circle terms are immutable (AMD-SAV-01)" in guard
    assert re.search(
        r"OLD\.state = 'open'\s+AND NEW\.state IN \('active', 'cancelled'\)",
        guard)
    assert re.search(
        r"OLD\.state = 'active'\s+AND NEW\.state IN \('completed', 'disputed'\)",
        guard)
    assert re.search(
        r"OLD\.state = 'disputed'\s+"
        r"AND NEW\.state IN \('active', 'cancelled', 'completed'\)",
        guard)
    # A same-state update moves no stamps; open only grows the roster,
    # active only advances the round, terminal states refuse outright.
    assert "IF NEW.state = OLD.state THEN" in guard
    same = guard[guard.index("IF NEW.state = OLD.state THEN"):]
    assert "IS DISTINCT FROM" in same
    assert same.count("illegal savings circle update (AMD-SAV-01)") == 4
    assert "illegal savings circle transition % -> % (AMD-SAV-01)" in guard


def test_membership_and_contribution_guards():
    guard = _fn_body(MIGRATION, "savings_memberships_guard")
    assert "membership terms are immutable (AMD-SAV-01)" in guard
    assert "OLD.state = 'active' AND NEW.state = 'defaulted'" in guard
    assert "illegal membership transition % -> % (AMD-SAV-01)" in guard
    guard = _fn_body(MIGRATION, "savings_contributions_guard")
    assert "contribution terms are immutable (AMD-SAV-02)" in guard
    assert "OLD.state = 'held' AND NEW.state IN ('settled', 'refunded')" \
        in guard
    assert "illegal contribution transition % -> % (AMD-SAV-02)" in guard


def test_savings_events_are_append_only():
    guard = _fn_body(MIGRATION, "savings_events_guard")
    assert "RAISE EXCEPTION" in guard and "append-only" in guard
    assert ("CREATE TRIGGER savings_events_guard\n"
            "    BEFORE UPDATE OR DELETE ON savings_events" in MIGRATION)


def test_member_read_rls_policies():
    # Open circles are discoverable; everything else is member-or-moderator.
    assert re.search(r"CREATE POLICY savings_circles_read ON savings_circles"
                     r"\s+FOR SELECT USING \(state = 'open' OR app_moderator\(\)"
                     r" OR EXISTS", MIGRATION)
    for table in ("savings_memberships", "savings_contributions",
                  "savings_events"):
        assert re.search(rf"CREATE POLICY {table}_read ON {table}"
                         r"\s+FOR SELECT USING \(app_moderator\(\) OR EXISTS",
                         MIGRATION)
    # No write policies — every write flows through the definers.
    for table in ("savings_circles", "savings_memberships",
                  "savings_contributions", "savings_events"):
        assert not re.search(
            rf"CREATE POLICY \w+ ON {table}\s+FOR (INSERT|UPDATE|DELETE)",
            MIGRATION)


def test_create_and_join_definers():
    create = _fn_body(MIGRATION, "create_savings_circle")
    # No value moves on create — no settlement gate; KYC required; the
    # definer re-proves the bounds so a forged call cannot slip bad terms.
    assert "transfer_settlement" not in create
    assert "kyc_state = 'verified'" in create
    for outcome in ("'created'", "'forbidden'", "'kyc_required'",
                    "'invalid_amount'", "'invalid_cadence'",
                    "'invalid_capacity'"):
        assert outcome in create, outcome
    # The creator takes slot 1.
    assert re.search(r"INSERT INTO savings_memberships \(circle_id, member,"
                     r" slot\)\s+VALUES \(v_id, v_user, 1\)", create)
    join = _fn_body(MIGRATION, "join_savings_circle")
    # Open circles only; one membership per member; capacity cap; a block
    # against any active member refuses in either direction.
    assert "v_c.state <> 'open'" in join
    assert "LEAST(" in join and "GREATEST(" in join
    for outcome in ("'joined'", "'already_member'", "'circle_full'",
                    "'blocked'"):
        assert outcome in join, outcome
    assert "v_slot := v_c.member_count + 1" in join


def test_start_discipline():
    start = _fn_body(MIGRATION, "start_savings_circle")
    # Creator-only, full-roster-only; no settlement gate (no value moves).
    assert "v_user <> v_c.creator" in start
    assert "transfer_settlement" not in start
    assert "'not_full'" in start
    assert "round_opened_at = now(), started_at = now()" in start


def test_contribute_is_hold_funded():
    contribute = _fn_body(MIGRATION, "contribute_savings_round")
    # The settlement gate (the purchase idiom: gate-off answers forbidden).
    assert "current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on'" \
        in contribute
    assert "kyc_state = 'verified'" in contribute
    # Active circles only; members only; defaulted members cannot pay back
    # in; one contribution per member per round.
    for outcome in ("'contributed'", "'illegal_state'", "'not_a_member'",
                    "'member_defaulted'", "'already_contributed'",
                    "'wallet_unavailable'"):
        assert outcome in contribute, outcome
    # The hold IS the commitment — a NULL transfer reference, exactly like
    # the escrow hold; the place_wallet_hold outcome passes through.
    assert "place_wallet_hold(v_wallet, v_c.contribution_minor, NULL)" \
        in contribute
    assert "RETURN QUERY SELECT v_hold_outcome, NULL::uuid" in contribute
    assert "INSERT INTO savings_contributions" in contribute


def test_settle_rotation_discipline():
    settle = _fn_body(MIGRATION, "settle_savings_round")
    # Settlement-gated, active-only, members only.
    assert "current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on'" \
        in settle
    assert "v_c.state <> 'active'" in settle
    # Every active member's held contribution must be present.
    assert "RETURN 'incomplete_round'" in settle
    # The recipient is the active member holding the round's slot.
    assert re.search(r"m\.slot = v_c\.current_round", settle)
    assert "_savings_pay_held(p_circle, v_c.current_round, v_recipient)" \
        in settle
    # The last round completes; every earlier round advances and restamps.
    assert "IF v_c.current_round = v_c.member_count THEN" in settle
    assert "SET state = 'completed', completed_at = now()" in settle
    assert "SET current_round = current_round + 1, round_opened_at = now()" \
        in settle
    assert "RETURN 'settled'" in settle and "RETURN 'completed'" in settle


def test_pay_held_posts_paired_entries():
    pay = _fn_body(MIGRATION, "_savings_pay_held")
    # Every hold voids; every member posts transfer_out; the recipient
    # posts transfer_in for the pot — the escrow-release entry convention.
    assert "void_wallet_hold(r.hold_id)" in pay
    assert "'transfer_out'" in pay and "'transfer_in'" in pay
    assert "v_balance - r.amount_minor" in pay
    assert "v_balance + r.amount_minor" in pay
    assert "recipient wallet unavailable (AMD-SAV-03)" in pay
    assert "member wallet unavailable (AMD-SAV-03)" in pay
    # The internal definer is never granted to the app role.
    assert "GRANT EXECUTE ON FUNCTION _savings_pay_held" not in MIGRATION


def test_dispute_never_gated_and_resolution_is_moderated():
    dispute = _fn_body(MIGRATION, "dispute_savings_circle")
    # A dispute must always be available — no settlement gate.
    assert "transfer_settlement" not in dispute
    assert "v_c.state <> 'active'" in dispute
    resolve = _fn_body(MIGRATION, "resolve_savings_circle")
    assert "app_moderator()" in resolve
    assert "current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on'" \
        in resolve
    assert "p_decision NOT IN ('refund', 'release')" in resolve
    assert "v_c.state <> 'disputed'" in resolve
    # Refund: the round's held contributions void back to their owners and
    # the circle cancels.
    refund = resolve[resolve.index("IF p_decision = 'refund' THEN"):]
    assert "void_wallet_hold(r.hold_id)" in refund
    assert "SET state = 'refunded'" in refund
    # Release: recipient_defaulted refuses; non-contributors are marked
    # defaulted; the circle completes on the last round else resumes with
    # a fresh window.
    assert "RETURN 'recipient_defaulted'" in resolve
    assert "SET state = 'defaulted'" in resolve
    assert "IF v_c.current_round = v_c.member_count THEN" in resolve
    assert "round_opened_at = now()" in resolve


def test_expiry_clocks():
    expire = _fn_body(MIGRATION, "expire_stale_savings")
    # The expirer refuses outright without the settlement gate.
    assert "RAISE EXCEPTION 'settlement gate required (AMD-SAV-05)'" in expire
    # 168 h ghost-cancel on open circles; the cadence-window escalation.
    assert "interval '168 hours'" in expire
    assert "SET state = 'cancelled', cancelled_at = now()" in expire
    assert re.search(r"round_opened_at < now\(\) - CASE c\.cadence", expire)
    assert "interval '7 days'" in expire
    assert "interval '31 days'" in expire
    assert "SET state = 'disputed', disputed_at = now()" in expire


def test_dsar_export_and_reconciliation_carry_savings():
    dsar = _fn_body(MIGRATION, "dsar_export")
    assert "'savings'" in dsar
    for key in ("'circleId'", "'role'", "'slot'", "'memberState'",
                "'cadence'", "'capacity'", "'currentRound'",
                "'contributions'"):
        assert key in dsar, key
    recon = _fn_body(MIGRATION, "wallet_reconciliation")
    assert "'openSavingsDisputes'" in recon
    assert "'oldestSavingsDisputeSeconds'" in recon
    assert "'stuckSavingsRounds'" in recon
    # The batch-59/60/61 keys survive the redefinitions.
    assert "'openSwapDisputes'" in recon
    assert "'openServiceDisputes'" in recon
    assert "'swaps'" in dsar
    assert "'services'" in dsar


def test_grants():
    assert re.search(r"GRANT SELECT ON savings_circles, savings_memberships,"
                     r"\s+savings_contributions, savings_events"
                     r" TO presence_app", MIGRATION)
    for name, sig in (
            ("create_savings_circle", "bigint, text, smallint"),
            ("join_savings_circle", "uuid"),
            ("start_savings_circle", "uuid"),
            ("contribute_savings_round", "uuid"),
            ("settle_savings_round", "uuid"),
            ("dispute_savings_circle", "uuid"),
            ("resolve_savings_circle", "uuid, text"),
            ("expire_stale_savings", "")):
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
    assert "SAVINGS_MAX_CONTRIBUTION_MINOR = 5_000_000" in EDGE_SAVINGS
    assert "SAVINGS_MIN_CAPACITY = 2" in EDGE_SAVINGS
    assert "SAVINGS_MAX_CAPACITY = 24" in EDGE_SAVINGS
    assert "SAVINGS_START_TTL_SECONDS = 604_800" in EDGE_SAVINGS
    assert "SAVINGS_WEEKLY_ROUND_SECONDS = 604_800" in EDGE_SAVINGS
    assert "SAVINGS_MONTHLY_ROUND_SECONDS = 2_678_400" in EDGE_SAVINGS
    assert 'SAVINGS_CURRENCY = "NGN"' in EDGE_SAVINGS
    assert '"weekly", "monthly"' in EDGE_SAVINGS
    assert '"open", "active", "completed", "cancelled", "disputed"' \
        in EDGE_SAVINGS


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/savings/circles"',
        '"/v1/savings/circles/mine"',
        '"/v1/savings/circles/open"',
        '"/v1/savings/circles/:circleId"',
        '"/v1/savings/circles/:circleId/join"',
        '"/v1/savings/circles/:circleId/start"',
        '"/v1/savings/circles/:circleId/contribute"',
        '"/v1/savings/circles/:circleId/settle"',
        '"/v1/savings/circles/:circleId/dispute"',
        '"/v1/moderation/savings/disputed"',
        '"/v1/moderation/savings/:circleId/resolve"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — the three value-touching
    # routes (contribute, settle, resolve); create/join/start/dispute and
    # the reads ride withRls.
    assert EDGE_ROUTES.count("withSettlement(") == 3
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # The moderation resolve requires the moderator role AND the rail.
    resolve = EDGE_ROUTES[EDGE_ROUTES.index("/v1/moderation/savings/:circleId/resolve"):]
    assert "requireModerator" in resolve
    assert '"app.moderator"' in resolve
    # Registered in the app and gated under the savings vertical.
    assert 'import { registerSavingsRoutes } from "./routes/savings.js"' \
        in EDGE_APP
    assert "registerSavingsRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/savings(\\/|$)/, "savings"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    assert "keys.length !== 3" in EDGE_SAVINGS
    assert "keys.length !== 1" in EDGE_SAVINGS
    # The create parser pins the ceiling and the capacity bounds.
    assert "SAVINGS_MAX_CONTRIBUTION_MINOR" in EDGE_SAVINGS
    assert "SAVINGS_MAX_CAPACITY" in EDGE_SAVINGS
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_SAVINGS.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_savings_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; this
    # batch lands the first feature surface — the mirrors must not move.
    assert '{"/v1/savings", VerticalSavings}' in GO
    assert '("/v1/savings", Vertical::Savings)' in RUST
    assert '("/v1/savings", "savings")' in PYREF
    assert '("savings", False, True, False, True, 90)' in PYREF
    assert "[CatalogueEntry; 22]" in RUST
    assert "[(&str, Vertical); 31]" in RUST


# ------------------------------------------------------------------ client ---

def test_client_mirrors_and_copy():
    assert "SAVINGS_MAX_CONTRIBUTION_MINOR = 5_000_000" in CLIENT
    assert "SAVINGS_MAX_CAPACITY = 24" in CLIENT
    assert "SAVINGS_WEEKLY_ROUND_SECONDS = 604_800" in CLIENT
    assert "SAVINGS_MONTHLY_ROUND_SECONDS = 2_678_400" in CLIENT
    assert 'SAVINGS_CURRENCY = "NGN"' in CLIENT
    # The wire parsers refuse any smuggled field — exact key counts.
    for count in ("15", "8", "5", "4"):
        assert f"keys.length !== {count}" in CLIENT
    # The transition table mirrors the guard.
    assert '["open", "active"]' in CLIENT
    assert '["disputed", "completed"]' in CLIENT
    for key in ("ui.savings.title", "ui.savings.create", "ui.savings.join",
                "ui.savings.start", "ui.savings.contribute",
                "ui.savings.settle", "ui.savings.dispute",
                "ui.savings.circle.state.disputed"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/savings/circles",
        "/v1/savings/circles/mine",
        "/v1/savings/circles/open",
        "/v1/savings/circles/{circleId}",
        "/v1/savings/circles/{circleId}/join",
        "/v1/savings/circles/{circleId}/start",
        "/v1/savings/circles/{circleId}/contribute",
        "/v1/savings/circles/{circleId}/settle",
        "/v1/savings/circles/{circleId}/dispute",
        "/v1/moderation/savings/disputed",
        "/v1/moderation/savings/{circleId}/resolve",
    ):
        assert path in paths, path
    # Seven POSTs: create, join, start, contribute, settle, dispute,
    # resolve. Four GETs: mine, open, one, the moderation queue.
    sav_paths = [p for p in paths if p.startswith("/v1/savings")
                 or p.startswith("/v1/moderation/savings")]
    posts = sum(1 for p in sav_paths if "post" in paths[p])
    assert posts == 7
    gets = sum(1 for p in sav_paths if "get" in paths[p])
    assert gets == 4
    # The create schema is closed and pins the bounds.
    schema = paths["/v1/savings/circles"]["post"]["requestBody"]["content"][
        "application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {"contributionMinor", "cadence",
                                       "capacity"}
    assert schema["properties"]["contributionMinor"]["maximum"] == 5000000
    assert schema["properties"]["capacity"]["minimum"] == 2
    assert schema["properties"]["capacity"]["maximum"] == 24
    assert schema["properties"]["cadence"]["enum"] == ["weekly", "monthly"]
    # The resolve schema is closed with the two decisions.
    resolve = paths["/v1/moderation/savings/{circleId}/resolve"]["post"][
        "requestBody"]["content"]["application/json"]["schema"]
    assert resolve["additionalProperties"] is False
    assert resolve["properties"]["decision"]["enum"] == ["refund", "release"]


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components window
    # grew to 29 with batch 70, then by exactly the seven batch-72 savings
    # POSTs — create, join, start, contribute, settle, dispute, resolve
    # (29 → 36) — and by exactly the nineteen batch-73 estates POSTs
    # (36 → 55).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    # Batch 74 re-bounds: the 8 lending POSTs land in the same
    # window, 55 -> 63 (batch 74 pins them separately).
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 108


def test_every_savings_openapi_post_declares_idempotency():
    # The savings block lands between the batch-61 services block and the
    # batch-73 estates block; the window ends at the first estates path
    # (batch 73 pins its own nineteen POSTs separately).
    start = OPENAPI.index("  /v1/savings/circles:")
    section = OPENAPI[start:OPENAPI.index("  /v1/estates:", start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    assert len(posts) == 7  # create, join, start, contribute, settle,
                            # dispute, moderation resolve
    misses = []
    for i, s in enumerate(posts):
        end = posts[i + 1] if i + 1 < len(posts) else len(section)
        if "IdempotencyKey" not in section[s:end]:
            heading = section[:s].rsplit("\n  /v1/", 1)[-1].splitlines()[0]
            misses.append(heading)
    assert misses == [], misses


# ------------------------------------------------------------------ deploy ---

def test_migration_rides_both_initdb_mounts():
    assert "/docker-entrypoint-initdb.d/44_savings.sql:ro" in COMPOSE
    assert "../db/migrations/0042_savings.sql" in COMPOSE
    assert "--from-file=44_savings.sql=db/migrations/0042_savings.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-SAV-01..06" in UX_DOC
    assert "savings" in UX_DOC.lower()
    assert "ghost clock" in UX_DOC
