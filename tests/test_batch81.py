"""Batch 81 invariants — health, the health vertical
(SRS Addendum 001, AMD-HEA-01..06):

  AMD-HEA-01  the provider directory: health_providers pins the
              clinician, a 1..120-character headline (the only free
              text on the whole surface), a governed specialty
              (general_practice, mental_health, sexual_health,
              dermatology, nutrition, physiotherapy, other), a
              consultation fee (1..2,000,000 minor NGN — a visit,
              not a procedure), a slot length (15..120 minutes),
              currency NGN. Created active, may only deactivate —
              never deleted, terms immutable; deactivating stops new
              bookings but never strands a live appointment. One
              ACTIVE listing per clinician (partial unique).
  AMD-HEA-02  the appointment IS the escrow — privacy-hardened by
              schema (AMD-VXT-03): health_appointments pins the
              provider, the patient, the agreed fee snapshot, the
              slot and a UNIQUE escrow_id back-reference — and NO
              free text of any kind (no reason, no symptoms, no
              notes; the only content is a timestamp).
              book_appointment composes create_escrow with the fee as
              the single milestone, atomically, settlement-gated,
              re-proving KYC AND age on BOTH sides; refuses
              provider_inactive, self_booking, blocked, invalid_slot
              (1 h..30 d ahead), slot_unavailable (no overlap over
              the clinician's live appointments) and
              duplicate_booking (one live booking per patient per
              provider, DB-enforced).
  AMD-HEA-03  the visit cadence: the clinician confirms (stopping
              the ghost clock, moving no value — NOT gated); the
              clinician declines — the escrow walks active ->
              disputed -> refunded inside the call (settlement-gated);
              the patient completes — complete_appointment delegates
              to release_escrow_milestone; the single release
              completes the escrow and the appointment together.
  AMD-HEA-04  disputes and resolution: either party disputes a live
              appointment — never gated; resolve_appointment delegates
              to resolve_escrow so the AMD-ESC-01 four-eyes gate
              applies unchanged above 1,000,000 minor; the
              propagation block resolves the appointment identically
              on the direct and the approved paths — refund cancels,
              release completes.
  AMD-HEA-05  the lifecycle clocks: expire_stale_appointments RAISES
              without the settlement gate; a requested appointment
              whose slot has passed walks the escrow active ->
              disputed -> refunded and is declined by the clock; a
              confirmed appointment 72 hours past its slot escalates
              to disputed, the escrow escalating with it.
  AMD-HEA-06  the record: health_log append-only; active listings
              discoverable, inactive party-only; appointments
              patient-or-clinician-or-moderator; the DSAR export
              gains the 'health' key (booking metadata only — by
              design there is no health data to export) and
              reconciliation gains openHealthDisputes,
              oldestHealthDisputeSeconds and
              stuckHealthAppointments.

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
MIGRATION = (ROOT / "db/migrations/0051_health.sql").read_text()
EDGE_HEALTH = (EDGE / "src/health.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/health.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/health.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/health.md").read_text()

PUBLIC_DEFINERS = (
    "create_health_provider", "deactivate_health_provider",
    "book_appointment", "confirm_appointment", "decline_appointment",
    "complete_appointment", "dispute_appointment",
    "resolve_appointment", "expire_stale_appointments",
)

HEA_TABLES = ("health_providers", "health_appointments", "health_log")


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 81 — Health" in ADDENDUM
    for i in range(1, 7):
        assert f"AMD-HEA-0{i}" in ADDENDUM
    assert "AMD-HEA-01..06 added alongside batch 81" in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    assert "2,000,000" in ADDENDUM and "2000000" in MIGRATION
    assert "72 hours" in ADDENDUM and "interval '72 hours'" in MIGRATION
    assert "30 days" in ADDENDUM and "interval '30 days'" in MIGRATION
    # The catalogue row already exists (0041): 18+, KYC, default-ON.
    assert "18+" in ADDENDUM
    assert "no platform fee" in ADDENDUM.lower()
    assert "no medical records" in ADDENDUM.lower()


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in HEA_TABLES:
        assert f"CREATE TABLE {table} (" in MIGRATION
        assert re.search(rf"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY",
                         MIGRATION)


def test_provider_and_appointment_contract():
    # The provider row.
    assert "CHECK (char_length(headline) BETWEEN 1 AND 120)" in MIGRATION
    assert re.search(r"CHECK \(specialty IN\s*\('general_practice',"
                     r" 'mental_health', 'sexual_health',\s*'dermatology',"
                     r" 'nutrition', 'physiotherapy',\s*'other'\)\)",
                     MIGRATION)
    assert "CHECK (fee_minor BETWEEN 1 AND 2000000)" in MIGRATION
    assert "CHECK (slot_minutes BETWEEN 15 AND 120)" in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(r"CHECK \(state IN \('active', 'inactive'\)\)",
                     MIGRATION)
    # One ACTIVE listing per clinician, DB-enforced.
    assert re.search(r"CREATE UNIQUE INDEX health_providers_live_idx"
                     r"\s*\n\s*ON health_providers \(clinician\)"
                     r"\s*\n\s*WHERE state = 'active'", MIGRATION)
    # The appointment row: the escrow back-reference, the state machine.
    assert "escrow_id    uuid NOT NULL UNIQUE REFERENCES escrow_agreements" \
        in MIGRATION
    assert re.search(r"CHECK \(state IN \('requested', 'confirmed',"
                     r" 'completed',\s*'declined', 'cancelled',"
                     r" 'disputed'\)\)", MIGRATION)
    # One live appointment per patient per provider, DB-enforced.
    assert re.search(r"CREATE UNIQUE INDEX health_appointments_live_idx"
                     r"\s*\n\s*ON health_appointments \(provider_id,"
                     r" patient\)"
                     r"\s*\n\s*WHERE state IN \('requested', 'confirmed',"
                     r" 'disputed'\)", MIGRATION)


def test_appointment_schema_is_privacy_hardened():
    # AMD-VXT-03 structural: the appointment table carries NO free
    # text of any kind — no reason, no symptoms, no notes.
    start = MIGRATION.index("CREATE TABLE health_appointments (")
    table = MIGRATION[start:MIGRATION.index(");", start)]
    for banned in ("reason", "symptom", "notes", "memo", "description",
                   "detail", "complaint", "diagnosis"):
        assert banned not in table, banned
    # The only non-key content columns are the fee snapshot and the
    # slot — a booking is a timestamp.
    for col in ("agreed_minor", "slot_start", "slot_minutes"):
        assert col in table


def test_transition_tables_are_guarded():
    body = _fn_body(MIGRATION, "health_providers_guard")
    assert "health_providers is append-only (AMD-HEA-01)" in body
    assert "provider terms are immutable (AMD-HEA-01)" in body
    assert "illegal provider transition" in body
    assert "inactive provider requires deactivated_at (AMD-HEA-01)" in body
    abody = _fn_body(MIGRATION, "health_appointments_guard")
    assert "health_appointments is append-only (AMD-HEA-02)" in abody
    assert "appointment terms are immutable (AMD-HEA-02)" in abody
    assert "illegal appointment transition" in abody
    assert ("confirmed appointment requires confirmed_at (AMD-HEA-03)"
            in abody)
    assert ("declined appointment requires declined_at (AMD-HEA-03)"
            in abody)
    assert ("disputed appointment requires disputed_at (AMD-HEA-04)"
            in abody)
    assert ("completed appointment requires completed_at (AMD-HEA-03)"
            in abody)
    assert ("cancelled appointment requires cancelled_at (AMD-HEA-04)"
            in abody)


def test_health_log_is_append_only():
    body = _fn_body(MIGRATION, "health_log_guard")
    assert "health_log is append-only (AMD-HEA-06)" in body


def test_read_rls_policies():
    assert re.search(r"CREATE POLICY health_providers_read ON"
                     r" health_providers"
                     r"\s*\n\s*FOR SELECT USING \(state = 'active'"
                     r" OR app_moderator\(\)\s*OR clinician = app_user\(\)"
                     r" OR EXISTS", MIGRATION)
    assert re.search(r"CREATE POLICY health_appointments_read ON"
                     r" health_appointments"
                     r"\s*\n\s*FOR SELECT USING \(app_moderator\(\)"
                     r" OR patient = app_user\(\)\s*OR EXISTS", MIGRATION)
    assert re.search(r"CREATE POLICY health_log_read ON health_log"
                     r"\s*\n\s*FOR SELECT USING \(app_moderator\(\)"
                     r" OR EXISTS", MIGRATION)
    # No write policies anywhere — definer-only writes.
    for m in re.finditer(r"CREATE POLICY (\w+) ON (health_providers"
                         r"|health_appointments|health_log)([^;]*);",
                         MIGRATION):
        assert "FOR SELECT" in m.group(3), m.group(1)


def test_create_provider_reproves_kyc_and_age():
    body = _fn_body(MIGRATION, "create_health_provider")
    assert "kyc_state = 'verified'" in body
    assert "birth_year" in body
    for outcome in ("forbidden", "kyc_required", "adult_required",
                    "invalid_headline", "invalid_specialty",
                    "invalid_fee", "invalid_slot_minutes",
                    "duplicate_listing"):
        assert f"'{outcome}'" in body, outcome
    # Listing moves no value — NOT settlement-gated.
    assert "app.transfer_settlement" not in body


def test_book_composes_the_escrow_atomically():
    body = _fn_body(MIGRATION, "book_appointment")
    # Settlement-gated: booking is value exposure.
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in body
    # The refusal ladder, in order: the patient's KYC then age, the
    # provider, its state, the self-booking, the CLINICIAN's KYC and
    # age re-proof, the block, the slot window, the overlap, the live
    # duplicate.
    kyc = body.index("'kyc_required'")
    adult = body.index("'adult_required'")
    unknown = body.index("'unknown_provider'")
    inactive = body.index("'provider_inactive'")
    self_book = body.index("'self_booking'")
    clin_kyc = body.index("'kyc_required'", self_book)
    clin_adult = body.index("'adult_required'", clin_kyc)
    blocked = body.index("'blocked'")
    invalid_slot = body.index("'invalid_slot'")
    overlap = body.index("'slot_unavailable'")
    duplicate = body.index("'duplicate_booking'")
    assert kyc < adult < unknown < inactive < self_book < clin_kyc \
        < clin_adult < blocked < invalid_slot < overlap < duplicate
    # KYC and age are re-proved on BOTH sides.
    assert body.count("kyc_state = 'verified'") == 2
    assert body.count("birth_year <= extract(year FROM now())::int - 18") \
        == 2
    # The slot window: one hour ahead, thirty days out.
    assert "p_slot_start < now() + interval '1 hour'" in body
    assert "p_slot_start > now() + interval '30 days'" in body
    # The overlap check rides the clinician's live appointments.
    assert "slot_start" in body and "' minutes'" in body
    # The escrow composition lands atomically — the fee is the single
    # milestone.
    assert "FROM create_escrow(v_p.clinician, ARRAY[v_p.fee_minor]) e;" \
        in body
    # The escrow outcome propagates; a failure never leaves an
    # appointment.
    assert "v_escrow_outcome <> 'created'" in body


def test_confirm_decline_complete_cadence():
    body = _fn_body(MIGRATION, "confirm_appointment")
    assert "v_p.clinician <> v_user" in body
    # Confirming moves no value — NOT settlement-gated.
    assert "app.transfer_settlement" not in body
    assert "'confirmed'" in body and "'illegal_state'" in body
    dbody = _fn_body(MIGRATION, "decline_appointment")
    # Declining refunds inside the call — settlement-gated.
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in dbody
    assert "v_p.clinician <> v_user" in dbody
    # The escrow walks active -> disputed -> refunded.
    assert "void_wallet_hold" in dbody
    assert "'disputed'" in dbody and "'refunded'" in dbody
    assert "'declined'" in dbody
    cbody = _fn_body(MIGRATION, "complete_appointment")
    assert "v_user <> v_a.patient" in cbody
    # The delegation to the escrow engine — the single milestone.
    assert "release_escrow_milestone(v_a.escrow_id, 1::smallint)" in cbody
    assert "'completed'" in cbody


def test_dispute_and_resolve_delegate_to_the_escrow_engine():
    body = _fn_body(MIGRATION, "dispute_appointment")
    # Always available to a live party — never settlement-gated.
    assert "app.transfer_settlement" not in body
    assert "dispute_escrow(v_a.escrow_id)" in body
    assert "v_a.state NOT IN ('requested', 'confirmed')" in body
    rbody = _fn_body(MIGRATION, "resolve_appointment")
    assert "app_moderator()" in rbody
    assert "p_decision NOT IN ('refund', 'release')" in rbody
    assert "v_a.state <> 'disputed'" in rbody
    assert "v_out := resolve_escrow(v_a.escrow_id, p_decision)" in rbody
    # The four-eyes outcome passes straight through.
    esc = _fn_body(MIGRATION, "resolve_escrow")
    assert "approval_required" in esc
    assert "1000000" in esc
    # The AMD-HEA-04 propagation block lands on BOTH resolution paths.
    assert "AMD-HEA-04" in esc
    assert "UPDATE health_appointments a" in esc
    assert "WHERE a.escrow_id = p_escrow AND a.state = 'disputed'" in esc
    # The propagation block sits before the audit write, once — and the
    # education block still rides beside it.
    assert esc.count("UPDATE health_appointments a") == 1
    assert "UPDATE edu_enrollments n" in esc


def test_expirer_is_gated_and_walks_the_legal_path():
    body = _fn_body(MIGRATION, "expire_stale_appointments")
    assert "RAISE EXCEPTION 'settlement gate required (AMD-HEA-05)'" in body
    # The ghost clock: requested, slot passed.
    assert "a.state = 'requested'" in body
    assert "a.slot_start < now()" in body
    # The escrow walks active -> disputed -> refunded; the booking is
    # declined by the clock.
    assert "'disputed'" in body and "'refunded'" in body \
        and "'declined'" in body
    # The stalled-visit escalation: confirmed, 72 hours past the slot.
    assert "a.state = 'confirmed'" in body
    assert "a.slot_start < now() - interval '72 hours'" in body


def test_dsar_export_and_reconciliation_carry_health():
    body = _fn_body(MIGRATION, "dsar_export")
    assert "'health', COALESCE" in body
    assert body.index("'education', COALESCE") < body.index(
        "'health', COALESCE") < body.index("'onboardingApplications'")
    for key in ("providerId", "role", "headline", "specialty",
                "feeMinor", "slotMinutes", "currency", "state",
                "appointmentId", "agreedMinor", "slotStart",
                "confirmedAt", "declinedAt", "disputedAt",
                "completedAt", "cancelledAt"):
        assert f"'{key}'" in body, key
    for earlier in ("savings", "estates", "lending", "insurance",
                    "events", "jobs", "utilities", "investments",
                    "education", "whatsapp"):
        assert f"'{earlier}'" in body, earlier
    recon = _fn_body(MIGRATION, "wallet_reconciliation")
    for key in ("openHealthDisputes", "oldestHealthDisputeSeconds",
                "stuckHealthAppointments"):
        assert f"'{key}'" in recon, key
    assert recon.index("'stuckEducationEnrollments'") < recon.index(
        "'openHealthDisputes'")
    for earlier in ("openEducationDisputes", "pendingInvestments",
                    "stuckInvestments"):
        assert f"'{earlier}'" in recon, earlier


def test_grants():
    assert re.search(r"GRANT SELECT ON health_providers,"
                     r" health_appointments,\s+health_log\s+TO presence_app",
                     MIGRATION)
    for name, sig in (
            ("create_health_provider", "text, text, bigint, smallint"),
            ("deactivate_health_provider", "uuid"),
            ("book_appointment", "uuid, timestamptz"),
            ("confirm_appointment", "uuid"),
            ("decline_appointment", "uuid"),
            ("complete_appointment", "uuid"),
            ("dispute_appointment", "uuid"),
            ("resolve_appointment", "uuid, text"),
            ("expire_stale_appointments", "")):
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
    assert "PROVIDER_MAX_FEE_MINOR = 2_000_000" in EDGE_HEALTH
    assert "SLOT_MIN_MINUTES = 15" in EDGE_HEALTH
    assert "SLOT_MAX_MINUTES = 120" in EDGE_HEALTH
    assert "BOOKING_MIN_LEAD_SECONDS = 3_600" in EDGE_HEALTH
    assert "BOOKING_MAX_LEAD_SECONDS = 2_592_000" in EDGE_HEALTH
    assert "APPOINTMENT_STALE_SECONDS = 259_200" in EDGE_HEALTH
    assert 'PROVIDER_CURRENCY = "NGN"' in EDGE_HEALTH
    assert '"active", "inactive"' in EDGE_HEALTH
    assert ('"requested", "confirmed", "completed", "declined",'
            ' "cancelled",' in EDGE_HEALTH)
    assert ('"general_practice", "mental_health", "sexual_health",'
            ' "dermatology",' in EDGE_HEALTH)


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/health/providers"',
        '"/v1/health/providers/active"',
        '"/v1/health/providers/mine"',
        '"/v1/health/providers/:providerId"',
        '"/v1/health/providers/:providerId/deactivate"',
        '"/v1/health/providers/:providerId/appointments"',
        '"/v1/health/appointments/mine"',
        '"/v1/health/appointments/:appointmentId"',
        '"/v1/health/appointments/:appointmentId/confirm"',
        '"/v1/health/appointments/:appointmentId/decline"',
        '"/v1/health/appointments/:appointmentId/complete"',
        '"/v1/health/appointments/:appointmentId/dispute"',
        '"/v1/moderation/health/disputed"',
        '"/v1/moderation/health/appointments/:appointmentId/resolve"',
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
    # Registered in the app and gated under the health vertical.
    assert 'import { registerHealthRoutes } from "./routes/health.js"' \
        in EDGE_APP
    assert "registerHealthRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/health(\\/|$)/, "health"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    assert "keys.length !== 4" in EDGE_HEALTH
    assert "keys.length !== 1" in EDGE_HEALTH
    # The parser pins the ceiling and the specialty vocabulary.
    assert "PROVIDER_MAX_FEE_MINOR" in EDGE_HEALTH
    assert "SPECIALTIES" in EDGE_HEALTH
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b",
                         EDGE_HEALTH.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_health_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows;
    # batch 81 lands the tenth feature surface — the mirrors must not
    # move.
    assert '{"/v1/health", VerticalHealth}' in GO
    assert '("/v1/health", Vertical::Health)' in RUST
    assert '("/v1/health", "health")' in PYREF


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "PROVIDER_MAX_FEE_MINOR = 2_000_000" in CLIENT
    assert "APPOINTMENT_STALE_SECONDS = 259_200" in CLIENT
    assert "BOOKING_MIN_LEAD_SECONDS = 3_600" in CLIENT
    assert '["active", "inactive"],' in CLIENT
    assert '["requested", "confirmed"],' in CLIENT
    assert '["requested", "declined"],' in CLIENT
    assert '["confirmed", "completed"],' in CLIENT
    assert '["disputed", "completed"],' in CLIENT
    # Fail-closed wire parsers with exact key counts.
    for count in ("10", "14", "7"):
        assert f"keys.length !== {count}" in CLIENT
    # The booking-window projection mirrors the definer's clock.
    assert "BOOKING_MAX_LEAD_SECONDS" in CLIENT
    for key in ("ui.health.title",
                "ui.health.book",
                "ui.health.privacy",
                "ui.health.adult-required",
                "ui.health.state.active",
                "ui.health.state.inactive",
                "ui.health.appointment.state.requested",
                "ui.health.appointment.state.confirmed",
                "ui.health.appointment.state.completed",
                "ui.health.appointment.state.declined",
                "ui.health.appointment.state.cancelled",
                "ui.health.appointment.state.disputed",
                "ui.health.specialty.general_practice",
                "ui.health.specialty.mental_health",
                "ui.health.specialty.other"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/health/providers",
        "/v1/health/providers/active",
        "/v1/health/providers/mine",
        "/v1/health/providers/{providerId}",
        "/v1/health/providers/{providerId}/deactivate",
        "/v1/health/providers/{providerId}/appointments",
        "/v1/health/appointments/mine",
        "/v1/health/appointments/{appointmentId}",
        "/v1/health/appointments/{appointmentId}/confirm",
        "/v1/health/appointments/{appointmentId}/decline",
        "/v1/health/appointments/{appointmentId}/complete",
        "/v1/health/appointments/{appointmentId}/dispute",
        "/v1/moderation/health/disputed",
        "/v1/moderation/health/appointments/{appointmentId}/resolve",
    ):
        assert path in paths, path
    # Eight POSTs: create, deactivate, book, confirm, decline,
    # complete, dispute, resolve. Six GETs: the directory, my
    # listings, one listing, my appointments, one appointment, the
    # moderation queue.
    hea_paths = [p for p in paths
                 if p.startswith(("/v1/health",
                                  "/v1/moderation/health"))]
    assert len(hea_paths) == 14
    posts = sum(1 for p in hea_paths if "post" in paths[p])
    assert posts == 8
    gets = sum(1 for p in hea_paths if "get" in paths[p])
    assert gets == 6
    # The create-provider schema is closed and pins the bounds.
    schema = paths["/v1/health/providers"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {"headline", "specialty",
                                       "feeMinor", "slotMinutes"}
    assert schema["properties"]["feeMinor"]["maximum"] == 2000000
    assert schema["properties"]["slotMinutes"]["maximum"] == 120
    assert schema["properties"]["headline"]["maxLength"] == 120
    # The booking body is exactly one key — a timestamp (AMD-VXT-03).
    book = paths["/v1/health/providers/{providerId}/appointments"][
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
    # investments POSTs, the seven batch-80 education POSTs and the
    # eight batch-81 health POSTs
    # (36 -> 55 -> 63 -> 71 -> 78 -> 85 -> 89 -> 93 -> 100 -> 108).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 116


def test_every_health_openapi_post_declares_idempotency():
    # The health block lands between the batch-80 education block and
    # the batch-82 adult block (batch 82 pins the adult POSTs
    # separately); the window ends at the first adult path.
    start = OPENAPI.index("  /v1/health/providers:")
    section = OPENAPI[start:OPENAPI.index("  /v1/adult/providers:",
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
    assert "/docker-entrypoint-initdb.d/53_health.sql:ro" in COMPOSE
    assert "../db/migrations/0051_health.sql" in COMPOSE
    assert "--from-file=53_health.sql=db/migrations/0051_health.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-HEA-01..06" in UX_DOC
    assert "health" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
