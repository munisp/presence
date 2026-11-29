"""Batch 73 invariants — estate and compound management, the estates
vertical (SRS Addendum 001, AMD-EST-01..06):

  AMD-EST-01  the estate and its roster: estates pins the manager, a
              bounded name (1..120 chars) and the open|closed one-way
              machine; estate_memberships pins one row per (estate,
              member) with a nullable unit label (1..64 chars) — the only
              state move is active<->removed, and a rejoin clears the
              removal stamp. The manager is NOT a platform role: community
              governance runs in-definer; blocks deliberately do not gate
              estate membership.
  AMD-EST-02  dues: the manager opens a due period (label 1..32 chars,
              amount 1..5,000,000 minor NGN, unique per estate,
              open->closed). pay_estate_due is settlement-gated and places
              a wallet hold with a NULL transfer reference — the hold IS
              the payment. collect_due_period is manager-plus-settlement:
              the internal (ungranted) _estate_pay_held voids each hold
              and posts the paired transfer_out/transfer_in entries to the
              manager's wallet, then closes the period; an empty period
              refuses no_held_payments. A member disputes their own held
              payment ungated; the manager resolves: refund voids the
              hold back, release pays the disputed payment over via
              _estate_pay_held_single. The platform fee wallet is
              untouched.
  AMD-EST-03  visitor passes: a resident mints a one-time pass — the
              SHA-256 digest of an 8-character code from an unambiguous
              alphabet, a window of at most 72 hours checked at write;
              the code crosses the wire exactly once and is never stored.
              validate_visitor_pass is manager-only and deterministic:
              not_found / not_yet_valid / expired (flipped on sight) /
              already_used / revoked, and a live pass admits exactly once.
  AMD-EST-04  facility bookings: estate_facilities (name 1..120 chars,
              daily capacity 1..500, open->closed);
              estate_facility_bookings pins (facility, slot_date, member)
              unique — one booking per member per facility per day, at
              most 30 days out, capped by the facility's daily count. No
              payment rides bookings in v1, so no settlement gate.
  AMD-EST-05  resident notices: estate_notices is the manager's bounded
              plain-text bulletin (1..2000 chars, rendered as text only);
              post and withdraw only — live->withdrawn with the stamp, the
              row stays append-only.
  AMD-EST-06  record-keeping and clocks: estate_events append-only; RLS
              reads member-or-manager-or-moderator with open estates
              discoverable and payments/passes reading their own rows; the
              DSAR export gains the 'estates' key and reconciliation gains
              openEstateDueDisputes, oldestEstateDueDisputeSeconds and
              stuckEstateDuePeriods (open periods older than 45 days). The
              expirer refuses to run without the settlement gate.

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
MIGRATION = (ROOT / "db/migrations/0043_estates.sql").read_text()
EDGE_ESTATES = (EDGE / "src/estates.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/estates.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/estates.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/estate-management.md").read_text()

PUBLIC_DEFINERS = (
    "create_estate", "join_estate", "leave_estate", "remove_estate_member",
    "close_estate", "create_due_period", "pay_estate_due",
    "collect_due_period", "dispute_estate_due", "resolve_estate_due",
    "create_visitor_pass", "validate_visitor_pass", "revoke_visitor_pass",
    "create_facility", "close_facility", "book_facility",
    "cancel_facility_booking", "post_estate_notice",
    "withdraw_estate_notice", "expire_stale_estate_rows",
)

ESTATE_TABLES = (
    "estates", "estate_memberships", "estate_events",
    "estate_due_periods", "estate_due_payments", "estate_visitor_passes",
    "estate_facilities", "estate_facility_bookings", "estate_notices",
)


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 73 — Estate and compound management" in ADDENDUM
    for amd in ("AMD-EST-01", "AMD-EST-02", "AMD-EST-03", "AMD-EST-04",
                "AMD-EST-05", "AMD-EST-06"):
        assert f"**{amd} " in ADDENDUM, amd
    assert "AMD-EST-01..06 added alongside batch 73" in ADDENDUM
    assert "tests/test_batch73.py` pins the estate and compound" \
        " management" in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    # 5,000,000 dues ceiling, 72 h pass window, 1..500 facility capacity,
    # 30-day booking horizon, 45-day stuck-period reconciliation window.
    assert "5,000,000 minor units" in ADDENDUM
    assert "at most 72 hours" in ADDENDUM
    assert "daily capacity 1 to 500" in ADDENDUM
    assert "at most 30 days out" in ADDENDUM
    assert "older than 45 days" in ADDENDUM
    assert "not_yet_valid" in ADDENDUM
    # The v1 scope notes are documented: no facility payment, no blocks
    # gating membership, no per-notice edit or delete.
    assert "No payment rides bookings in v1" in ADDENDUM
    assert "deliberately do not gate estate membership" in ADDENDUM
    assert "no per-notice edit and no delete anywhere" in ADDENDUM


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_nine_tables():
    for table in ESTATE_TABLES:
        assert f"CREATE TABLE {table}" in MIGRATION, table
        assert f"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY" in MIGRATION, table


def test_estate_and_membership_contract():
    # The estate: bounded name, non-negative roster, one-way state.
    assert re.search(r"CHECK \(char_length\(name\) BETWEEN 1 AND 120\)",
                     MIGRATION)
    assert "CHECK (member_count >= 0)" in MIGRATION
    assert re.search(r"CHECK \(state IN \('open', 'closed'\)\)", MIGRATION)
    # The membership: nullable bounded unit label, active|removed.
    assert re.search(r"unit_label text CHECK \(unit_label IS NULL\s+"
                     r"OR char_length\(unit_label\) BETWEEN 1 AND 64\)",
                     MIGRATION)
    assert re.search(r"CHECK \(state IN \('active', 'removed'\)\)",
                     MIGRATION)


def test_dues_contract():
    # The period: bounded label, capped amount, NGN-only, unique per
    # estate.
    assert re.search(r"CHECK \(char_length\(label\) BETWEEN 1 AND 32\)",
                     MIGRATION)
    assert re.search(r"CHECK \(amount_minor > 0\s+"
                     r"AND amount_minor <= 5000000\)", MIGRATION)
    assert re.search(r"currency\s+text NOT NULL DEFAULT 'NGN'"
                     r" CHECK \(currency = 'NGN'\)", MIGRATION)
    assert "UNIQUE (estate_id, label)" in MIGRATION
    # The payment: one row per (period, member) with a unique hold
    # back-reference.
    assert "UNIQUE (period_id, member)" in MIGRATION
    assert re.search(r"hold_id\s+uuid NOT NULL UNIQUE REFERENCES"
                     r" wallet_holds \(hold_id\)", MIGRATION)
    assert re.search(r"CHECK \(state IN \('held', 'settled', 'refunded',\s+"
                     r"'disputed'\)\)", MIGRATION)


def test_pass_facility_booking_notice_contract():
    # The pass: bounded label, digest-only code, 72 h window at write.
    assert re.search(r"CHECK \(char_length\(visitor_label\)"
                     r" BETWEEN 1 AND 120\)", MIGRATION)
    assert re.search(r"CHECK \(valid_to > valid_from\s+"
                     r"AND valid_to <= valid_from \+ interval '72 hours'\)",
                     MIGRATION)
    assert re.search(r"CHECK \(state IN \('active', 'used', 'revoked',\s+"
                     r"'expired'\)\)", MIGRATION)
    # The facility: bounded name, capacity 1..500.
    assert "CHECK (capacity BETWEEN 1 AND 500)" in MIGRATION
    # The booking: one per member per facility per day.
    assert "UNIQUE (facility_id, slot_date, member)" in MIGRATION
    assert re.search(r"CHECK \(state IN \('booked', 'cancelled',\s+"
                     r"'completed'\)\)", MIGRATION)
    # The notice: bounded plain-text body, live|withdrawn.
    assert re.search(r"CHECK \(char_length\(body\) BETWEEN 1 AND 2000\)",
                     MIGRATION)
    assert re.search(r"CHECK \(state IN \('live', 'withdrawn'\)\)",
                     MIGRATION)


def test_transition_tables_are_guarded():
    guard = _fn_body(MIGRATION, "estates_guard")
    assert "estate terms are immutable (AMD-EST-01)" in guard
    assert re.search(r"OLD\.state = 'open' AND NEW\.state = 'closed'", guard)
    assert "closed estate requires closed_at (AMD-EST-01)" in guard
    assert "roster count freezes on close (AMD-EST-01)" in guard
    assert "roster count moves only while open (AMD-EST-01)" in guard
    assert "illegal estate transition % -> % (AMD-EST-01)" in guard
    guard = _fn_body(MIGRATION, "estate_memberships_guard")
    assert "membership terms are immutable (AMD-EST-01)" in guard
    assert re.search(r"OLD\.state = 'active' AND NEW\.state = 'removed'",
                     guard)
    assert re.search(r"OLD\.state = 'removed' AND NEW\.state = 'active'",
                     guard)
    assert "removed membership requires removed_at (AMD-EST-01)" in guard
    assert "rejoined membership clears removed_at (AMD-EST-01)" in guard


def test_due_payment_pass_booking_guards():
    guard = _fn_body(MIGRATION, "estate_due_periods_guard")
    assert "due period terms are immutable (AMD-EST-02)" in guard
    assert re.search(r"OLD\.state = 'open' AND NEW\.state = 'closed'", guard)
    assert "closed period requires closed_at (AMD-EST-02)" in guard
    guard = _fn_body(MIGRATION, "estate_due_payments_guard")
    assert "due payment terms are immutable (AMD-EST-02)" in guard
    assert re.search(r"OLD\.state = 'held' AND NEW\.state = 'disputed'",
                     guard)
    assert re.search(r"OLD\.state = 'disputed'"
                     r" AND NEW\.state IN \('settled', 'refunded'\)", guard)
    assert re.search(r"OLD\.state = 'held'"
                     r" AND NEW\.state IN \('settled', 'refunded'\)", guard)
    assert "disputed payment requires disputed_at (AMD-EST-02)" in guard
    assert "resolved payment requires settled_at (AMD-EST-02)" in guard
    guard = _fn_body(MIGRATION, "estate_visitor_passes_guard")
    assert "pass terms are immutable (AMD-EST-03)" in guard
    assert re.search(r"OLD\.state = 'active'\s+"
                     r"AND NEW\.state IN \('used', 'revoked', 'expired'\)",
                     guard)
    assert "used pass requires used_at (AMD-EST-03)" in guard
    assert "revoked pass requires revoked_at (AMD-EST-03)" in guard
    guard = _fn_body(MIGRATION, "estate_facility_bookings_guard")
    assert re.search(r"OLD\.state = 'booked'\s+"
                     r"AND NEW\.state IN \('cancelled', 'completed'\)",
                     guard)
    guard = _fn_body(MIGRATION, "estate_notices_guard")
    assert re.search(r"OLD\.state = 'live' AND NEW\.state = 'withdrawn'",
                     guard)


def test_estate_events_are_append_only():
    guard = _fn_body(MIGRATION, "estate_events_guard")
    assert "RAISE EXCEPTION" in guard and "append-only" in guard
    assert ("CREATE TRIGGER estate_events_guard\n"
            "    BEFORE UPDATE OR DELETE ON estate_events" in MIGRATION)


def test_member_read_rls_policies():
    # Open estates are discoverable; everything inside is
    # member-or-manager-or-moderator; payments and passes read their own
    # rows too.
    assert re.search(r"CREATE POLICY estates_read ON estates"
                     r"\s+FOR SELECT USING \(state = 'open' OR app_moderator\(\)"
                     r"\s+OR manager = app_user\(\) OR EXISTS", MIGRATION)
    for table in ("estate_events", "estate_due_periods",
                  "estate_facilities", "estate_notices"):
        assert re.search(rf"CREATE POLICY {table}_read ON {table}"
                         r"\s+FOR SELECT USING \(app_moderator\(\) OR EXISTS",
                         MIGRATION)
    for table in ("estate_memberships", "estate_facility_bookings"):
        assert re.search(rf"CREATE POLICY {table}_read ON {table}"
                         r"\s+FOR SELECT USING \(app_moderator\(\)"
                         r" OR member = app_user\(\) OR EXISTS",
                         MIGRATION)
    assert re.search(r"CREATE POLICY estate_due_payments_read"
                     r" ON estate_due_payments\s+FOR SELECT USING"
                     r" \(app_moderator\(\) OR member = app_user\(\)"
                     r" OR EXISTS", MIGRATION)
    assert re.search(r"CREATE POLICY estate_visitor_passes_read"
                     r" ON estate_visitor_passes\s+FOR SELECT USING"
                     r" \(app_moderator\(\) OR resident = app_user\(\)"
                     r" OR EXISTS", MIGRATION)
    # No write policies — every write flows through the definers.
    for table in ESTATE_TABLES:
        assert not re.search(
            rf"CREATE POLICY \w+ ON {table}\s+FOR (INSERT|UPDATE|DELETE)",
            MIGRATION)


def test_create_join_leave_remove_close_definers():
    create = _fn_body(MIGRATION, "create_estate")
    # No value moves on create — no settlement gate; KYC required.
    assert "transfer_settlement" not in create
    assert "kyc_state = 'verified'" in create
    for outcome in ("'created'", "'forbidden'", "'kyc_required'",
                    "'invalid_name'"):
        assert outcome in create, outcome
    assert re.search(r"INSERT INTO estates \(manager, name\)"
                     r" VALUES \(v_user, p_name\)", create)
    join = _fn_body(MIGRATION, "join_estate")
    # Open estates only; one membership per member; a removed resident
    # rejoins by flipping the row back with the stamp cleared.
    assert "v_e.state <> 'open'" in join
    assert "RETURN 'already_member'" in join
    assert re.search(r"SET state = 'active', removed_at = NULL", join)
    for outcome in ("'joined'", "'unknown_estate'", "'illegal_state'",
                    "'invalid_unit_label'"):
        assert outcome in join, outcome
    leave = _fn_body(MIGRATION, "leave_estate")
    assert "transfer_settlement" not in leave
    assert "RETURN 'left'" in leave and "RETURN 'member_removed'" in leave
    remove = _fn_body(MIGRATION, "remove_estate_member")
    # The manager cannot be removed — not even by themselves.
    assert "RETURN 'manager_cannot_be_removed'" in remove
    close = _fn_body(MIGRATION, "close_estate")
    # One-way; manager only; closing freezes the roster.
    assert "v_user <> v_e.manager" in close
    assert "SET state = 'closed', closed_at = now()" in close


def test_due_period_and_pay_are_hold_funded():
    create_p = _fn_body(MIGRATION, "create_due_period")
    # No value moves on period creation — no settlement gate.
    assert "transfer_settlement" not in create_p
    for outcome in ("'created'", "'unknown_estate'", "'illegal_state'",
                    "'invalid_label'", "'invalid_amount'",
                    "'duplicate_period'"):
        assert outcome in create_p, outcome
    pay = _fn_body(MIGRATION, "pay_estate_due")
    # The settlement gate (the purchase idiom: gate-off answers forbidden).
    assert "current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on'" \
        in pay
    assert "kyc_state = 'verified'" in pay
    for outcome in ("'paid'", "'unknown_period'", "'illegal_state'",
                    "'not_a_member'", "'member_removed'", "'already_paid'",
                    "'wallet_unavailable'"):
        assert outcome in pay, outcome
    # The hold IS the payment — a NULL transfer reference, exactly like
    # the escrow hold; the place_wallet_hold outcome passes through.
    assert "place_wallet_hold(v_wallet, v_p.amount_minor, NULL)" in pay
    assert "RETURN QUERY SELECT v_hold_outcome, NULL::uuid" in pay
    assert "INSERT INTO estate_due_payments" in pay


def test_collect_pays_the_manager():
    collect = _fn_body(MIGRATION, "collect_due_period")
    # Manager-plus-settlement; an empty period refuses rather than closing
    # empty; the internal definer pays the manager, then the period
    # closes.
    assert "current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on'" \
        in collect
    assert "IF v_user <> v_e.manager THEN" in collect
    assert "RETURN 'no_held_payments'" in collect
    assert "_estate_pay_held(p_period, v_e.manager)" in collect
    assert "SET state = 'closed', closed_at = now()" in collect
    assert "RETURN 'collected'" in collect


def test_pay_held_posts_paired_entries():
    pay = _fn_body(MIGRATION, "_estate_pay_held")
    # Every hold voids; every member posts transfer_out; the manager posts
    # transfer_in — the escrow-release entry convention, fresh-sum
    # balances.
    assert "void_wallet_hold(r.hold_id)" in pay
    assert "'transfer_out'" in pay and "'transfer_in'" in pay
    assert "manager wallet unavailable (AMD-EST-02)" in pay
    assert "member wallet unavailable (AMD-EST-02)" in pay
    single = _fn_body(MIGRATION, "_estate_pay_held_single")
    assert "void_wallet_hold(v_d.hold_id)" in single
    assert "SET state = 'settled', settled_at = now()" in single
    assert "'transfer_out'" in single and "'transfer_in'" in single
    # The internal definers are never granted to the app role.
    assert "GRANT EXECUTE ON FUNCTION _estate_pay_held" not in MIGRATION
    assert "GRANT EXECUTE ON FUNCTION _estate_pay_held_single" \
        not in MIGRATION


def test_dispute_never_gated_and_resolution_is_manager_scoped():
    dispute = _fn_body(MIGRATION, "dispute_estate_due")
    # A dispute must always be available — no settlement gate; the member
    # disputes their own held payment only.
    assert "transfer_settlement" not in dispute
    assert "v_user <> v_d.member" in dispute
    assert "v_d.state <> 'held'" in dispute
    resolve = _fn_body(MIGRATION, "resolve_estate_due")
    assert "current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on'" \
        in resolve
    assert "p_decision NOT IN ('refund', 'release')" in resolve
    assert "v_d.state <> 'disputed'" in resolve
    # Refund: the hold voids back to the member.
    refund = resolve[resolve.index("IF p_decision = 'refund' THEN"):]
    assert "void_wallet_hold(v_d.hold_id)" in refund
    assert "SET state = 'refunded'" in refund
    # Release: the disputed payment pays over to the manager; the
    # internal definer stamps it settled (pinned in
    # test_pay_held_posts_paired_entries).
    assert "_estate_pay_held_single(p_payment, v_e.manager)" in resolve


def test_pass_digest_discipline():
    create = _fn_body(MIGRATION, "create_visitor_pass")
    # The code comes from an unambiguous 32-character alphabet; only the
    # digest is stored; the window is re-proved at write.
    assert re.search(r"string_agg\(substr\(v_alpha,"
                     r" 1 \+ floor\(random\(\) \* 32\)::int, 1\), ''\)",
                     create)
    assert "digest(v_code, 'sha256')" in create
    assert "interval '72 hours'" in create
    for outcome in ("'created'", "'invalid_label'", "'invalid_window'"):
        assert outcome in create, outcome
    validate = _fn_body(MIGRATION, "validate_visitor_pass")
    # Manager-only; the digest lookup; the deterministic outcome ladder —
    # not_yet_valid before the expired-on-sight flip.
    assert "digest(p_code, 'sha256')" in validate
    assert "RETURN QUERY SELECT 'not_yet_valid', NULL::uuid" in validate
    assert "RETURN QUERY SELECT 'expired', NULL::uuid" in validate
    assert "'already_used'" in validate and "'revoked'" in validate
    assert "'admitted'" in validate
    assert "SET state = 'expired'" in validate
    assert "SET state = 'used', used_at = now()" in validate
    revoke = _fn_body(MIGRATION, "revoke_visitor_pass")
    # The resident or the manager revokes an active pass.
    assert "SET state = 'revoked', revoked_at = now()" in revoke
    assert "RETURN 'revoked'" in revoke and "RETURN 'illegal_state'" in revoke


def test_facilities_and_bookings():
    create = _fn_body(MIGRATION, "create_facility")
    assert "transfer_settlement" not in create
    for outcome in ("'created'", "'invalid_name'", "'invalid_capacity'"):
        assert outcome in create, outcome
    book = _fn_body(MIGRATION, "book_facility")
    # No payment rides bookings — no settlement gate; estate open,
    # facility open, active membership, the 30-day window, the capacity
    # count, one booking per member per day.
    assert "transfer_settlement" not in book
    assert re.search(r"p_slot_date IS NULL OR p_slot_date < current_date\s+"
                     r"OR p_slot_date > current_date \+ 30", book)
    assert "RETURN QUERY SELECT 'already_booked', NULL::uuid" in book
    assert "RETURN QUERY SELECT 'facility_full', NULL::uuid" in book
    cancel = _fn_body(MIGRATION, "cancel_facility_booking")
    # The member or the manager, on future bookings only.
    assert "RETURN 'cancelled'" in cancel and "RETURN 'forbidden'" in cancel


def test_notices():
    post = _fn_body(MIGRATION, "post_estate_notice")
    assert "transfer_settlement" not in post
    for outcome in ("'posted'", "'illegal_state'", "'invalid_body'"):
        assert outcome in post, outcome
    withdraw = _fn_body(MIGRATION, "withdraw_estate_notice")
    assert "SET state = 'withdrawn', withdrawn_at = now()" in withdraw
    assert "RETURN 'withdrawn'" in withdraw
    assert "RETURN 'illegal_state'" in withdraw


def test_expiry_clocks():
    expire = _fn_body(MIGRATION, "expire_stale_estate_rows")
    # The expirer refuses outright without the settlement gate.
    assert "RAISE EXCEPTION 'settlement gate required (AMD-EST-06)'" \
        in expire
    # Passes past their window expire; past bookings complete.
    assert "valid_to < now()" in expire
    assert "SET state = 'expired'" in expire
    assert "slot_date < current_date" in expire
    assert "SET state = 'completed'" in expire


def test_dsar_export_and_reconciliation_carry_estates():
    dsar = _fn_body(MIGRATION, "dsar_export")
    assert "'estates'" in dsar
    for key in ("'estateId'", "'role'", "'unitLabel'", "'memberState'",
                "'dues'", "'passes'"):
        assert key in dsar, key
    recon = _fn_body(MIGRATION, "wallet_reconciliation")
    assert "'openEstateDueDisputes'" in recon
    assert "'oldestEstateDueDisputeSeconds'" in recon
    assert "'stuckEstateDuePeriods'" in recon
    # The batch-59/60/61/72 keys survive the redefinitions.
    assert "'openSwapDisputes'" in recon
    assert "'openServiceDisputes'" in recon
    assert "'openSavingsDisputes'" in recon
    assert "'swaps'" in dsar
    assert "'services'" in dsar
    assert "'savings'" in dsar


def test_grants():
    assert re.search(r"GRANT SELECT ON estates, estate_memberships,"
                     r"\s+estate_events,\s+estate_due_periods,"
                     r" estate_due_payments,\s+estate_visitor_passes,"
                     r" estate_facilities,\s+estate_facility_bookings,"
                     r" estate_notices\s+TO presence_app", MIGRATION)
    for name, sig in (
            ("create_estate", "text"),
            ("join_estate", "uuid, text"),
            ("leave_estate", "uuid"),
            ("remove_estate_member", "uuid, uuid"),
            ("close_estate", "uuid"),
            ("create_due_period", "uuid, text, bigint"),
            ("pay_estate_due", "uuid"),
            ("collect_due_period", "uuid"),
            ("dispute_estate_due", "uuid"),
            ("resolve_estate_due", "uuid, text"),
            ("create_visitor_pass", "uuid, text, timestamptz, timestamptz"),
            ("validate_visitor_pass", "uuid, text"),
            ("revoke_visitor_pass", "uuid"),
            ("create_facility", "uuid, text, smallint"),
            ("close_facility", "uuid"),
            ("book_facility", "uuid, date"),
            ("cancel_facility_booking", "uuid"),
            ("post_estate_notice", "uuid, text"),
            ("withdraw_estate_notice", "uuid"),
            ("expire_stale_estate_rows", "")):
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
    assert "ESTATE_MAX_DUE_MINOR = 5_000_000" in EDGE_ESTATES
    assert "ESTATE_PASS_MAX_WINDOW_SECONDS = 259_200" in EDGE_ESTATES
    assert "ESTATE_PASS_CODE_LENGTH = 8" in EDGE_ESTATES
    assert "ESTATE_MAX_BOOKING_DAYS_AHEAD = 30" in EDGE_ESTATES
    assert "ESTATE_MAX_FACILITY_CAPACITY = 500" in EDGE_ESTATES
    assert "ESTATE_NOTICE_BODY_MAX_LENGTH = 2000" in EDGE_ESTATES
    assert "ESTATE_DUE_LABEL_MAX_LENGTH = 32" in EDGE_ESTATES
    assert 'ESTATE_CURRENCY = "NGN"' in EDGE_ESTATES
    assert '"open", "closed"' in EDGE_ESTATES
    assert '"held", "settled", "refunded", "disputed"' in EDGE_ESTATES
    assert '"active", "used", "revoked", "expired"' in EDGE_ESTATES


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/estates"',
        '"/v1/estates/mine"',
        '"/v1/estates/open"',
        '"/v1/estates/:estateId"',
        '"/v1/estates/:estateId/join"',
        '"/v1/estates/:estateId/leave"',
        '"/v1/estates/:estateId/members/:userId/remove"',
        '"/v1/estates/:estateId/close"',
        '"/v1/estates/:estateId/dues"',
        '"/v1/estates/dues/:periodId/pay"',
        '"/v1/estates/dues/:periodId/collect"',
        '"/v1/estates/dues/:periodId/payments"',
        '"/v1/estates/payments/:paymentId/dispute"',
        '"/v1/estates/payments/:paymentId/resolve"',
        '"/v1/estates/:estateId/passes"',
        '"/v1/estates/:estateId/passes/validate"',
        '"/v1/estates/passes/:passId/revoke"',
        '"/v1/estates/:estateId/facilities"',
        '"/v1/estates/facilities/:facilityId/close"',
        '"/v1/estates/facilities/:facilityId/bookings"',
        '"/v1/estates/bookings/:bookingId/cancel"',
        '"/v1/estates/:estateId/notices"',
        '"/v1/estates/notices/:noticeId/withdraw"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — the three value-touching
    # routes (pay, collect, resolve); roster, passes, facilities, notices
    # and the reads ride withRls.
    assert EDGE_ROUTES.count("withSettlement(ctx") == 3
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the estates vertical.
    assert 'import { registerEstateRoutes } from "./routes/estates.js"' \
        in EDGE_APP
    assert "registerEstateRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/estates(\\/|$)/, "estates"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    for count in ("1", "2", "3"):
        assert f"keys.length !== {count}" in EDGE_ESTATES
    # The parsers pin the ceiling, the window and the capacity bounds.
    assert "ESTATE_MAX_DUE_MINOR" in EDGE_ESTATES
    assert "ESTATE_PASS_MAX_WINDOW_SECONDS" in EDGE_ESTATES
    assert "ESTATE_MAX_FACILITY_CAPACITY" in EDGE_ESTATES
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ESTATES.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_estates_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; batch
    # 73 lands the second feature surface — the mirrors must not move.
    assert '{"/v1/estates", VerticalEstates}' in GO
    assert '("/v1/estates", Vertical::Estates)' in RUST
    assert '("/v1/estates", "estates")' in PYREF
    assert '("estates", False, True, False, True, 100)' in PYREF
    assert "[CatalogueEntry; 22]" in RUST
    assert "[(&str, Vertical); 31]" in RUST


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "ESTATE_MAX_DUE_MINOR = 5_000_000" in CLIENT
    assert "ESTATE_PASS_MAX_WINDOW_SECONDS = 259_200" in CLIENT
    assert "ESTATE_MAX_BOOKING_DAYS_AHEAD = 30" in CLIENT
    assert "ESTATE_MAX_FACILITY_CAPACITY = 500" in CLIENT
    assert 'ESTATE_CURRENCY = "NGN"' in CLIENT
    # The wire parsers refuse any smuggled field — exact key counts keyed
    # to the edge projections (estate 7, membership 5, period 8,
    # payment 9, pass 10, facility 7, booking 7, notice 7, event 5).
    for count in ("7", "5", "8", "9", "10"):
        assert f"keys.length !== {count}" in CLIENT
    # The transition tables mirror the guards.
    assert '[["open", "closed"]]' in CLIENT
    assert '[["active", "removed"], ["removed", "active"]]' in CLIENT
    assert '["held", "disputed"]' in CLIENT
    assert '["disputed", "settled"]' in CLIENT
    assert '["live", "withdrawn"]' in CLIENT
    # The 33 copy keys land in the registry.
    assert COPY.count('"ui.estates.') == 33
    for key in ("ui.estates.title", "ui.estates.create", "ui.estates.join",
                "ui.estates.leave", "ui.estates.close",
                "ui.estates.dues.pay", "ui.estates.dues.collect",
                "ui.estates.dues.dispute", "ui.estates.passes.mint",
                "ui.estates.passes.validate"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/estates",
        "/v1/estates/mine",
        "/v1/estates/open",
        "/v1/estates/{estateId}",
        "/v1/estates/{estateId}/join",
        "/v1/estates/{estateId}/leave",
        "/v1/estates/{estateId}/members/{userId}/remove",
        "/v1/estates/{estateId}/close",
        "/v1/estates/{estateId}/dues",
        "/v1/estates/dues/{periodId}/pay",
        "/v1/estates/dues/{periodId}/collect",
        "/v1/estates/dues/{periodId}/payments",
        "/v1/estates/payments/{paymentId}/dispute",
        "/v1/estates/payments/{paymentId}/resolve",
        "/v1/estates/{estateId}/passes",
        "/v1/estates/{estateId}/passes/validate",
        "/v1/estates/passes/{passId}/revoke",
        "/v1/estates/{estateId}/facilities",
        "/v1/estates/facilities/{facilityId}/close",
        "/v1/estates/facilities/{facilityId}/bookings",
        "/v1/estates/bookings/{bookingId}/cancel",
        "/v1/estates/{estateId}/notices",
        "/v1/estates/notices/{noticeId}/withdraw",
    ):
        assert path in paths, path
    # Nineteen POSTs: create, join, leave, remove, close, due create, pay,
    # collect, dispute, resolve, pass create, pass validate, revoke,
    # facility create, facility close, booking create, cancel, notice
    # post, withdraw. Nine GETs: mine, open, one estate, the dues list,
    # the period payments, the passes list, the facilities list, the
    # bookings list and the notices list.
    est_paths = [p for p in paths if p.startswith("/v1/estates")]
    assert len(est_paths) == 23
    posts = sum(1 for p in est_paths if "post" in paths[p])
    assert posts == 19
    gets = sum(1 for p in est_paths if "get" in paths[p])
    assert gets == 9
    # The create schema is closed and pins the name bound.
    schema = paths["/v1/estates"]["post"]["requestBody"]["content"][
        "application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {"name"}
    assert schema["properties"]["name"]["maxLength"] == 120
    # The resolve schema is closed with the two decisions.
    resolve = paths["/v1/estates/payments/{paymentId}/resolve"]["post"][
        "requestBody"]["content"]["application/json"]["schema"]
    assert resolve["additionalProperties"] is False
    assert resolve["properties"]["decision"]["enum"] == ["refund",
                                                         "release"]
    # The pass-validation code pins the unambiguous alphabet.
    validate = paths["/v1/estates/{estateId}/passes/validate"]["post"][
        "requestBody"]["content"]["application/json"]["schema"]
    assert validate["properties"]["code"]["pattern"] == \
        "^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{8}$"


def test_openapi_post_windows():
    # The b59/b60 windows keep their counts; the escrow→components window
    # grew to 29 with batch 70, then by exactly the seven batch-72 savings
    # POSTs, then by exactly the nineteen batch-73 estates POSTs (36 -> 55)
    # and the eight batch-74 lending POSTs (55 -> 63).
    bond = OPENAPI.index("/v1/presence/bond:")
    dating = OPENAPI.index("/v1/dating/preferences:")
    esc = OPENAPI.index("/v1/moderation/escrow-resolutions:")
    comps = OPENAPI.index("components:")
    assert len(re.findall(r"\n    post:", OPENAPI[bond:dating])) == 18
    assert len(re.findall(r"\n    post:", OPENAPI[dating:esc])) == 10
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 116


def test_every_estates_openapi_post_declares_idempotency():
    # The estates block lands between the batch-72 savings block and the
    # batch-74 lending block; the window ends at the first lending path
    # (batch 74 re-bounds the onboarding end marker to its own block).
    start = OPENAPI.index("  /v1/estates:")
    section = OPENAPI[start:OPENAPI.index("  /v1/lending/requests:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    assert len(posts) == 19  # create, join, leave, remove, close, due
                             # create, pay, collect, dispute, resolve,
                             # pass create, validate, revoke, facility
                             # create, facility close, book, cancel,
                             # notice post, withdraw
    misses = []
    for i, s in enumerate(posts):
        end = posts[i + 1] if i + 1 < len(posts) else len(section)
        if "IdempotencyKey" not in section[s:end]:
            heading = section[:s].rsplit("\n  /v1/", 1)[-1].splitlines()[0]
            misses.append(heading)
    assert misses == [], misses


# ------------------------------------------------------------------ deploy ---

def test_migration_rides_both_initdb_mounts():
    assert "/docker-entrypoint-initdb.d/45_estates.sql:ro" in COMPOSE
    assert "../db/migrations/0043_estates.sql" in COMPOSE
    assert "--from-file=45_estates.sql=db/migrations/0043_estates.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-EST-01..06" in UX_DOC
    assert "estate" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
