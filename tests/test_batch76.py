"""Batch 76 invariants — ticketed gatherings, the events vertical
(SRS Addendum 001, AMD-EVT-01..06):

  AMD-EVT-01  the listing and its terms: event_listings pins the
              organizer, a title (1..120 chars, the only free text), a
              category (concert, meetup, sports, theatre, conference,
              other), a ticket price (1..5,000,000 minor NGN), a
              capacity (1..10,000) and a start (never past, <= 365
              days out); the state machine is open->completed|cancelled
              — terms immutable, the transition table DB-enforced, the
              completion and cancellation stamps required by their
              states. The catalogue marks events requires_kyc and NOT
              requires_adult — an all-ages surface — and the definers
              re-prove KYC standing at use; blocks gate a purchase in
              either direction; a member never buys their own event.
  AMD-EVT-02  the ticket escrow: buy_ticket is settlement-gated and
              atomic — the price moves into an AMD-PAY-12 hold with a
              unique back-reference; refuses event_started, sold_out
              (capacity over live tickets), self_purchase, blocked and
              duplicate_ticket — at most one LIVE ticket per attendee
              per event (a refunded ticket frees re-purchase). The
              ungranted internal _event_pay_held does the paying.
  AMD-EVT-03  the door: check_in_ticket is the organizer's one-time
              stamp — deliberately NOT settlement-gated — a same-state
              guard exception stamps checked_in_at exactly once, only
              while held; the stamp never moves value and never blocks
              a refund.
  AMD-EVT-04  completion and cancellation: complete_event is
              organizer-plus-settlement, refuses not_started, and pays
              every HELD ticket to the organizer in one atomic call —
              disputed tickets stay put; cancel_event is organizer-
              plus-settlement and refunds EVERY live ticket, held and
              disputed alike, in one atomic statement.
  AMD-EVT-05  disputes: dispute_ticket is the attendee's ungated
              escalation over a held ticket; resolve_event_ticket is
              moderator-plus-settlement — refund voids the hold back,
              release pays it to the organizer. A dispute only ever
              sits over value still held — resolvable both ways.
  AMD-EVT-06  the clocks and the record: expire_stale_events refuses
              to run without the settlement gate; an event still open
              30 days after its start auto-cancels with a full refund.
              event_log append-only; open listings discoverable,
              tickets and log party-or-moderator; the DSAR export
              gains the 'events' key and reconciliation gains
              openEventDisputes, oldestEventDisputeSeconds and
              stuckEventTickets.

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
MIGRATION = (ROOT / "db/migrations/0046_events.sql").read_text()
EDGE_EVENTS = (EDGE / "src/events.ts").read_text()
EDGE_ROUTES = (EDGE / "src/routes/events.ts").read_text()
EDGE_APP = (EDGE / "src/app.ts").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/events.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
PYREF = (ROOT / "presence/verticals.py").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
UX_DOC = (ROOT / "docs/ux/events.md").read_text()

PUBLIC_DEFINERS = (
    "create_event", "cancel_event", "buy_ticket", "check_in_ticket",
    "dispute_ticket", "complete_event", "resolve_event_ticket",
    "expire_stale_events",
)

EVENT_TABLES = (
    "event_listings", "event_tickets", "event_log",
)


def _fn_body(src: str, name: str) -> str:
    start = src.index(f"CREATE OR REPLACE FUNCTION {name}(")
    end = src.index("END $$;", start)
    return src[start:end]


# --------------------------------------------------------------- addendum ---

def test_addendum_carries_the_six_amendments():
    assert "## Batch 76 — Ticketed gatherings" in ADDENDUM
    for amd in ("AMD-EVT-01", "AMD-EVT-02", "AMD-EVT-03", "AMD-EVT-04",
                "AMD-EVT-05", "AMD-EVT-06"):
        assert f"**{amd} " in ADDENDUM, amd
    assert "AMD-EVT-01..06 added alongside batch 76" in ADDENDUM
    assert "tests/test_batch76.py` pins the ticketed gatherings" \
        in ADDENDUM


def test_addendum_pinned_numbers_match_the_migration():
    # The price ceiling, the capacity band, the two clocks.
    assert "1 to 5,000,000 minor units" in ADDENDUM
    assert "1 to 10,000" in ADDENDUM
    assert "365 days" in ADDENDUM
    assert "30 days after its start" in ADDENDUM
    # The v1 scope notes are documented: no free event, no resale, no
    # tiers, no geo fence.
    assert "no free event" in ADDENDUM
    assert "no resale" in ADDENDUM
    assert "no tiered seating" in ADDENDUM


# -------------------------------------------------------------- migration ---

def test_migration_declares_the_three_tables():
    for table in EVENT_TABLES:
        assert f"CREATE TABLE {table}" in MIGRATION, table
        assert f"ALTER TABLE {table} ENABLE ROW LEVEL SECURITY" \
            in MIGRATION, table


def test_listing_and_ticket_contract():
    assert "CHECK (char_length(title) BETWEEN 1 AND 120)" in MIGRATION
    assert "CHECK (ticket_price_minor BETWEEN 1 AND 5000000)" in MIGRATION
    assert "CHECK (capacity BETWEEN 1 AND 10000)" in MIGRATION
    assert "CHECK (currency = 'NGN')" in MIGRATION
    assert re.search(
        r"CHECK \(state IN \('open', 'completed',\s*'cancelled'\)\)",
        MIGRATION)
    assert re.search(
        r"CHECK \(category IN \('concert', 'meetup', 'sports',\s*"
        r"'theatre', 'conference',\s*'other'\)\)", MIGRATION)
    assert re.search(
        r"CHECK \(state IN \('held', 'settled', 'refunded',\s*"
        r"'disputed'\)\)", MIGRATION)
    # The escrow back-reference is unique, and at most one LIVE ticket
    # per attendee per event — a refunded ticket frees re-purchase.
    assert "hold_id       uuid UNIQUE REFERENCES wallet_holds (hold_id)" \
        in MIGRATION
    assert re.search(
        r"CREATE UNIQUE INDEX event_tickets_live_idx\s+"
        r"ON event_tickets \(event_id, attendee\)\s+"
        r"WHERE state IN \('held', 'disputed'\)", MIGRATION)
    # The event log is a bigserial.
    assert "GENERATED ALWAYS AS IDENTITY PRIMARY KEY" in MIGRATION


def test_transition_tables_are_guarded():
    assert re.search(
        r"IF NOT \(OLD\.state = 'open'\s*"
        r"AND NEW\.state IN \('completed', 'cancelled'\)\) THEN",
        MIGRATION)
    assert "illegal event transition % -> % (AMD-EVT-01)" in MIGRATION
    assert re.search(
        r"IF NOT \(\(OLD\.state = 'held' AND NEW\.state IN \('settled',"
        r" 'refunded',\s*'disputed'\)\)\s*"
        r"OR \(OLD\.state = 'disputed'\s*"
        r"AND NEW\.state IN \('settled', 'refunded'\)\)\) THEN",
        MIGRATION)
    assert "illegal ticket transition % -> % (AMD-EVT-02)" in MIGRATION
    # Terms are immutable; the check-in stamp is a one-way exception.
    assert "event terms are immutable (AMD-EVT-01)" in MIGRATION
    assert "ticket terms are immutable (AMD-EVT-02)" in MIGRATION
    assert "check-in stamps once, only while held (AMD-EVT-03)" \
        in MIGRATION
    assert "a transition never moves the check-in stamp (AMD-EVT-03)" \
        in MIGRATION
    # Stamps are required by their states.
    assert "completed event requires completed_at (AMD-EVT-01)" \
        in MIGRATION
    assert "cancelled event requires cancelled_at (AMD-EVT-01)" \
        in MIGRATION
    assert "disputed ticket requires disputed_at (AMD-EVT-05)" \
        in MIGRATION
    assert "resolved ticket requires resolved_at (AMD-EVT-04)" \
        in MIGRATION


def test_event_log_is_append_only():
    assert "event_log is append-only (AMD-EVT-06)" in MIGRATION
    assert re.search(
        r"BEFORE UPDATE OR DELETE ON event_log", MIGRATION)


def test_read_rls_policies():
    # Open listings are discoverable; everything past open is
    # party-or-moderator. No write policies anywhere.
    assert re.search(
        r"CREATE POLICY event_listings_read ON event_listings\s+"
        r"FOR SELECT USING \(state = 'open' OR app_moderator\(\)\s+"
        r"OR organizer = app_user\(\) OR EXISTS \(\s+"
        r"SELECT 1 FROM event_tickets t\s+"
        r"WHERE t\.event_id = event_listings\.event_id\s+"
        r"AND t\.attendee = app_user\(\)\)\)",
        MIGRATION)
    assert re.search(
        r"CREATE POLICY event_tickets_read ON event_tickets\s+"
        r"FOR SELECT USING \(app_moderator\(\) OR attendee = app_user\(\)\s+"
        r"OR EXISTS \(\s+"
        r"SELECT 1 FROM event_listings e\s+"
        r"WHERE e\.event_id = event_tickets\.event_id\s+"
        r"AND e\.organizer = app_user\(\)\)\)",
        MIGRATION)
    assert re.search(
        r"CREATE POLICY event_log_read ON event_log\s+"
        r"FOR SELECT USING \(app_moderator\(\) OR EXISTS \(",
        MIGRATION)
    assert "CREATE POLICY" in MIGRATION
    assert not re.search(
        r"CREATE POLICY \w+ ON event_\w+\s+FOR (INSERT|UPDATE|DELETE)",
        MIGRATION)


def test_create_definer_reproves_kyc_only():
    body = _fn_body(MIGRATION, "create_event")
    # The catalogue's requires_kyc is re-proved at use — events carry
    # NO adult gate: an all-ages surface.
    assert "u.kyc_state = 'verified'" in body
    assert "birth_year" not in body
    assert "'kyc_required'" in body
    assert "'adult_required'" not in body
    assert "'invalid_title'" in body
    assert "'invalid_category'" in body
    assert "'invalid_price'" in body
    assert "'invalid_capacity'" in body
    assert "'invalid_starts_at'" in body
    # The start must be in the future and at most a year out.
    assert "p_starts_at <= now()" in body
    assert "interval '365 days'" in body
    # No value moves at create — no settlement gate.
    assert "app.transfer_settlement" not in body


def test_buy_ticket_is_atomic_and_blocks_gated():
    body = _fn_body(MIGRATION, "buy_ticket")
    assert "app.transfer_settlement" in body
    assert "u.kyc_state = 'verified'" in body
    assert "birth_year" not in body
    assert "RETURN QUERY SELECT 'self_purchase'" in body
    assert "RETURN QUERY SELECT 'event_started'" in body
    assert "RETURN QUERY SELECT 'sold_out'" in body
    assert "RETURN QUERY SELECT 'duplicate_ticket'" in body
    # A block in either direction is an absolute refusal.
    assert "LEAST(v_user, v_e.organizer)" in body
    assert "GREATEST(v_user, v_e.organizer)" in body
    assert "RETURN QUERY SELECT 'blocked'" in body
    # The capacity counts live tickets — held plus disputed.
    assert "t.state IN ('held', 'disputed')" in body
    # The escrow hold is placed in the same definer with its outcome
    # propagated raw; the ticket pins the price snapshot and the hold.
    assert "place_wallet_hold(v_wallet, v_e.ticket_price_minor, NULL)" \
        in body
    assert "INSERT INTO event_tickets (event_id, attendee, price_minor," \
        " hold_id)" in body
    assert "VALUES (p_event, v_id, v_user, 'open', 'ticket_purchased')" \
        in body


def test_pay_held_internal_posts_paired_entries():
    body = _fn_body(MIGRATION, "_event_pay_held")
    assert "void_wallet_hold(p_hold)" in body
    assert "'transfer_out'" in body
    assert "'transfer_in'" in body
    assert "payer wallet unavailable (AMD-EVT-04)" in body
    assert "recipient wallet unavailable (AMD-EVT-04)" in body
    # Internal only — never granted.
    assert "GRANT EXECUTE ON FUNCTION _event_pay_held" not in MIGRATION


def test_check_in_never_gated_and_stamps_once():
    body = _fn_body(MIGRATION, "check_in_ticket")
    assert "app.transfer_settlement" not in body
    assert "v_e.organizer <> v_user" in body
    assert "v_t.state <> 'held' OR v_e.state <> 'open'" in body
    assert "'already_checked_in'" in body
    assert "SET checked_in_at = now()" in body
    assert "VALUES (v_t.event_id, p_ticket, v_user, 'held'," \
        in body


def test_dispute_moves_no_value():
    body = _fn_body(MIGRATION, "dispute_ticket")
    assert "app.transfer_settlement" not in body
    assert "v_t.attendee <> v_user" in body
    assert "v_t.state <> 'held'" in body


def test_complete_pays_held_and_leaves_disputed():
    body = _fn_body(MIGRATION, "complete_event")
    assert "app.transfer_settlement" in body
    assert "v_e.organizer <> v_user" in body
    assert "v_e.state <> 'open'" in body
    assert "'not_started'" in body
    # Only HELD tickets pay out; disputed stay put.
    assert "WHERE t.event_id = p_event AND t.state = 'held'" in body
    assert "_event_pay_held(r.hold_id, r.attendee, v_user," in body
    assert "SET state = 'settled', resolved_at = now()" in body
    assert "VALUES (p_event, v_user, 'open', 'completed')" in body


def test_cancel_refunds_every_live_ticket():
    body = _fn_body(MIGRATION, "cancel_event")
    assert "app.transfer_settlement" in body
    assert "v_e.organizer <> v_user" in body
    assert "v_e.state <> 'open'" in body
    # Held and disputed alike refund in the same statement.
    assert re.search(
        r"FROM event_tickets t\s+"
        r"WHERE t\.event_id = p_event\s+"
        r"AND t\.state IN \('held', 'disputed'\)", body)
    assert "PERFORM void_wallet_hold(r.hold_id)" in body
    assert "VALUES (p_event, v_user, 'open', 'cancelled')" in body


def test_resolution_is_moderated_and_two_way():
    body = _fn_body(MIGRATION, "resolve_event_ticket")
    assert "NOT app_moderator()" in body
    assert "app.transfer_settlement" in body
    assert "p_decision NOT IN ('refund', 'release')" in body
    assert "v_t.state <> 'disputed'" in body
    # Refund voids the hold back to the attendee.
    assert "PERFORM void_wallet_hold(v_t.hold_id)" in body
    # Release pays the hold to the organizer.
    assert "_event_pay_held(v_t.hold_id, v_t.attendee, v_e.organizer," \
        in body


def test_expiry_clock():
    body = _fn_body(MIGRATION, "expire_stale_events")
    assert "settlement gate required (AMD-EVT-06)" in body
    assert "l.starts_at < now() - interval '30 days'" in body
    # The auto-cancel refunds every live ticket and closes the listing.
    assert "PERFORM void_wallet_hold(t.hold_id)" in body
    assert "VALUES (e.event_id, t.ticket_id, NULL, t.state, 'refunded')" \
        in body
    assert "VALUES (e.event_id, NULL, 'open', 'cancelled')" in body


def test_dsar_export_and_reconciliation_carry_events():
    start = MIGRATION.index("CREATE OR REPLACE FUNCTION dsar_export")
    end = MIGRATION.index("$$;", start)
    dsar = MIGRATION[start:end]
    assert "'events', COALESCE(" in dsar
    assert "'eventId', l.event_id" in dsar
    assert "'ticketPriceMinor', l.ticket_price_minor" in dsar
    assert "'tickets', COALESCE(" in dsar
    # The earlier surfaces survive the redefinition.
    for key in ("'user'", "'transfers'", "'swaps'", "'services'",
                "'savings'", "'estates'", "'lending'", "'insurance'",
                "'onboardingApplications'", "'whatsapp'"):
        assert key in dsar, key
    for key in ("'openEventDisputes'", "'oldestEventDisputeSeconds'",
                "'stuckEventTickets'"):
        assert key in MIGRATION, key
    # The earlier queues survive the redefinition.
    for key in ("'openInsuranceDisputes'", "'openEstateDueDisputes'",
                "'openSavingsDisputes'", "'openServiceDisputes'",
                "'openSwapDisputes'", "'stuckInsurancePolicies'",
                "'stuckLendingLoans'"):
        assert key in MIGRATION, key


def test_grants():
    assert re.search(r"GRANT SELECT ON event_listings, event_tickets,"
                     r"\s+event_log\s+TO presence_app", MIGRATION)
    for name, sig in (
            ("create_event", "text, text, bigint, integer, timestamptz"),
            ("cancel_event", "uuid"),
            ("buy_ticket", "uuid"),
            ("check_in_ticket", "uuid"),
            ("dispute_ticket", "uuid"),
            ("complete_event", "uuid"),
            ("resolve_event_ticket", "uuid, text"),
            ("expire_stale_events", "")):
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
    assert "EVENT_MAX_PRICE_MINOR = 5_000_000" in EDGE_EVENTS
    assert "EVENT_MIN_CAPACITY = 1" in EDGE_EVENTS
    assert "EVENT_MAX_CAPACITY = 10_000" in EDGE_EVENTS
    assert "EVENT_MAX_LEAD_DAYS = 365" in EDGE_EVENTS
    assert "EVENT_AUTOCANCEL_DAYS = 30" in EDGE_EVENTS
    assert 'EVENT_CURRENCY = "NGN"' in EDGE_EVENTS
    assert '"open", "completed", "cancelled"' in EDGE_EVENTS
    assert '"held", "settled", "refunded", "disputed"' in EDGE_EVENTS
    assert '"concert", "meetup", "sports", "theatre", "conference", "other"' \
        in EDGE_EVENTS


def test_edge_routes_cover_the_surface():
    for route in (
        '"/v1/events"',
        '"/v1/events/open"',
        '"/v1/events/mine"',
        '"/v1/events/:eventId"',
        '"/v1/events/:eventId/cancel"',
        '"/v1/events/:eventId/tickets"',
        '"/v1/events/tickets/mine"',
        '"/v1/events/tickets/:ticketId/check-in"',
        '"/v1/events/tickets/:ticketId/dispute"',
        '"/v1/events/:eventId/complete"',
        '"/v1/moderation/events/disputed"',
        '"/v1/moderation/events/tickets/:ticketId/resolve"',
    ):
        assert route in EDGE_ROUTES, route
    # Value moves only inside withSettlement — the four value-touching
    # routes (cancel, purchase, complete, resolve); create, check-in,
    # dispute and the reads ride withRls.
    assert EDGE_ROUTES.count("withSettlement(") == 4
    # The moderation resolve runs under the moderator GUC.
    assert '"app.moderator"' in EDGE_ROUTES
    assert EDGE_ROUTES.count("preHandler: requireModerator") == 2
    # The rail kill switch answers 503 on every settlement path.
    assert "WalletRailUnavailable" in EDGE_ROUTES
    # Registered in the app and gated under the events vertical.
    assert 'import { registerEventsRoutes } from "./routes/events.js"' \
        in EDGE_APP
    assert "registerEventsRoutes(authed, ctx)" in EDGE_APP
    assert '[/^\\/v1\\/events(\\/|$)/, "events"]' in EDGE_VERTICALS


def test_edge_parsers_are_strict():
    # Exact key counts — a smuggled field refuses the body (FR-96/SEC-37).
    for count in ("1", "5"):
        assert f"keys.length !== {count}" in EDGE_EVENTS
    # The parsers pin the ceiling, the capacity band and the title band.
    assert "EVENT_MAX_PRICE_MINOR" in EDGE_EVENTS
    assert "EVENT_MIN_CAPACITY" in EDGE_EVENTS
    assert "title.length > 120" in EDGE_EVENTS
    # SEC-17: no government-identifier vocabulary in the edge modules.
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_EVENTS.lower())
    assert not re.search(r"passport|\bnin\b|\bbvn\b", EDGE_ROUTES.lower())


# ------------------------------------------------------------------ parity ---

def test_parity_mirrors_carry_the_events_mapping():
    # Batch 71 grew the catalogue 10 -> 22 with the expansion rows; batch
    # 76 lands the fifth feature surface — the mirrors must not move.
    assert '{"/v1/events", VerticalEvents}' in GO
    assert '("/v1/events", Vertical::Events)' in RUST
    assert '("/v1/events", "events")' in PYREF
    assert '("events", False, True, False, True, 130)' in PYREF
    assert "[CatalogueEntry; 22]" in RUST
    assert "[(&str, Vertical); 31]" in RUST


# ------------------------------------------------------------------ client ---

def test_client_mirror():
    assert "EVENT_MAX_PRICE_MINOR = 5_000_000" in CLIENT
    assert "EVENT_AUTOCANCEL_DAYS = 30" in CLIENT
    assert 'EVENT_CURRENCY = "NGN"' in CLIENT
    # The wire parsers refuse any smuggled field — exact key counts keyed
    # to the edge projections (listing 12, ticket 10, log 7).
    for count in ("12", "10", "7"):
        assert f"keys.length !== {count}" in CLIENT
    # The transition tables mirror the guards.
    assert '["open", "completed"]' in CLIENT
    assert '["open", "cancelled"]' in CLIENT
    assert '["held", "settled"]' in CLIENT
    assert '["held", "disputed"]' in CLIENT
    assert '["disputed", "refunded"]' in CLIENT
    # The 25 copy keys land in the registry.
    assert COPY.count('"ui.events.') == 25
    for key in ("ui.events.title", "ui.events.create", "ui.events.buy",
                "ui.events.cancel", "ui.events.complete",
                "ui.events.check-in", "ui.events.dispute",
                "ui.events.kyc-required"):
        assert f'"{key}"' in COPY, key


# ----------------------------------------------------------------- openapi ---

def test_openapi_documents_the_surface():
    doc = yaml.safe_load(OPENAPI)
    paths = doc["paths"]
    for path in (
        "/v1/events",
        "/v1/events/open",
        "/v1/events/mine",
        "/v1/events/{eventId}",
        "/v1/events/{eventId}/cancel",
        "/v1/events/{eventId}/tickets",
        "/v1/events/tickets/mine",
        "/v1/events/tickets/{ticketId}/check-in",
        "/v1/events/tickets/{ticketId}/dispute",
        "/v1/events/{eventId}/complete",
        "/v1/moderation/events/disputed",
        "/v1/moderation/events/tickets/{ticketId}/resolve",
    ):
        assert path in paths, path
    # Seven POSTs: create, cancel, purchase, check-in, dispute,
    # complete, resolve. Five GETs: open, mine-events, one event,
    # mine-tickets, the moderation queue.
    evt_paths = [p for p in paths
                 if p.startswith(("/v1/events", "/v1/moderation/events"))]
    assert len(evt_paths) == 12
    posts = sum(1 for p in evt_paths if "post" in paths[p])
    assert posts == 7
    gets = sum(1 for p in evt_paths if "get" in paths[p])
    assert gets == 5
    # The create schema is closed and pins the bounds.
    schema = paths["/v1/events"]["post"]["requestBody"][
        "content"]["application/json"]["schema"]
    assert schema["additionalProperties"] is False
    assert set(schema["required"]) == {
        "title", "category", "ticketPriceMinor", "capacity", "startsAt"}
    assert schema["properties"]["title"]["maxLength"] == 120
    assert schema["properties"]["ticketPriceMinor"]["maximum"] == 5000000
    assert schema["properties"]["capacity"]["minimum"] == 1
    assert schema["properties"]["capacity"]["maximum"] == 10000
    assert schema["properties"]["category"]["enum"] == [
        "concert", "meetup", "sports", "theatre", "conference", "other"]
    assert schema["properties"]["startsAt"]["format"] == "date-time"
    # The resolve schema is closed with the two decisions.
    resolve = paths[
        "/v1/moderation/events/tickets/{ticketId}/resolve"][
        "post"]["requestBody"]["content"]["application/json"]["schema"]
    assert resolve["additionalProperties"] is False
    assert resolve["properties"]["decision"]["enum"] == ["refund",
                                                         "release"]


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
    assert len(re.findall(r"\n    post:", OPENAPI[esc:comps])) == 78


def test_every_events_openapi_post_declares_idempotency():
    # The events block lands between the batch-75 insurance block and
    # the batch-62 onboarding paths; the window ends at the first
    # onboarding path.
    start = OPENAPI.index("  /v1/events:")
    section = OPENAPI[start:OPENAPI.index("  /v1/account/onboarding:",
                                          start)]
    posts = [m.start() for m in re.finditer(r"\n    post:", section)]
    assert len(posts) == 7  # create, cancel, purchase, check-in,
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
    assert "/docker-entrypoint-initdb.d/48_events.sql:ro" in COMPOSE
    assert "../db/migrations/0046_events.sql" in COMPOSE
    assert "--from-file=48_events.sql=db/migrations/0046_events.sql" \
        in K8S_README


def test_ux_doc_exists_and_carries_the_amendment():
    assert "AMD-EVT-01..06" in UX_DOC
    assert "events" in UX_DOC.lower()
    assert "What is deliberately NOT here" in UX_DOC
