"""Batch 80 invariants — education, the education vertical
(SRS Addendum 001, AMD-EDU-01..06):

  AMD-EDU-01  the course catalogue: edu_courses pins the tutor, a
              1..120-character title (the only free text on the
              surface), a governed category (tutoring, short_course,
              exam_prep, language, professional, other), a total price
              (1..5,000,000 minor NGN — the escrow engine's own
              ceiling), a milestone count (1..12) and a seat capacity
              (1..500), currency NGN. Created open, may only close —
              never deleted, terms immutable; closing stops selling
              seats but never strands a live enrollment.
  AMD-EDU-02  the enrollment IS the escrow: edu_enrollments pins the
              course, the learner, the agreed price snapshot and a
              UNIQUE escrow_id back-reference. enroll_course composes
              create_escrow with an even split — the last milestone
              absorbing the remainder — atomically, settlement-gated,
              re-proving KYC on BOTH sides; refuses course_closed,
              self_enrollment, blocked, sold_out and
              duplicate_enrollment (one live enrollment per learner
              per course, DB-enforced).
  AMD-EDU-03  the delivery cadence: the tutor starts (stopping the
              168 h ghost clock, moving no value — NOT gated); the
              learner confirms one milestone at a time —
              confirm_enrollment_milestone delegates to
              release_escrow_milestone; the last release completes the
              escrow and the enrollment together.
  AMD-EDU-04  disputes and resolution: either party disputes a live
              enrollment — never gated; resolve_enrollment delegates
              to resolve_escrow so the AMD-ESC-01 four-eyes gate
              applies unchanged above 1,000,000 minor; the propagation
              block resolves the enrollment identically on the direct
              and the approved paths — refund cancels, release
              completes.
  AMD-EDU-05  the lifecycle clocks: expire_stale_enrollments RAISES
              without the settlement gate; an accepted enrollment
              older than 168 hours walks the escrow active -> disputed
              -> refunded so a ghosted seat always comes home; an
              in-progress enrollment with no completion for 30 days
              escalates to disputed.
  AMD-EDU-06  the record: edu_log append-only; open courses
              discoverable, closed ones party-only; enrollments
              learner-or-tutor-or-moderator; the DSAR export gains the
              'education' key and reconciliation gains
              openEducationDisputes, oldestEducationDisputeSeconds and
              stuckEducationEnrollments.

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
MIGRATION = (ROOT / "db/migrations/0050_education.sql").read_text()
EDGE_EDUCATION = (EDGE / "src/education.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/education.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/education.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/education.md").read_text()

PUBLIC_DEFINERS = (
    "create_course", "close_course", "enroll_course",
    "start_enrollment", "confirm_enrollment_milestone",
    "dispute_enrollment", "resolve_enrollment",
    "expire_stale_enrollments",
)

EDU_TABLES = ("edu_courses", "edu_enrollments", "edu_log")


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 80 — Education" in ADDENDUM
    for i in range(1, 7):
        assert f"AMD-EDU-0{i}" in ADDENDUM
    assert "AMD-EDU-01..06 added alongside batch 80" in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    assert "5,000,000" in ADDENDUM and "5000000" in MIGRATION
    assert "168" in ADDENDUM and "interval '168 hours'" in MIGRATION
    assert "30 days" in ADDENDUM and "interval '30 days'" in MIGRATION
    # The catalogue row already exists (0041): all-ages, default-ON.
    assert "all-ages" in ADDENDUM.lower()
    assert "no platform fee" in ADDENDUM.lower()
    assert "no free courses" in ADDENDUM.lower()


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in EDU_TABLES:
        assert f"CREATE TABLE {table} (" in MIGRATION
        assert re.search(rf"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY",
                         MIGRATION)


def test_course_and_enrollment_contract():
    # The course row.
    assert "CHECK (char_length(title) BETWEEN 1 AND 120)" in MIGRATION
    assert re.search(r"CHECK \(category IN\s*\('tutoring', 'short_course',"
                     r"\s*'exam_prep',\s*'language', 'professional',"
                     r"\s*'other'\)\)", MIGRATION)
    assert "CHECK (price_minor BETWEEN 1 AND 5000000)" in MIGRATION
    assert "CHECK (milestones BETWEEN 1 AND 12)" in MIGRATION
    assert "CHECK (capacity BETWEEN 1 AND 500)" in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(r"CHECK \(state IN \('open', 'closed'\)\)", MIGRATION)
    # The enrollment row: the escrow back-reference and the state machine.
    assert "escrow_id    uuid NOT NULL UNIQUE REFERENCES escrow_agreements" \
        in MIGRATION
    assert re.search(r"CHECK \(state IN \('accepted', 'in_progress',"
                     r" 'completed',\s*'cancelled', 'disputed'\)\)",
                     MIGRATION)
    # One live enrollment per learner per course, DB-enforced.
    assert re.search(r"CREATE UNIQUE INDEX edu_enrollments_live_idx"
                     r"\s*\n\s*ON edu_enrollments \(course_id, learner\)"
                     r"\s*\n\s*WHERE state IN \('accepted', 'in_progress',"
                     r"\s*'disputed'\)", MIGRATION)


def test_transition_tables_are_guarded():
    body = _fn_body(MIGRATION, "edu_courses_guard")
    assert "edu_courses is append-only (AMD-EDU-01)" in body
    assert "course terms are immutable (AMD-EDU-01)" in body
    assert "illegal course transition" in body
    assert "closed course requires closed_at (AMD-EDU-01)" in body
    ebody = _fn_body(MIGRATION, "edu_enrollments_guard")
    assert "edu_enrollments is append-only (AMD-EDU-02)" in ebody
    assert "enrollment terms are immutable (AMD-EDU-02)" in ebody
    assert "illegal enrollment transition" in ebody
    assert "started enrollment requires started_at (AMD-EDU-03)" in ebody
    assert "disputed enrollment requires disputed_at (AMD-EDU-04)" in ebody
    assert "completed enrollment requires completed_at (AMD-EDU-03)" in ebody
    assert "cancelled enrollment requires cancelled_at (AMD-EDU-04)" in ebody


def test_education_log_is_append_only():
    body = _fn_body(MIGRATION, "edu_log_guard")
    assert "edu_log is append-only (AMD-EDU-06)" in body


def test_read_rls_policies():
    assert re.search(r"CREATE POLICY edu_courses_read ON edu_courses"
                     r"\s*\n\s*FOR SELECT USING \(state = 'open'"
                     r" OR app_moderator\(\)\s*OR tutor = app_user\(\)"
                     r" OR EXISTS", MIGRATION)
    assert re.search(r"CREATE POLICY edu_enrollments_read ON edu_enrollments"
                     r"\s*\n\s*FOR SELECT USING \(app_moderator\(\)"
                     r" OR learner = app_user\(\)\s*OR EXISTS", MIGRATION)
    assert re.search(r"CREATE POLICY edu_log_read ON edu_log"
                     r"\s*\n\s*FOR SELECT USING \(app_moderator\(\)"
                     r" OR EXISTS", MIGRATION)
    # No write policies anywhere — definer-only writes.
    for m in re.finditer(r"CREATE POLICY (\w+) ON (edu_courses"
                         r"|edu_enrollments|edu_log)([^;]*);", MIGRATION):
        assert "FOR SELECT" in m.group(3), m.group(1)


def test_create_course_reproves_kyc_and_pins_bounds():
    body = _fn_body(MIGRATION, "create_course")
    assert "kyc_state = 'verified'" in body
    for outcome in ("forbidden", "kyc_required", "invalid_title",
                    "invalid_category", "invalid_price",
                    "invalid_milestones", "invalid_capacity"):
        assert f"'{outcome}'" in body, outcome
    # No adult gate — education is all-ages like events.
    assert "adult_required" not in body
    assert "birth_year" not in body
    # Creating a course moves no value — NOT settlement-gated.
    assert "app.transfer_settlement" not in body


def test_enroll_composes_the_escrow_atomically():
    body = _fn_body(MIGRATION, "enroll_course")
    # Settlement-gated: enrolling is value exposure.
    assert "current_setting('app.transfer_settlement', true) " \
        "IS DISTINCT FROM 'on'" in body
    # The refusal ladder, in order: the learner's KYC, the course, its
    # state, the self-enrollment, the TUTOR's KYC re-proof, the block,
    # the seats, the live duplicate.
    kyc = body.index("'kyc_required'")
    unknown = body.index("'unknown_course'")
    closed = body.index("'illegal_state'")
    self_enroll = body.index("'self_enrollment'")
    tutor_kyc = body.index("'kyc_required'", self_enroll)
    blocked = body.index("'blocked'")
    sold_out = body.index("'sold_out'")
    duplicate = body.index("'duplicate_enrollment'")
    assert kyc < unknown < closed < self_enroll < tutor_kyc < blocked \
        < sold_out < duplicate
    # KYC is re-proved on BOTH sides (the tutor's standing too).
    assert body.count("kyc_state = 'verified'") == 2
    # The even split, the last milestone absorbing the remainder.
    assert "v_base := v_c.price_minor / v_c.milestones" in body
    assert "v_c.price_minor - v_base * v_c.milestones" in body
    # The escrow composition lands atomically inside the enrolling call.
    assert "FROM create_escrow(v_c.tutor, v_amounts) e;" in body
    # The escrow outcome propagates; a failure never leaves an enrollment.
    assert "v_escrow_outcome <> 'created'" in body


def test_start_and_confirm_cadence():
    body = _fn_body(MIGRATION, "start_enrollment")
    assert "v_c.tutor <> v_user" in body or "c.tutor <> v_user" in body
    # Starting moves no value — NOT settlement-gated.
    assert "app.transfer_settlement" not in body
    assert "'started'" in body and "'illegal_state'" in body
    cbody = _fn_body(MIGRATION, "confirm_enrollment_milestone")
    assert "v_user <> v_n.learner" in cbody
    # The delegation to the escrow engine.
    assert "release_escrow_milestone(v_n.escrow_id" in cbody
    # 'released' confirms the milestone; 'completed' completes both.
    assert "'confirmed'" in cbody and "'completed'" in cbody
    assert "milestone_confirmed" in cbody


def test_dispute_and_resolve_delegate_to_the_escrow_engine():
    body = _fn_body(MIGRATION, "dispute_enrollment")
    # Always available to a live party — never settlement-gated.
    assert "app.transfer_settlement" not in body
    assert "dispute_escrow(v_n.escrow_id)" in body
    rbody = _fn_body(MIGRATION, "resolve_enrollment")
    assert "app_moderator()" in rbody
    assert "p_decision NOT IN ('refund', 'release')" in rbody
    assert "v_n.state <> 'disputed'" in rbody
    assert "v_out := resolve_escrow(v_n.escrow_id, p_decision)" in rbody
    # The four-eyes outcome passes straight through.
    esc = _fn_body(MIGRATION, "resolve_escrow")
    assert "approval_required" in esc
    assert "1000000" in esc
    # The AMD-EDU-04 propagation block lands on BOTH resolution paths.
    assert "AMD-EDU-04" in esc
    assert "UPDATE edu_enrollments n" in esc
    assert "WHERE n.escrow_id = p_escrow AND n.state = 'disputed'" in esc
    # The propagation block sits before the audit write, once.
    assert esc.count("UPDATE edu_enrollments n") == 1


def test_expirer_is_gated_and_walks_the_legal_path():
    body = _fn_body(MIGRATION, "expire_stale_enrollments")
    assert "RAISE EXCEPTION 'settlement gate required (AMD-EDU-05)'" in body
    # The ghost clock: accepted, older than 168 hours.
    assert "n.state = 'accepted'" in body
    assert "n.created_at < now() - interval '168 hours'" in body
    # The escrow walks active -> disputed -> refunded; the seat cancels.
    assert "'disputed'" in body and "'refunded'" in body \
        and "'cancelled'" in body
    # The stalled-work escalation: in_progress, no completion for 30 days.
    assert "n.state = 'in_progress'" in body
    assert "n.started_at < now() - interval '30 days'" in body


def test_dsar_export_and_reconciliation_carry_education():
    body = _fn_body(MIGRATION, "dsar_export")
    assert "'education', COALESCE" in body
    assert body.index("'investments', COALESCE") < body.index(
        "'education', COALESCE") < body.index("'onboardingApplications'")
    for key in ("courseId", "role", "title", "category", "priceMinor",
                "milestones", "capacity", "currency", "state",
                "enrollmentId", "agreedMinor", "startedAt",
                "disputedAt", "completedAt", "cancelledAt"):
        assert f"'{key}'" in body, key
    for earlier in ("savings", "estates", "lending", "insurance",
                    "events", "jobs", "utilities", "investments",
                    "whatsapp"):
        assert f"'{earlier}'" in body, earlier
    recon = _fn_body(MIGRATION, "wallet_reconciliation")
    for key in ("openEducationDisputes", "oldestEducationDisputeSeconds",
                "stuckEducationEnrollments"):
        assert f"'{key}'" in recon, key
    assert recon.index("'oldestMaturedUnpaidSeconds'") < recon.index(
        "'openEducationDisputes'")
    for earlier in ("pendingInvestments", "stuckInvestments",
                    "maturedUnpaidPositions"):
        assert f"'{earlier}'" in recon, earlier


def test_grants():
    assert re.search(r"GRANT SELECT ON edu_courses, edu_enrollments,\s+"
                     r"edu_log\s+TO presence_app", MIGRATION)
    for name, sig in (
            ("create_course", "text, text, bigint, smallint, integer"),
            ("close_course", "uuid"),
            ("enroll_course", "uuid"),
            ("start_enrollment", "uuid"),
            ("confirm_enrollment_milestone", "uuid, smallint"),
            ("dispute_enrollment", "uuid"),
            ("resolve_enrollment", "uuid, text"),
            ("expire_stale_enrollments", "")):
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
    assert "COURSE_MAX_PRICE_MINOR = 5_000_000" in EDGE_EDUCATION
    assert "ENROLLMENT_START_TTL_SECONDS = 604_800" in EDGE_EDUCATION
    assert "ENROLLMENT_STALE_SECONDS = 2_592_000" in EDGE_EDUCATION
    assert 'COURSE_CURRENCY = "NGN"' in EDGE_EDUCATION
    assert '"open", "closed"' in EDGE_EDUCATION
    assert '"accepted", "in_progress", "completed", "cancelled", "disputed"' \
        in EDGE_EDUCATION
    assert '"tutoring", "short_course", "exam_prep", "language",' \
        in EDGE_EDUCATION


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/education/courses"',
        '"/v1/education/courses/open"',
        '"/v1/education/courses/mine"',
        '"/v1/education/courses/:courseId"',
        '"/v1/education/courses/:courseId/close"',
        '"/v1/education/courses/:courseId/enrollments"',
        '"/v1/education/enrollments/mine"',
        '"/v1/education/enrollments/:enrollmentId"',
        '"/v1/education/enrollments/:enrollmentId/start"',
        ('"/v1/education/enrollments/:enrollmentId/milestones/:milestone'
         '/confirm"'),
        '"/v1/education/enrollments/:enrollmentId/dispute"',
        '"/v1/moderation/education/disputed"',
        '"/v1/moderation/education/enrollments/:enrollmentId/resolve"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — exactly three routes
    # (enroll, confirm, resolve); the catalogue, close, start and
    # dispute move none.
    assert EDGE_ROUTES.count("withSettlement(") == 3
    # The moderation resolve runs under the moderator GUC.
    assert '"app.moderator"' in EDGE_ROUTES
    assert EDGE_ROUTES.count("preHandler: requireModerator") == 2
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the education vertical.
    assert 'import { registerEducationRoutes } from "./routes/education.js"' \
        in EDGE_APP
    assert "registerEducationRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/education(\\/|$)/, "education"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    assert "keys.length !== 5" in EDGE_EDUCATION
    assert "keys.length !== 1" in EDGE_EDUCATION
    # The parser pins the ceiling and the category vocabulary.
    assert "COURSE_MAX_PRICE_MINOR" in EDGE_EDUCATION
    assert "COURSE_CATEGORIES" in EDGE_EDUCATION
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b",
                         EDGE_EDUCATION.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_education_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; batch
    # 80 lands the ninth feature surface — the mirrors must not move.
    assert '{"/v1/education", VerticalEducation}' in GO
    assert '("/v1/education", Vertical::Education)' in RUST
    assert '("/v1/education", "education")' in PYREF


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "COURSE_MAX_PRICE_MINOR = 5_000_000" in CLIENT
    assert "ENROLLMENT_START_TTL_SECONDS = 604_800" in CLIENT
    assert '["open", "closed"],' in CLIENT
    assert '["accepted", "in_progress"],' in CLIENT
    assert '["in_progress", "completed"],' in CLIENT
    assert '["disputed", "completed"],' in CLIENT
    # Fail-closed wire parsers with exact key counts.
    for count in ("11", "12", "7"):
        assert f"keys.length !== {count}" in CLIENT
    # The even-split projection mirrors the migration's arithmetic.
    assert "courseMilestoneAmounts" in CLIENT
    assert "priceMinor - base * (milestones - 1)" in CLIENT
    # Formatting, labels, badges and the action rules.
    assert "formatCourseAmount" in CLIENT
    assert "courseBadge" in CLIENT
    assert "enrollmentBadge" in CLIENT
    assert "canEnroll" in CLIENT
    assert "canConfirmEnrollmentMilestone" in CLIENT
    # The copy registry carries the education keys.
    for key in ("ui.education.title", "ui.education.create",
                "ui.education.enroll", "ui.education.close",
                "ui.education.start", "ui.education.confirm",
                "ui.education.dispute", "ui.education.state.open",
                "ui.education.state.closed",
                "ui.education.enrollment.state.accepted",
                "ui.education.enrollment.state.in_progress",
                "ui.education.enrollment.state.completed",
                "ui.education.enrollment.state.cancelled",
                "ui.education.enrollment.state.disputed",
                "ui.education.category.tutoring",
                "ui.education.category.exam_prep",
                "ui.education.category.other"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/education/courses",
        "/v1/education/courses/open",
        "/v1/education/courses/mine",
        "/v1/education/courses/{courseId}",
        "/v1/education/courses/{courseId}/close",
        "/v1/education/courses/{courseId}/enrollments",
        "/v1/education/enrollments/mine",
        "/v1/education/enrollments/{enrollmentId}",
        "/v1/education/enrollments/{enrollmentId}/start",
        ("/v1/education/enrollments/{enrollmentId}/milestones/"
         "{milestone}/confirm"),
        "/v1/education/enrollments/{enrollmentId}/dispute",
        "/v1/moderation/education/disputed",
        "/v1/moderation/education/enrollments/{enrollmentId}/resolve",
    ):
        assert path in paths, path
    # Seven POSTs: create, close, enroll, start, confirm, dispute,
    # resolve. Six GETs: the open catalogue, my courses, one course,
    # my enrollments, one enrollment, the moderation queue.
    edu_paths = [p for p in paths
                 if p.startswith(("/v1/education",
                                  "/v1/moderation/education"))]
    assert len(edu_paths) == 13
    posts = sum(1 for p in edu_paths if "post" in paths[p])
    assert posts == 7
    gets = sum(1 for p in edu_paths if "get" in paths[p])
    assert gets == 6
    # The create-course schema is closed and pins the bounds.
    schema = paths["/v1/education/courses"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {"title", "category", "priceMinor",
                                       "milestones", "capacity"}
    assert schema["properties"]["priceMinor"]["maximum"] == 5000000
    assert schema["properties"]["milestones"]["maximum"] == 12
    assert schema["properties"]["capacity"]["maximum"] == 500
    assert schema["properties"]["title"]["maxLength"] == 120


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components window
    # grew to 29 with batch 70, then by exactly the seven batch-72 savings
    # POSTs, the nineteen batch-73 estates POSTs, the eight batch-74
    # lending POSTs, the eight batch-75 insurance POSTs, the seven
    # batch-76 events POSTs, the seven batch-77 jobs POSTs, the four
    # batch-78 utilities POSTs, the four batch-79 investments POSTs and
    # the seven batch-80 education POSTs
    # (36 -> 55 -> 63 -> 71 -> 78 -> 85 -> 89 -> 93 -> 100).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 116


def test_every_education_openapi_post_declares_idempotency():
    # The education block lands between the batch-79 investments block
    # and the batch-81 health block (batch 81 pins the health POSTs
    # separately); the window ends at the first health path.
    start = OPENAPI.index("  /v1/education/courses:")
    section = OPENAPI[start:OPENAPI.index("  /v1/health/providers:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    # create, close, enroll, start, confirm, dispute, resolve
    assert len(posts) == 7
    misses = []
    for i, s in enumerate(posts):
        end = posts[i + 1] if i + 1 < len(posts) else len(section)
        if "IdempotencyKey" not in section[s:end]:
            heading = section[:s].rsplit("\n  /v1/", 1)[-1].splitlines()[0]
            misses.append(heading)
    assert misses == [], misses


# ------------------------------------------------------------------ deploy ---

def test_migration_rides_both_initdb_mounts():
    assert "/docker-entrypoint-initdb.d/52_education.sql:ro" in COMPOSE
    assert "../db/migrations/0050_education.sql" in COMPOSE
    assert "--from-file=52_education.sql=db/migrations/0050_education.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-EDU-01..06" in UX_DOC
    assert "education" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
