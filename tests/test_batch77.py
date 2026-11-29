"""Batch 77 invariants — gig and shift work, the jobs vertical
(SRS Addendum 001, AMD-JOB-01..06):

  AMD-JOB-01  the listing and its terms: job_listings pins the poster,
              a title (1..120 chars, the only free text), a category
              (delivery, errand, tutoring, repairs, cleaning, other),
              fixed pay (1..5,000,000 minor NGN) and a needed-by
              (never past, <= 90 days out); the state machine is
              open->completed|cancelled — terms immutable, the
              transition table DB-enforced, the completion and
              cancellation stamps required by their states. The
              catalogue marks jobs requires_kyc and NOT requires_adult
              — an all-ages surface — and the definers re-prove KYC
              standing at use. Posting moves no value: create_job is
              deliberately not settlement-gated.
  AMD-JOB-02  the acceptance escrow: accept_job is settlement-gated
              and atomic — the pay moves into an AMD-PAY-12 hold ON THE
              POSTER'S WALLET (a hold only constrains availability, so
              the worker's own call can set the poster's pay aside)
              with a unique back-reference; refuses unknown_job,
              illegal_state, listing_expired, self_accept, blocked
              (either direction) and job_taken — at most one LIVE
              engagement per job (v1 is single-worker gigs); the raw
              hold outcomes propagate. The ungranted internal
              _job_pay_held does the paying.
  AMD-JOB-03  the done stamp: mark_job_done is the worker's one-time
              stamp — deliberately NOT settlement-gated — a same-state
              guard exception stamps done_at exactly once, only while
              engaged; the stamp never moves value and never blocks a
              refund.
  AMD-JOB-04  completion and cancellation: complete_job is
              poster-plus-settlement, refuses not_marked_done while any
              engaged engagement lacks its stamp, and pays every
              ENGAGED engagement to its worker in one atomic call —
              disputed engagements stay put; cancel_job is poster-
              plus-settlement and refunds EVERY live engagement,
              engaged and disputed alike, in one atomic statement.
  AMD-JOB-05  disputes: dispute_job is EITHER party's ungated
              escalation — worker or poster — over a live engagement;
              resolve_job is moderator-plus-settlement — refund voids
              the hold back to the poster, release pays it to the
              worker. A dispute only ever sits over value still held —
              resolvable both ways.
  AMD-JOB-06  the clocks and the record: expire_stale_jobs refuses to
              run without the settlement gate; a job still open 30
              days after its needed-by auto-cancels with a full
              refund. job_log append-only; open listings discoverable,
              engagements and log party-or-moderator; the DSAR export
              gains the 'jobs' key and reconciliation gains
              openJobDisputes, oldestJobDisputeSeconds and
              stuckJobEngagements.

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
MIGRATION = (ROOT / "db/migrations/0047_jobs.sql").read_text()
EDGE_JOBS = (EDGE / "src/jobs.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/jobs.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/jobs.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/jobs.md").read_text()

PUBLIC_DEFINERS = (
    "create_job", "cancel_job", "accept_job", "mark_job_done",
    "dispute_job", "complete_job", "resolve_job",
    "expire_stale_jobs",
)

JOB_TABLES = (
    "job_listings", "job_engagements", "job_log",
)


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 77 — Gig and shift work" in ADDENDUM
    for amd in ("AMD-JOB-01", "AMD-JOB-02", "AMD-JOB-03", "AMD-JOB-04",
                "AMD-JOB-05", "AMD-JOB-06"):
        assert f"**{amd} " in ADDENDUM, amd
    assert "AMD-JOB-01..06 added alongside batch 77" in ADDENDUM
    assert "tests/test_batch77.py` pins the gig and shift work" \
        in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    # The pay ceiling, the lead window, the clock.
    assert "1 to 5,000,000 minor units" in ADDENDUM
    assert "90 days out" in ADDENDUM
    assert "30 days after its needed-by" in ADDENDUM
    # The v1 scope notes are documented: single-worker, fixed pay, no
    # milestones, no geo fence.
    assert "single-worker gigs" in ADDENDUM
    assert "no hourly rate" in ADDENDUM
    assert "no recurring shift" in ADDENDUM
    assert "milestone escrow is the upgrade path" in ADDENDUM


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in JOB_TABLES:
        assert f"CREATE TABLE {table}" in MIGRATION, table
        assert f"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY" \
            in MIGRATION, table


def test_listing_and_engagement_contract():
    assert "CHECK (char_length(title) BETWEEN 1 AND 120)" in MIGRATION
    assert "CHECK (pay_minor BETWEEN 1 AND 5000000)" in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(
        r"CHECK \(state IN \('open', 'completed',\s*'cancelled'\)\)",
        MIGRATION)
    assert re.search(
        r"CHECK \(category IN \('delivery', 'errand',\s*"
        r"'tutoring', 'repairs',\s*'cleaning', 'other'\)\)", MIGRATION)
    assert re.search(
        r"CHECK \(state IN \('engaged', 'paid', 'refunded',\s*"
        r"'disputed'\)\)", MIGRATION)
    # The escrow back-reference is unique, and at most one LIVE
    # engagement per job — single-worker gigs.
    assert "hold_id       uuid UNIQUE REFERENCES wallet_holds (hold_id)" \
        in MIGRATION
    assert re.search(
        r"CREATE UNIQUE INDEX job_engagements_live_idx\s+"
        r"ON job_engagements \(job_id\)\s+"
        r"WHERE state IN \('engaged', 'disputed'\)", MIGRATION)
    # The job log is a bigserial.
    assert "GENERATED ALWAYS AS IDENTITY PRIMARY KEY" in MIGRATION


def test_transition_tables_are_guarded():
    assert re.search(
        r"IF NOT \(OLD\.state = 'open'\s*"
        r"AND NEW\.state IN \('completed', 'cancelled'\)\) THEN",
        MIGRATION)
    assert "illegal job transition % -> % (AMD-JOB-01)" in MIGRATION
    assert re.search(
        r"IF NOT \(\(OLD\.state = 'engaged' AND NEW\.state IN \('paid',"
        r" 'refunded',\s*'disputed'\)\)\s*"
        r"OR \(OLD\.state = 'disputed'\s*"
        r"AND NEW\.state IN \('paid', 'refunded'\)\)\) THEN",
        MIGRATION)
    assert "illegal engagement transition % -> % (AMD-JOB-02)" \
        in MIGRATION
    # Terms are immutable; the done stamp is a one-way exception.
    assert "job terms are immutable (AMD-JOB-01)" in MIGRATION
    assert "engagement terms are immutable (AMD-JOB-02)" in MIGRATION
    assert "the done stamp lands once, only while engaged (AMD-JOB-03)" \
        in MIGRATION
    assert "a transition never moves the done stamp (AMD-JOB-03)" \
        in MIGRATION
    # Stamps are required by their states.
    assert "completed job requires completed_at (AMD-JOB-01)" \
        in MIGRATION
    assert "cancelled job requires cancelled_at (AMD-JOB-01)" \
        in MIGRATION
    assert "disputed engagement requires disputed_at (AMD-JOB-05)" \
        in MIGRATION
    assert "resolved engagement requires resolved_at (AMD-JOB-04)" \
        in MIGRATION


def test_job_log_is_append_only():
    assert "job_log is append-only (AMD-JOB-06)" in MIGRATION
    assert re.search(
        r"BEFORE UPDATE OR DELETE ON job_log", MIGRATION)


def test_read_rls_policies():
    # Open listings are discoverable; everything past open is
    # party-or-moderator. No write policies anywhere.
    assert re.search(
        r"CREATE POLICY job_listings_read ON job_listings\s+"
        r"FOR SELECT USING \(state = 'open' OR app_moderator\(\)\s+"
        r"OR poster = app_user\(\) OR EXISTS \(\s+"
        r"SELECT 1 FROM job_engagements g\s+"
        r"WHERE g\.job_id = job_listings\.job_id\s+"
        r"AND g\.worker = app_user\(\)\)\)",
        MIGRATION)
    assert re.search(
        r"CREATE POLICY job_engagements_read ON job_engagements\s+"
        r"FOR SELECT USING \(app_moderator\(\) OR worker = app_user\(\)\s+"
        r"OR EXISTS \(\s+"
        r"SELECT 1 FROM job_listings j\s+"
        r"WHERE j\.job_id = job_engagements\.job_id\s+"
        r"AND j\.poster = app_user\(\)\)\)",
        MIGRATION)
    assert re.search(
        r"CREATE POLICY job_log_read ON job_log\s+"
        r"FOR SELECT USING \(app_moderator\(\) OR EXISTS \(",
        MIGRATION)
    assert "CREATE POLICY" in MIGRATION
    assert not re.search(
        r"CREATE POLICY \w+ ON job_\w+\s+FOR (INSERT|UPDATE|DELETE)",
        MIGRATION)


def test_create_definer_reproves_kyc_only():
    body = _fn_body(MIGRATION, "create_job")
    # The catalogue's requires_kyc is re-proved at use — jobs carry
    # NO adult gate: an all-ages surface.
    assert "u.kyc_state = 'verified'" in body
    assert "birth_year" not in body
    assert "'kyc_required'" in body
    assert "'adult_required'" not in body
    assert "'invalid_title'" in body
    assert "'invalid_category'" in body
    assert "'invalid_pay'" in body
    assert "'invalid_needed_by'" in body
    # The needed-by must be in the future and at most 90 days out.
    assert "p_needed_by <= now()" in body
    assert "interval '90 days'" in body
    # No value moves at create — no settlement gate.
    assert "app.transfer_settlement" not in body


def test_accept_is_atomic_and_blocks_gated():
    body = _fn_body(MIGRATION, "accept_job")
    assert "app.transfer_settlement" in body
    assert "u.kyc_state = 'verified'" in body
    assert "birth_year" not in body
    assert "RETURN QUERY SELECT 'self_accept'" in body
    assert "RETURN QUERY SELECT 'listing_expired'" in body
    assert "RETURN QUERY SELECT 'job_taken'" in body
    assert "RETURN QUERY SELECT 'poster_wallet_unavailable'" in body
    # A block in either direction is an absolute refusal.
    assert "LEAST(v_user, v_j.poster)" in body
    assert "GREATEST(v_user, v_j.poster)" in body
    assert "RETURN QUERY SELECT 'blocked'" in body
    # The taken check counts live engagements — engaged plus disputed.
    assert "g.state IN ('engaged', 'disputed')" in body
    # The escrow hold sits on the POSTER's wallet, placed in the same
    # definer with its outcome propagated raw; the engagement pins the
    # pay snapshot and the hold.
    assert "WHERE w.owner = v_j.poster AND w.kind = 'user'" in body
    assert "place_wallet_hold(v_wallet, v_j.pay_minor, NULL)" in body
    assert "INSERT INTO job_engagements (job_id, worker, pay_minor," \
        " hold_id)" in body
    assert "VALUES (p_job, v_id, v_user, 'open'," \
        " 'engagement_accepted')" in body


def test_pay_held_internal_posts_paired_entries():
    body = _fn_body(MIGRATION, "_job_pay_held")
    assert "void_wallet_hold(p_hold)" in body
    assert "'transfer_out'" in body
    assert "'transfer_in'" in body
    assert "payer wallet unavailable (AMD-JOB-04)" in body
    assert "recipient wallet unavailable (AMD-JOB-04)" in body
    # Internal only — never granted.
    assert "GRANT EXECUTE ON FUNCTION _job_pay_held" not in MIGRATION


def test_mark_done_never_gated_and_stamps_once():
    body = _fn_body(MIGRATION, "mark_job_done")
    assert "app.transfer_settlement" not in body
    assert "v_g.worker <> v_user" in body
    assert "v_g.state <> 'engaged' OR v_j.state <> 'open'" in body
    assert "'already_marked_done'" in body
    assert "SET done_at = now()" in body
    assert "'engagement_marked_done'" in body


def test_dispute_is_either_party_and_moves_no_value():
    body = _fn_body(MIGRATION, "dispute_job")
    assert "app.transfer_settlement" not in body
    # Worker OR poster — the either-party escalation.
    assert "v_user <> v_g.worker AND v_user <> v_j.poster" in body
    assert "v_g.state <> 'engaged'" in body
    assert "SET state = 'disputed', disputed_at = now()" in body


def test_complete_pays_engaged_and_leaves_disputed():
    body = _fn_body(MIGRATION, "complete_job")
    assert "app.transfer_settlement" in body
    assert "v_j.poster <> v_user" in body
    assert "v_j.state <> 'open'" in body
    # The worker's attestation precedes the poster's payout.
    assert "'not_marked_done'" in body
    assert re.search(
        r"g\.job_id = p_job AND g\.state = 'engaged'\s*"
        r"AND g\.done_at IS NULL", body)
    # Only ENGAGED engagements pay out; disputed stay put.
    assert "WHERE g.job_id = p_job AND g.state = 'engaged'" in body
    assert "_job_pay_held(r.hold_id, v_user, r.worker," in body
    assert "SET state = 'paid', resolved_at = now()" in body
    assert "VALUES (p_job, v_user, 'open', 'completed')" in body


def test_cancel_refunds_every_live_engagement():
    body = _fn_body(MIGRATION, "cancel_job")
    assert "app.transfer_settlement" in body
    assert "v_j.poster <> v_user" in body
    assert "v_j.state <> 'open'" in body
    # Engaged and disputed alike refund in the same statement.
    assert re.search(
        r"FROM job_engagements g\s+"
        r"WHERE g\.job_id = p_job\s*"
        r"AND g\.state IN \('engaged', 'disputed'\)", body)
    assert "PERFORM void_wallet_hold(r.hold_id)" in body
    assert "VALUES (p_job, v_user, 'open', 'cancelled')" in body


def test_resolution_is_moderated_and_two_way():
    body = _fn_body(MIGRATION, "resolve_job")
    assert "NOT app_moderator()" in body
    assert "app.transfer_settlement" in body
    assert "p_decision NOT IN ('refund', 'release')" in body
    assert "v_g.state <> 'disputed'" in body
    # Refund voids the hold back to the poster.
    assert "PERFORM void_wallet_hold(v_g.hold_id)" in body
    # Release pays the hold to the worker.
    assert "_job_pay_held(v_g.hold_id, v_j.poster, v_g.worker," in body


def test_expiry_clock():
    body = _fn_body(MIGRATION, "expire_stale_jobs")
    assert "settlement gate required (AMD-JOB-06)" in body
    assert "l.needed_by < now() - interval '30 days'" in body
    # The auto-cancel refunds every live engagement and closes the
    # listing.
    assert "PERFORM void_wallet_hold(g.hold_id)" in body
    assert re.search(
        r"VALUES \(j\.job_id, g\.engagement_id, NULL, g\.state,\s*"
        r"'refunded'\)", body)
    assert "VALUES (j.job_id, NULL, 'open', 'cancelled')" in body


def test_dsar_export_and_reconciliation_carry_jobs():
    start = MIGRATION.index("CREATE OR REPLACE FUNCTION dsar_export")
    end = MIGRATION.index("$$;", start)
    dsar = MIGRATION[start:end]
    assert "'jobs', COALESCE(" in dsar
    assert "'jobId', l.job_id" in dsar
    assert "'payMinor', l.pay_minor" in dsar
    assert "'engagements', COALESCE(" in dsar
    # The earlier surfaces survive the redefinition.
    for key in ("'user'", "'transfers'", "'swaps'", "'services'",
                "'savings'", "'estates'", "'lending'", "'insurance'",
                "'events'", "'onboardingApplications'", "'whatsapp'"):
        assert key in dsar, key
    for key in ("'openJobDisputes'", "'oldestJobDisputeSeconds'",
                "'stuckJobEngagements'"):
        assert key in MIGRATION, key
    # The earlier queues survive the redefinition.
    for key in ("'openEventDisputes'", "'openInsuranceDisputes'",
                "'openEstateDueDisputes'", "'openSavingsDisputes'",
                "'openServiceDisputes'", "'openSwapDisputes'",
                "'stuckEventTickets'", "'stuckInsurancePolicies'",
                "'stuckLendingLoans'"):
        assert key in MIGRATION, key


def test_grants():
    assert re.search(r"GRANT SELECT ON job_listings, job_engagements,"
                     r"\s+job_log\s+TO presence_app", MIGRATION)
    for name, sig in (
            ("create_job", "text, text, bigint, timestamptz"),
            ("cancel_job", "uuid"),
            ("accept_job", "uuid"),
            ("mark_job_done", "uuid"),
            ("dispute_job", "uuid"),
            ("complete_job", "uuid"),
            ("resolve_job", "uuid, text"),
            ("expire_stale_jobs", "")):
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
    assert "JOB_MAX_PAY_MINOR = 5_000_000" in EDGE_JOBS
    assert "JOB_MAX_LEAD_DAYS = 90" in EDGE_JOBS
    assert "JOB_AUTOCANCEL_DAYS = 30" in EDGE_JOBS
    assert 'JOB_CURRENCY = "NGN"' in EDGE_JOBS
    assert '"open", "completed", "cancelled"' in EDGE_JOBS
    assert '"engaged", "paid", "refunded", "disputed"' in EDGE_JOBS
    assert '"delivery", "errand", "tutoring", "repairs", "cleaning", "other"' \
        in EDGE_JOBS


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/jobs"',
        '"/v1/jobs/open"',
        '"/v1/jobs/mine"',
        '"/v1/jobs/:jobId"',
        '"/v1/jobs/:jobId/cancel"',
        '"/v1/jobs/:jobId/accept"',
        '"/v1/jobs/engagements/mine"',
        '"/v1/jobs/engagements/:engagementId/mark-done"',
        '"/v1/jobs/engagements/:engagementId/dispute"',
        '"/v1/jobs/:jobId/complete"',
        '"/v1/moderation/jobs/disputed"',
        '"/v1/moderation/jobs/engagements/:engagementId/resolve"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — the four value-touching
    # routes (cancel, accept, complete, resolve); create, mark-done,
    # dispute and the reads ride withRls.
    assert EDGE_ROUTES.count("withSettlement(") == 4
    # The moderation resolve runs under the moderator GUC.
    assert '"app.moderator"' in EDGE_ROUTES
    assert EDGE_ROUTES.count("preHandler: requireModerator") == 2
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the jobs vertical.
    assert 'import { registerJobsRoutes } from "./routes/jobs.js"' \
        in EDGE_APP
    assert "registerJobsRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/jobs(\\/|$)/, "jobs"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    for count in ("1", "4"):
        assert f"keys.length !== {count}" in EDGE_JOBS
    # The parsers pin the ceiling and the title band.
    assert "JOB_MAX_PAY_MINOR" in EDGE_JOBS
    assert "title.length > 120" in EDGE_JOBS
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_JOBS.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_jobs_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; batch
    # 77 lands the sixth feature surface — the mirrors must not move.
    assert '{"/v1/jobs", VerticalJobs}' in GO
    assert '("/v1/jobs", Vertical::Jobs)' in RUST
    assert '("/v1/jobs", "jobs")' in PYREF
    assert '("jobs", False, True, False, True, 140)' in PYREF
    assert "[CatalogueEntry; 22]" in RUST
    assert "[(&str, Vertical); 31]" in RUST


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "JOB_MAX_PAY_MINOR = 5_000_000" in CLIENT
    assert "JOB_AUTOCANCEL_DAYS = 30" in CLIENT
    assert 'JOB_CURRENCY = "NGN"' in CLIENT
    # The wire parsers refuse any smuggled field — exact key counts keyed
    # to the edge projections (listing 11, engagement 10, log 7).
    for count in ("11", "10", "7"):
        assert f"keys.length !== {count}" in CLIENT
    # The transition tables mirror the guards.
    assert '["open", "completed"]' in CLIENT
    assert '["open", "cancelled"]' in CLIENT
    assert '["engaged", "paid"]' in CLIENT
    assert '["engaged", "disputed"]' in CLIENT
    assert '["disputed", "refunded"]' in CLIENT
    # The 25 copy keys land in the registry.
    assert COPY.count('"ui.jobs.') == 25
    for key in ("ui.jobs.title", "ui.jobs.create", "ui.jobs.accept",
                "ui.jobs.cancel", "ui.jobs.complete",
                "ui.jobs.mark-done", "ui.jobs.dispute",
                "ui.jobs.kyc-required"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/jobs",
        "/v1/jobs/open",
        "/v1/jobs/mine",
        "/v1/jobs/{jobId}",
        "/v1/jobs/{jobId}/cancel",
        "/v1/jobs/{jobId}/accept",
        "/v1/jobs/engagements/mine",
        "/v1/jobs/engagements/{engagementId}/mark-done",
        "/v1/jobs/engagements/{engagementId}/dispute",
        "/v1/jobs/{jobId}/complete",
        "/v1/moderation/jobs/disputed",
        "/v1/moderation/jobs/engagements/{engagementId}/resolve",
    ):
        assert path in paths, path
    # Seven POSTs: create, cancel, accept, mark-done, dispute,
    # complete, resolve. Five GETs: open, mine-jobs, one job,
    # mine-engagements, the moderation queue.
    job_paths = [p for p in paths
                 if p.startswith(("/v1/jobs", "/v1/moderation/jobs"))]
    assert len(job_paths) == 12
    posts = sum(1 for p in job_paths if "post" in paths[p])
    assert posts == 7
    gets = sum(1 for p in job_paths if "get" in paths[p])
    assert gets == 5
    # The create schema is closed and pins the bounds.
    schema = paths["/v1/jobs"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {
        "title", "category", "payMinor", "neededBy"}
    assert schema["properties"]["title"]["maxLength"] == 120
    assert schema["properties"]["payMinor"]["minimum"] == 1
    assert schema["properties"]["payMinor"]["maximum"] == 5000000
    assert schema["properties"]["category"]["enum"] == [
        "delivery", "errand", "tutoring", "repairs", "cleaning",
        "other"]
    assert schema["properties"]["neededBy"]["format"] == "date-time"
    # The resolve schema is closed with the two decisions.
    resolve = paths[
        "/v1/moderation/jobs/engagements/{engagementId}/resolve"][
        "post"]["requestBody"]["content"]["application/json"]["schema"]
    assert resolve["additionalProperties"] is False
    assert resolve["properties"]["decision"]["enum"] == ["refund",
                                                         "release"]


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components window
    # grew to 29 with batch 70, then by exactly the seven batch-72 savings
    # POSTs, the nineteen batch-73 estates POSTs, the eight batch-74
    # lending POSTs, the eight batch-75 insurance POSTs, the seven
    # batch-76 events POSTs and the seven batch-77 jobs POSTs
    # (36 -> 55 -> 63 -> 71 -> 78 -> 85).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 85


def test_every_jobs_openapi_post_declares_idempotency():
    # The jobs block lands between the batch-76 events block and the
    # batch-62 onboarding paths; the window ends at the first
    # onboarding path.
    start = OPENAPI.index("  /v1/jobs:")
    section = OPENAPI[start:OPENAPI.index("  /v1/account/onboarding:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    assert len(posts) == 7  # create, cancel, accept, mark-done,
                            # dispute, complete, resolve
    misses = []
    for i, s in enumerate(posts):
        end = posts[i + 1] if i + 1 < len(posts) else len(section)
        if "IdempotencyKey" not in section[s:end]:
            heading = section[:s].rsplit("\n  /v1/", 1)[-1].splitlines()[0]
            misses.append(heading)
    assert misses == [], misses


# ------------------------------------------------------------------ deploy ---

def test_migration_rides_both_initdb_mounts():
    assert "/docker-entrypoint-initdb.d/49_jobs.sql:ro" in COMPOSE
    assert "../db/migrations/0047_jobs.sql" in COMPOSE
    assert "--from-file=49_jobs.sql=db/migrations/0047_jobs.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-JOB-01..06" in UX_DOC
    assert "jobs" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
