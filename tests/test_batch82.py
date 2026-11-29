"""Batch 82 invariants — adult, the adult-services vertical
(SRS Addendum 001, AMD-ADT-01..06):

  AMD-ADT-01  the provider directory: adult_providers pins the
              provider, a governed category vocabulary
              (companionship, massage_wellness, entertainment,
              other), a rate (1..2,000,000 minor NGN — a session,
              not a retainer), a slot length (30..240 minutes),
              currency NGN — and NO free text of any kind: no
              headline, no description, no notes anywhere; a
              listing is vocabulary, a rate and a duration.
              Created active, may only deactivate — never deleted,
              terms immutable; deactivating stops new bookings but
              never strands a live session. One ACTIVE listing per
              provider (partial unique).
  AMD-ADT-02  the session IS the escrow: adult_sessions pins the
              listing, the client, the agreed rate snapshot, the
              slot and a UNIQUE escrow_id back-reference — and NO
              free text of any kind (the only content is a
              timestamp). book_adult_session composes create_escrow
              with the rate as the single milestone, atomically,
              settlement-gated, re-proving KYC, age AND the
              default-OFF opt-in on BOTH sides; refuses
              provider_inactive, self_booking, blocked,
              invalid_slot (1 h..30 d ahead), slot_unavailable (no
              overlap over the provider's live sessions) and
              duplicate_booking (one live booking per client per
              provider, DB-enforced).
  AMD-ADT-03  the session cadence: the provider confirms (stopping
              the ghost clock, moving no value — NOT gated); the
              provider declines — the escrow walks active ->
              disputed -> refunded inside the call
              (settlement-gated); the client completes —
              complete_adult_session delegates to
              release_escrow_milestone; the single release
              completes the escrow and the session together.
  AMD-ADT-04  disputes and resolution: either party disputes a live
              session — never gated; resolve_adult_session delegates
              to resolve_escrow so the AMD-ESC-01 four-eyes gate
              applies unchanged above 1,000,000 minor; the
              propagation block resolves the session identically on
              the direct and the approved paths — refund cancels,
              release completes.
  AMD-ADT-05  the lifecycle clocks: expire_stale_adult_sessions
              RAISES without the settlement gate; a requested
              session whose slot has passed walks the escrow
              active -> disputed -> refunded and is declined by the
              clock; a confirmed session 72 hours past its slot
              escalates to disputed, the escrow escalating with it.
  AMD-ADT-06  the record: adult_log append-only; the directory
              RLS-INVISIBLE to non-opted-in members (active
              listings visible only where
              vertical_enabled('adult')), everything past active
              party-only; sessions client-or-provider-or-moderator;
              the DSAR export gains the 'adult' key (booking
              metadata only — by design there is no adult content
              to export) and reconciliation gains openAdultDisputes,
              oldestAdultDisputeSeconds and stuckAdultSessions.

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
CATALOGUE = (ROOT / "db/migrations/0041_vertical_expansion.sql").read_text()
MIGRATION = (ROOT / "db/migrations/0052_adult.sql").read_text()
EDGE_ADULT = (EDGE / "src/adult.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/adult.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/adult.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/adult.md").read_text()

PUBLIC_DEFINERS = (
    "create_adult_provider", "deactivate_adult_provider",
    "book_adult_session", "confirm_adult_session",
    "decline_adult_session", "complete_adult_session",
    "dispute_adult_session", "resolve_adult_session",
    "expire_stale_adult_sessions",
)

ADT_TABLES = ("adult_providers", "adult_sessions", "adult_log")


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 82 — Adult" in ADDENDUM
    for i in range(1, 7):
        assert f"AMD-ADT-0{i}" in ADDENDUM
    assert "AMD-ADT-01..06 added alongside batch 82" in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    assert "2,000,000" in ADDENDUM and "2000000" in MIGRATION
    assert "72 hours" in ADDENDUM and "interval '72 hours'" in MIGRATION
    assert "30 days" in ADDENDUM and "interval '30 days'" in MIGRATION
    # The catalogue row already exists (0041): 18+, KYC, default-OFF.
    assert "18+" in ADDENDUM
    assert "no platform fee" in ADDENDUM.lower()
    assert "no free text" in ADDENDUM.lower()


def test_catalogue_row_is_the_strict_opt_in():
    # 0041: adult is sort 200, requires_kyc AND requires_adult, and
    # default_enabled FALSE — the second deliberate opt-in after
    # investments. The parity mirrors pin the identical row.
    assert re.search(r"\('adult', 'Adult',", CATALOGUE)
    assert re.search(r"false, true, true, false, 200\)", CATALOGUE)
    assert "{VerticalAdult, false, true, true, false, 200}," in GO
    assert ("CatalogueEntry { vertical: Vertical::Adult, locked: false,"
            " requires_kyc: true, requires_adult: true,"
            " default_enabled: false, sort_order: 200 }") in RUST
    assert '("adult", False, True, True, False, 200),' in PYREF
    # The catalogue stays at 22 rows — batch 71 grew it 10 -> 22 and
    # no feature batch moves it.
    assert len(re.findall(r"\n\t\{Vertical\w+, (?:false|true),", GO)) == 22
    assert len(re.findall(
        r"\n    CatalogueEntry \{ vertical: Vertical::\w+,", RUST)) == 22
    assert len(re.findall(
        r'\n    \("\w+", (?:False|True), (?:False|True), (?:False|True),'
        r' (?:False|True), \d+\),', PYREF)) == 22


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in ADT_TABLES:
        assert f"CREATE TABLE {table} (" in MIGRATION
        assert re.search(rf"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY",
                         MIGRATION)


def test_provider_and_session_contract():
    # The provider row: the governed vocabulary, the bounds, NGN.
    assert re.search(r"CHECK \(category IN\s*\('companionship',"
                     r" 'massage_wellness',\s*'entertainment', 'other'\)\)",
                     MIGRATION)
    assert "CHECK (rate_minor BETWEEN 1 AND 2000000)" in MIGRATION
    assert "CHECK (slot_minutes BETWEEN 30 AND 240)" in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(r"CHECK \(state IN \('active', 'inactive'\)\)",
                     MIGRATION)
    # One ACTIVE listing per provider, DB-enforced.
    assert re.search(r"CREATE UNIQUE INDEX adult_providers_live_idx"
                     r"\s*\n\s*ON adult_providers \(provider\)"
                     r"\s*\n\s*WHERE state = 'active'", MIGRATION)
    # The session row: the escrow back-reference, the state machine.
    assert "escrow_id    uuid NOT NULL UNIQUE REFERENCES escrow_agreements" \
        in MIGRATION
    assert re.search(r"CHECK \(state IN \('requested', 'confirmed',"
                     r" 'completed',\s*'declined', 'cancelled',"
                     r" 'disputed'\)\)", MIGRATION)
    # One live session per client per provider, DB-enforced.
    assert re.search(r"CREATE UNIQUE INDEX adult_sessions_live_idx"
                     r"\s*\n\s*ON adult_sessions \(provider_id,"
                     r" client\)"
                     r"\s*\n\s*WHERE state IN \('requested', 'confirmed',"
                     r" 'disputed'\)", MIGRATION)


def test_schema_carries_no_free_text_anywhere():
    # AMD-ADT-06 structural: NO free text on the whole surface — the
    # provider table has no headline (health's one concession is gone)
    # and the session table is a timestamp and nothing more.
    start = MIGRATION.index("CREATE TABLE adult_providers (")
    providers = MIGRATION[start:MIGRATION.index(");", start)]
    for banned in ("headline", "description", "notes", "memo",
                   "detail", "title", "message", "comment"):
        assert banned not in providers, banned
    start = MIGRATION.index("CREATE TABLE adult_sessions (")
    sessions = MIGRATION[start:MIGRATION.index(");", start)]
    for banned in ("reason", "notes", "memo", "description",
                   "detail", "headline", "title", "message", "comment"):
        assert banned not in sessions, banned
    # The only non-key content columns are the rate snapshot and the
    # slot — a booking is a timestamp.
    for col in ("agreed_minor", "slot_start", "slot_minutes"):
        assert col in sessions


def test_transition_tables_are_guarded():
    body = _fn_body(MIGRATION, "adult_providers_guard")
    assert "adult_providers is append-only (AMD-ADT-01)" in body
    assert "provider terms are immutable (AMD-ADT-01)" in body
    assert "illegal provider transition" in body
    assert "inactive provider requires deactivated_at (AMD-ADT-01)" in body
    sbody = _fn_body(MIGRATION, "adult_sessions_guard")
    assert "adult_sessions is append-only (AMD-ADT-02)" in sbody
    assert "session terms are immutable (AMD-ADT-02)" in sbody
    assert "illegal session transition" in sbody
    assert ("confirmed session requires confirmed_at (AMD-ADT-03)"
            in sbody)
    assert ("declined session requires declined_at (AMD-ADT-03)"
            in sbody)
    assert ("disputed session requires disputed_at (AMD-ADT-04)"
            in sbody)
    assert ("completed session requires completed_at (AMD-ADT-03)"
            in sbody)
    assert ("cancelled session requires cancelled_at (AMD-ADT-04)"
            in sbody)


def test_adult_log_is_append_only():
    body = _fn_body(MIGRATION, "adult_log_guard")
    assert "adult_log is append-only (AMD-ADT-06)" in body


def test_read_rls_policies():
    # The directory is RLS-INVISIBLE to non-opted-in members.
    assert re.search(r"CREATE POLICY adult_providers_read ON"
                     r" adult_providers"
                     r"\s*\n\s*FOR SELECT USING \(\(state = 'active'"
                     r" AND vertical_enabled\('adult'\)\)"
                     r"\s*OR app_moderator\(\)\s*OR provider = app_user\(\)"
                     r" OR EXISTS", MIGRATION)
    assert re.search(r"CREATE POLICY adult_sessions_read ON"
                     r" adult_sessions"
                     r"\s*\n\s*FOR SELECT USING \(app_moderator\(\)"
                     r" OR client = app_user\(\)\s*OR EXISTS", MIGRATION)
    assert re.search(r"CREATE POLICY adult_log_read ON adult_log"
                     r"\s*\n\s*FOR SELECT USING \(app_moderator\(\)"
                     r" OR EXISTS", MIGRATION)
    # No write policies anywhere — definer-only writes.
    for m in re.finditer(r"CREATE POLICY (\w+) ON (adult_providers"
                         r"|adult_sessions|adult_log)([^;]*);",
                         MIGRATION):
        assert "FOR SELECT" in m.group(3), m.group(1)


def test_create_provider_reproves_kyc_age_and_opt_in():
    body = _fn_body(MIGRATION, "create_adult_provider")
    assert "kyc_state = 'verified'" in body
    assert "birth_year" in body
    assert "vertical_enabled('adult')" in body
    for outcome in ("forbidden", "kyc_required", "adult_required",
                    "opt_in_required", "invalid_category",
                    "invalid_rate", "invalid_slot_minutes",
                    "duplicate_listing"):
        assert f"'{outcome}'" in body, outcome
    # Listing moves no value — NOT settlement-gated.
    assert "app.transfer_settlement" not in body


def test_book_composes_the_escrow_atomically():
    body = _fn_body(MIGRATION, "book_adult_session")
    # Settlement-gated: booking is value exposure.
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in body
    # The refusal ladder, in order: the client's KYC, age and opt-in;
    # the provider, its state, the self-booking; the PROVIDER's KYC,
    # age and opt-in re-proof; the block; the slot window; the
    # overlap; the live duplicate.
    kyc = body.index("'kyc_required'")
    adult = body.index("'adult_required'")
    opt_in = body.index("'opt_in_required'")
    unknown = body.index("'unknown_provider'")
    inactive = body.index("'provider_inactive'")
    self_book = body.index("'self_booking'")
    prov_kyc = body.index("'kyc_required'", self_book)
    prov_adult = body.index("'adult_required'", prov_kyc)
    prov_opt_in = body.index("'opt_in_required'", prov_adult)
    blocked = body.index("'blocked'")
    invalid_slot = body.index("'invalid_slot'")
    overlap = body.index("'slot_unavailable'")
    duplicate = body.index("'duplicate_booking'")
    assert kyc < adult < opt_in < unknown < inactive < self_book \
        < prov_kyc < prov_adult < prov_opt_in < blocked < invalid_slot \
        < overlap < duplicate
    # KYC and age are re-proved on BOTH sides.
    assert body.count("kyc_state = 'verified'") == 2
    assert body.count("birth_year <= extract(year FROM now())::int - 18") \
        == 2
    # The caller's opt-in rides vertical_enabled; the PROVIDER's is an
    # explicit flag lookup — vertical_enabled is caller-scoped.
    assert "vertical_enabled('adult')" in body
    assert ("FROM user_vertical_flags f"
            in body)
    assert "f.vertical = 'adult'" in body
    # The slot window: one hour ahead, thirty days out.
    assert "p_slot_start < now() + interval '1 hour'" in body
    assert "p_slot_start > now() + interval '30 days'" in body
    # The overlap check rides the provider's live sessions.
    assert "slot_start" in body and "' minutes'" in body
    # The escrow composition lands atomically — the rate is the single
    # milestone.
    assert "FROM create_escrow(v_p.provider, ARRAY[v_p.rate_minor]) e;" \
        in body
    # The escrow outcome propagates; a failure never leaves a session.
    assert "v_escrow_outcome <> 'created'" in body


def test_confirm_decline_complete_cadence():
    body = _fn_body(MIGRATION, "confirm_adult_session")
    assert "v_p.provider <> v_user" in body
    # Confirming moves no value — NOT settlement-gated.
    assert "app.transfer_settlement" not in body
    assert "'confirmed'" in body and "'illegal_state'" in body
    dbody = _fn_body(MIGRATION, "decline_adult_session")
    # Declining refunds inside the call — settlement-gated.
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in dbody
    assert "v_p.provider <> v_user" in dbody
    # The escrow walks active -> disputed -> refunded.
    assert "void_wallet_hold" in dbody
    assert "'disputed'" in dbody and "'refunded'" in dbody
    assert "'declined'" in dbody
    cbody = _fn_body(MIGRATION, "complete_adult_session")
    assert "v_user <> v_s.client" in cbody
    # The delegation to the escrow engine — the single milestone.
    assert "release_escrow_milestone(v_s.escrow_id, 1::smallint)" in cbody
    assert "'completed'" in cbody


def test_dispute_and_resolve_delegate_to_the_escrow_engine():
    body = _fn_body(MIGRATION, "dispute_adult_session")
    # Always available to a live party — never settlement-gated.
    assert "app.transfer_settlement" not in body
    assert "dispute_escrow(v_s.escrow_id)" in body
    assert "v_s.state NOT IN ('requested', 'confirmed')" in body
    rbody = _fn_body(MIGRATION, "resolve_adult_session")
    assert "app_moderator()" in rbody
    assert "p_decision NOT IN ('refund', 'release')" in rbody
    assert "v_s.state <> 'disputed'" in rbody
    assert "v_out := resolve_escrow(v_s.escrow_id, p_decision)" in rbody
    # The four-eyes outcome passes straight through.
    esc = _fn_body(MIGRATION, "resolve_escrow")
    assert "approval_required" in esc
    assert "1000000" in esc
    # The AMD-ADT-04 propagation block lands on BOTH resolution paths.
    assert "AMD-ADT-04" in esc
    assert "UPDATE adult_sessions s" in esc
    assert "WHERE s.escrow_id = p_escrow AND s.state = 'disputed'" in esc
    # The propagation block sits once — and the education and health
    # blocks still ride beside it.
    assert esc.count("UPDATE adult_sessions s") == 1
    assert "UPDATE health_appointments a" in esc
    assert "UPDATE edu_enrollments n" in esc


def test_expirer_is_gated_and_walks_the_legal_path():
    body = _fn_body(MIGRATION, "expire_stale_adult_sessions")
    assert "RAISE EXCEPTION 'settlement gate required (AMD-ADT-05)'" in body
    # The ghost clock: requested, slot passed.
    assert "s.state = 'requested'" in body
    assert "s.slot_start < now()" in body
    # The escrow walks active -> disputed -> refunded; the booking is
    # declined by the clock.
    assert "'disputed'" in body and "'refunded'" in body \
        and "'declined'" in body
    # The stalled-session escalation: confirmed, 72 hours past the slot.
    assert "s.state = 'confirmed'" in body
    assert "s.slot_start < now() - interval '72 hours'" in body


def test_dsar_export_and_reconciliation_carry_adult():
    body = _fn_body(MIGRATION, "dsar_export")
    assert "'adult', COALESCE" in body
    assert body.index("'health', COALESCE") < body.index(
        "'adult', COALESCE") < body.index("'onboardingApplications'")
    for key in ("providerId", "role", "category", "rateMinor",
                "slotMinutes", "currency", "state",
                "sessionId", "client", "agreedMinor", "slotStart",
                "confirmedAt", "declinedAt", "disputedAt",
                "completedAt", "cancelledAt"):
        assert f"'{key}'" in body, key
    for earlier in ("savings", "estates", "lending", "insurance",
                    "events", "jobs", "utilities", "investments",
                    "education", "health", "whatsapp"):
        assert f"'{earlier}'" in body, earlier
    recon = _fn_body(MIGRATION, "wallet_reconciliation")
    for key in ("openAdultDisputes", "oldestAdultDisputeSeconds",
                "stuckAdultSessions"):
        assert f"'{key}'" in recon, key
    assert recon.index("'stuckHealthAppointments'") < recon.index(
        "'openAdultDisputes'")
    for earlier in ("openHealthDisputes", "openEducationDisputes",
                    "pendingInvestments", "stuckInvestments"):
        assert f"'{earlier}'" in recon, earlier
    # Exactly one reconciliation definition — the adult-augmented one.
    assert MIGRATION.count(
        "CREATE OR REPLACE FUNCTION wallet_reconciliation()") == 1


def test_grants():
    assert re.search(r"GRANT SELECT ON adult_providers,"
                     r" adult_sessions, adult_log\s+TO presence_app",
                     MIGRATION)
    for name, sig in (
            ("create_adult_provider", "text, bigint, smallint"),
            ("deactivate_adult_provider", "uuid"),
            ("book_adult_session", "uuid, timestamptz"),
            ("confirm_adult_session", "uuid"),
            ("decline_adult_session", "uuid"),
            ("complete_adult_session", "uuid"),
            ("dispute_adult_session", "uuid"),
            ("resolve_adult_session", "uuid, text"),
            ("expire_stale_adult_sessions", "")):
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
    assert "PROVIDER_MAX_RATE_MINOR = 2_000_000" in EDGE_ADULT
    assert "SLOT_MIN_MINUTES = 30" in EDGE_ADULT
    assert "SLOT_MAX_MINUTES = 240" in EDGE_ADULT
    assert "BOOKING_MIN_LEAD_SECONDS = 3_600" in EDGE_ADULT
    assert "BOOKING_MAX_LEAD_SECONDS = 2_592_000" in EDGE_ADULT
    assert "SESSION_STALE_SECONDS = 259_200" in EDGE_ADULT
    assert 'PROVIDER_CURRENCY = "NGN"' in EDGE_ADULT
    assert '"active", "inactive"' in EDGE_ADULT
    assert ('"requested", "confirmed", "completed", "declined",'
            ' "cancelled",' in EDGE_ADULT)
    assert ('"companionship", "massage_wellness", "entertainment",'
            ' "other",' in EDGE_ADULT)


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/adult/providers"',
        '"/v1/adult/providers/active"',
        '"/v1/adult/providers/mine"',
        '"/v1/adult/providers/:providerId"',
        '"/v1/adult/providers/:providerId/deactivate"',
        '"/v1/adult/providers/:providerId/sessions"',
        '"/v1/adult/sessions/mine"',
        '"/v1/adult/sessions/:sessionId"',
        '"/v1/adult/sessions/:sessionId/confirm"',
        '"/v1/adult/sessions/:sessionId/decline"',
        '"/v1/adult/sessions/:sessionId/complete"',
        '"/v1/adult/sessions/:sessionId/dispute"',
        '"/v1/moderation/adult/disputed"',
        '"/v1/moderation/adult/sessions/:sessionId/resolve"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — exactly four routes
    # (book, decline, complete, resolve); the directory, confirm and
    # dispute move none.
    assert EDGE_ROUTES.count("withSettlement(") == 4
    # The moderation resolve runs under the moderator GUC.
    assert '"app.moderator"' in EDGE_ROUTES
    assert EDGE_ROUTES.count("preHandler: requireModerator") == 2
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the adult vertical.
    assert 'import { registerAdultRoutes } from "./routes/adult.js"' \
        in EDGE_APP
    assert "registerAdultRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/adult(\\/|$)/, "adult"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    assert "keys.length !== 3" in EDGE_ADULT
    assert "keys.length !== 1" in EDGE_ADULT
    # The parser pins the ceiling and the category vocabulary.
    assert "PROVIDER_MAX_RATE_MINOR" in EDGE_ADULT
    assert "CATEGORIES" in EDGE_ADULT
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b",
                         EDGE_ADULT.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_adult_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows;
    # batch 82 lands the twelfth and last feature surface — the mirrors
    # must not move.
    assert '{"/v1/adult", VerticalAdult}' in GO
    assert '("/v1/adult", Vertical::Adult)' in RUST
    assert '("/v1/adult", "adult")' in PYREF


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "PROVIDER_MAX_RATE_MINOR = 2_000_000" in CLIENT
    assert "SESSION_STALE_SECONDS = 259_200" in CLIENT
    assert "BOOKING_MIN_LEAD_SECONDS = 3_600" in CLIENT
    assert '["active", "inactive"],' in CLIENT
    assert '["requested", "confirmed"],' in CLIENT
    assert '["requested", "declined"],' in CLIENT
    assert '["confirmed", "completed"],' in CLIENT
    assert '["disputed", "completed"],' in CLIENT
    # Fail-closed wire parsers with exact key counts.
    for count in ("9", "14", "7"):
        assert f"keys.length !== {count}" in CLIENT
    # The booking-window projection mirrors the definer's clock.
    assert "BOOKING_MAX_LEAD_SECONDS" in CLIENT
    for key in ("ui.adult.title",
                "ui.adult.book",
                "ui.adult.privacy",
                "ui.adult.adult-required",
                "ui.adult.opt-in-required",
                "ui.adult.state.active",
                "ui.adult.state.inactive",
                "ui.adult.session.state.requested",
                "ui.adult.session.state.confirmed",
                "ui.adult.session.state.completed",
                "ui.adult.session.state.declined",
                "ui.adult.session.state.cancelled",
                "ui.adult.session.state.disputed",
                "ui.adult.category.companionship",
                "ui.adult.category.massage_wellness",
                "ui.adult.category.other"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/adult/providers",
        "/v1/adult/providers/active",
        "/v1/adult/providers/mine",
        "/v1/adult/providers/{providerId}",
        "/v1/adult/providers/{providerId}/deactivate",
        "/v1/adult/providers/{providerId}/sessions",
        "/v1/adult/sessions/mine",
        "/v1/adult/sessions/{sessionId}",
        "/v1/adult/sessions/{sessionId}/confirm",
        "/v1/adult/sessions/{sessionId}/decline",
        "/v1/adult/sessions/{sessionId}/complete",
        "/v1/adult/sessions/{sessionId}/dispute",
        "/v1/moderation/adult/disputed",
        "/v1/moderation/adult/sessions/{sessionId}/resolve",
    ):
        assert path in paths, path
    # Eight POSTs: create, deactivate, book, confirm, decline,
    # complete, dispute, resolve. Six GETs: the directory, my
    # listings, one listing, my sessions, one session, the
    # moderation queue.
    adt_paths = [p for p in paths
                 if p.startswith(("/v1/adult",
                                  "/v1/moderation/adult"))]
    assert len(adt_paths) == 14
    posts = sum(1 for p in adt_paths if "post" in paths[p])
    assert posts == 8
    gets = sum(1 for p in adt_paths if "get" in paths[p])
    assert gets == 6
    # The create-provider schema is closed and pins the bounds.
    schema = paths["/v1/adult/providers"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {"category", "rateMinor",
                                       "slotMinutes"}
    assert schema["properties"]["rateMinor"]["maximum"] == 2000000
    assert schema["properties"]["slotMinutes"]["maximum"] == 240
    # The booking body is exactly one key — a timestamp (AMD-ADT-06).
    book = paths["/v1/adult/providers/{providerId}/sessions"][
        "post"]["requestBody"]["content"]["application/json"]["schema"]
    assert book["additionalProperties"] is False
    assert set(book["required"]) == {"slotStart"}
    assert set(book["properties"]) == {"slotStart"}


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components
    # window grew to 29 with batch 70, then by exactly the seven
    # batch-72 savings POSTs, the nineteen batch-73 estates POSTs, the
    # eight batch-74 lending POSTs, the eight batch-75 insurance
    # POSTs, the seven batch-76 events POSTs, the seven batch-77 jobs
    # POSTs, the four batch-78 utilities POSTs, the four batch-79
    # investments POSTs, the seven batch-80 education POSTs, the
    # eight batch-81 health POSTs and the eight batch-82 adult POSTs
    # (36 -> 55 -> 63 -> 71 -> 78 -> 85 -> 89 -> 93 -> 100 -> 108 -> 116).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 116


def test_every_adult_openapi_post_declares_idempotency():
    # The adult block lands between the batch-81 health block and the
    # batch-62 onboarding paths; the window ends at the first
    # onboarding path.
    start = OPENAPI.index("  /v1/adult/providers:")
    section = OPENAPI[start:OPENAPI.index("  /v1/account/onboarding:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    # create, deactivate, book, confirm, decline, complete, dispute,
    # resolve
    assert len(posts) == 8
    misses = []
    for i, s in enumerate(posts):
        end = posts[i + 1] if i + 1 < len(posts) else len(section)
        if "IdempotencyKey" not in section[s:end]:
            heading = section[:s].rsplit("\n  /v1/", 1)[-1].splitlines()[0]
            misses.append(heading)
    assert misses == [], misses


# ------------------------------------------------------------------ deploy ---

def test_migration_rides_both_initdb_mounts():
    assert "/docker-entrypoint-initdb.d/54_adult.sql:ro" in COMPOSE
    assert "../db/migrations/0052_adult.sql" in COMPOSE
    assert "--from-file=54_adult.sql=db/migrations/0052_adult.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-ADT-01..06" in UX_DOC
    assert "adult" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
