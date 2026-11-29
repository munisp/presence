#!/usr/bin/env python3
"""AMD-ESC-03: full-chain migration rehearsal.

Applies every migration in db/migrations/ in lexical order against a scratch
PostgreSQL instance (pgserver), then exercises the escrow lifecycle end to
end — creation, milestone release, dispute, four-eyes resolution — plus the
marketplace composition, the dating filters, the vertical-flag lifecycle
(AMD-VERT-02..05), and the wallet conservation invariant.

The scratch cluster ships no contrib modules (the deploy image provides the
real ones; see deploy/postgres). The extension-provided surface is stubbed
before the chain is applied — the stubs, named here as the addendum requires:

  * CREATE EXTENSION lines are stripped (h3, postgis, pgcrypto, vector).
  * check_function_bodies is switched off for the apply phase (pg_dump
    style) so SQL-language definers over stubbed types still create.
  * geography(...) / geography / geometry / vector(N) / vector -> text.
  * The taxonomy embedding HNSW index degrades to plain btree.
  * CREATE DOMAIN h3index AS text; h3_cell_to_parent(cell,n) = cell;
    h3_get_resolution(cell) = 9 (matches the Lagos seed row).
  * digest(v, 'sha256') = core sha256(v::bytea); gen_random_bytes(n) is a
    sha256 stream (pgcrypto replacements; encode() is core).
  * ST_* over text: ST_IsValid = true, ST_NPoints = 100, ST_Area = 0,
    ST_Segmentize = identity, ST_Intersection = identity,
    ST_Intersects = false.
  * AMD-MAP (0040): h3_is_valid_cell = the 15-hex format check;
    h3_grid_disk = the centre cell only; h3_latlng_to_cell = the constant
    rehearsal cell, so venues_near_cell's match/no-match cases are
    exercised by cell choice; h3_cell_to_latlng / ST_Centroid /
    ST_AsGeoJSON = identity (fixtures store GeoJSON text, so the ::jsonb
    casts in the definers see real GeoJSON); ST_Distance = geofence text
    length — deterministic and distinct per fixture, so nearest-first
    ordering is assertable.

None of the stubs weaken the escrow checks: the rehearsal asserts outcomes,
states, holds, balances, and the four-eyes gate, none of which touch
extension behaviour.

Usage:  python3.11 scripts/rehearse_full_chain.py
Prints: rehearse_full_chain: N/N checks PASS
"""
from __future__ import annotations

import json
import re
import sys
import tempfile
import traceback
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MIGRATION_DIR = ROOT / "db" / "migrations"

FOUR_EYES_THRESHOLD = 1_000_000  # AMD-ESC-01: remaining minor above this gates

STUB_SQL = [
    "SET check_function_bodies = off",
    "CREATE DOMAIN h3index AS text",
    """CREATE FUNCTION h3_cell_to_parent(h3index, integer) RETURNS h3index
       LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$""",
    """CREATE FUNCTION h3_get_resolution(h3index) RETURNS integer
       LANGUAGE sql IMMUTABLE AS $$ SELECT 9 $$""",
    """CREATE FUNCTION digest(text, text) RETURNS bytea
       LANGUAGE sql IMMUTABLE AS $$ SELECT sha256($1::bytea) $$""",
    """CREATE FUNCTION gen_random_bytes(integer) RETURNS bytea
       LANGUAGE sql VOLATILE AS $$
       SELECT substr(sha256(random()::text::bytea)
                   || sha256(clock_timestamp()::text::bytea), 1, $1) $$""",
    """CREATE FUNCTION ST_IsValid(text) RETURNS boolean
       LANGUAGE sql IMMUTABLE AS $$ SELECT true $$""",
    """CREATE FUNCTION ST_NPoints(text) RETURNS integer
       LANGUAGE sql IMMUTABLE AS $$ SELECT 100 $$""",
    """CREATE FUNCTION ST_Area(text) RETURNS double precision
       LANGUAGE sql IMMUTABLE AS $$ SELECT 0::double precision $$""",
    """CREATE FUNCTION ST_Segmentize(text, double precision) RETURNS text
       LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$""",
    """CREATE FUNCTION ST_Intersection(text, text) RETURNS text
       LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$""",
    """CREATE FUNCTION ST_Intersects(text, text) RETURNS boolean
       LANGUAGE sql IMMUTABLE AS $$ SELECT false $$""",
    # AMD-MAP (0040) — see the module docstring for the stub semantics.
    """CREATE FUNCTION h3_is_valid_cell(h3index) RETURNS boolean
       LANGUAGE sql IMMUTABLE AS $$ SELECT $1::text ~ '^[0-9a-f]{15}$' $$""",
    """CREATE FUNCTION h3_grid_disk(h3index, integer) RETURNS SETOF h3index
       LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$""",
    """CREATE FUNCTION h3_latlng_to_cell(text, integer) RETURNS h3index
       LANGUAGE sql IMMUTABLE AS $$ SELECT '8928342e20fffff'::h3index $$""",
    """CREATE FUNCTION h3_cell_to_latlng(h3index) RETURNS text
       LANGUAGE sql IMMUTABLE AS $$ SELECT $1::text $$""",
    """CREATE FUNCTION ST_AsGeoJSON(text) RETURNS text
       LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$""",
    """CREATE FUNCTION ST_Centroid(text) RETURNS text
       LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$""",
    """CREATE FUNCTION ST_Distance(text, text) RETURNS double precision
       LANGUAGE sql IMMUTABLE AS $$
       SELECT char_length($1)::double precision $$""",
]


def transform(sql: str) -> str:
    """Strip extension loads and degrade extension types to text."""
    lines = [ln for ln in sql.splitlines()
             if not re.match(r"\s*CREATE EXTENSION", ln, re.IGNORECASE)]
    sql = "\n".join(lines)
    sql = re.sub(r"geography\([^)]*\)", "text", sql)
    sql = re.sub(r"\bgeography\b", "text", sql)
    sql = re.sub(r"\bgeometry\b", "text", sql)
    sql = re.sub(r"vector\(\s*\d+\s*\)", "text", sql)
    sql = re.sub(r"\bvector\b", "text", sql)
    sql = sql.replace("USING hnsw (embedding vector_cosine_ops)",
                      "USING btree (embedding)")
    return sql


class Rehearsal:
    def __init__(self) -> None:
        self.passed: list[str] = []
        self.total = 0

    def check(self, name: str, cond: bool, detail: str = "") -> None:
        self.total += 1
        if not cond:
            raise AssertionError(f"check failed: {name} {detail}")
        self.passed.append(name)


def main() -> int:
    import pgserver  # noqa: PLC0415
    import psycopg  # noqa: PLC0415
    from psycopg import pq  # noqa: PLC0415

    r = Rehearsal()
    tmp = tempfile.mkdtemp(prefix="presence-rehearsal-")
    srv = pgserver.get_server(tmp)
    conn = psycopg.connect(srv.get_uri(), autocommit=True)

    GUC = {
        "user": "app.user_id",
        "moderator": "app.moderator",
        "settlement": "app.transfer_settlement",
        "funding": "app.funding_callback",
        "venue_ops": "app.venue_ops",
        "kyc_callback": "app.kyc_callback",
        "whatsapp_callback": "app.whatsapp_callback",
    }

    def q(sql, params=(), **gucs):
        """Run one statement in a transaction with the given GUCs set."""
        with conn.transaction():
            for key, val in gucs.items():
                conn.execute("SELECT set_config(%s, %s, true)",
                             (GUC[key], str(val)))
            cur = conn.execute(sql, params)
            if cur.pgresult.status == pq.ExecStatus.TUPLES_OK:
                return cur.fetchall()
            return []

    def scalar(sql, params=(), **gucs):
        rows = q(sql, params, **gucs)
        return rows[0][0] if rows else None

    # ------------------------------------------------ phase 1: full chain --
    for stmt in STUB_SQL:
        conn.execute(stmt)
    files = sorted(MIGRATION_DIR.glob("*.sql"))
    for path in files:
        res = conn.pgconn.exec_(transform(path.read_text()).encode())
        if res.status not in (pq.ExecStatus.COMMAND_OK, pq.ExecStatus.TUPLES_OK):
            raise RuntimeError(
                f"migration {path.name} failed: {res.error_message.decode()}")
    r.check("chain_applied",
            len(files) == len(list(MIGRATION_DIR.glob('*.sql'))) > 0,
            f"{len(files)} migrations")
    r.check("batch58_tables",
            scalar("SELECT count(*) FROM pg_tables WHERE schemaname='public'"
                   " AND tablename IN ('escrow_resolve_approvals',"
                   " 'marketplace_listings', 'dating_profiles')") == 3)

    # ------------------------------------------------- phase 2: fixtures ---
    def mkuser(birth_year=1990):
        uid = str(uuid.uuid4())
        q("INSERT INTO users (user_id, birth_year, kyc_state)"
          " VALUES (%s, %s, 'verified')", (uid, birth_year))
        return uid

    payer, payee = mkuser(), mkuser()
    mod1, mod2 = mkuser(), mkuser()
    seller, buyer = mkuser(), mkuser()
    d1, d2, d3 = mkuser(), mkuser(), mkuser(1970)

    def wallet_of(owner):
        rows = q("SELECT outcome, wallet_id FROM create_wallet(%s)",
                 (owner,), user=owner)
        r.check("create_wallet", rows[0][0] == "created", str(rows))
        return str(rows[0][1])

    def balance(wallet):
        return scalar(
            "SELECT COALESCE((SELECT balance_after FROM wallet_entries"
            " WHERE wallet_id = %s ORDER BY entry_id DESC LIMIT 1), 0)",
            (wallet,))

    def fund(wallet, amount, ref):
        out = scalar("SELECT outcome FROM fund_wallet(%s, %s, %s)",
                     (wallet, amount, ref), funding="on", settlement="on")
        r.check("fund_wallet", out == "funded", f"{ref} -> {out}")

    sw1, sw2 = mkuser(), mkuser()
    wallets = {u: wallet_of(u) for u in (payer, payee, seller, buyer,
                                         sw1, sw2)}
    FUNDED = {payer: 8_000_000, payee: 0, seller: 0, buyer: 3_000_000,
              sw1: 2_000_000, sw2: 2_000_000}
    fund(wallets[payer], FUNDED[payer], "rehearsal-fund-payer-01")
    fund(wallets[buyer], FUNDED[buyer], "rehearsal-fund-buyer-01")
    fund(wallets[sw1], FUNDED[sw1], "rehearsal-fund-sw1-01")
    fund(wallets[sw2], FUNDED[sw2], "rehearsal-fund-sw2-01")

    # --------------------------------- phase 3: small escrow (no gate) -----
    rows = q("SELECT outcome, escrow_id FROM create_escrow(%s, %s::bigint[])",
             (payee, [200_000, 300_000]), user=payer, settlement="on")
    r.check("small_escrow_created", rows[0][0] == "created", str(rows))
    esc_small = str(rows[0][1])
    r.check("small_escrow_milestones",
            scalar("SELECT count(*) FROM escrow_milestones"
                   " WHERE escrow_id = %s AND state = 'pending'",
                   (esc_small,)) == 2)
    r.check("small_escrow_hold",
            scalar("SELECT h.state FROM wallet_holds h"
                   " JOIN escrow_agreements e ON e.hold_id = h.hold_id"
                   " WHERE e.escrow_id = %s", (esc_small,)) == "pending")
    out = scalar("SELECT release_escrow_milestone(%s, %s::smallint)",
                 (esc_small, 1), user=payer, settlement="on")
    r.check("milestone_one_released", out == "released", out)
    r.check("payee_partial_balance",
            balance(wallets[payee]) == 200_000,
            str(balance(wallets[payee])))
    out = scalar("SELECT release_escrow_milestone(%s, %s::smallint)",
                 (esc_small, 2), user=payer, settlement="on")
    r.check("small_escrow_completed", out == "completed", out)
    r.check("small_escrow_state",
            scalar("SELECT state FROM escrow_agreements WHERE escrow_id = %s",
                   (esc_small,)) == "completed")
    r.check("small_escrow_conservation",
            balance(wallets[payer]) == FUNDED[payer] - 500_000
            and balance(wallets[payee]) == 500_000)

    # --------------------- phase 4: big escrow — four-eyes refund ----------
    rows = q("SELECT outcome, escrow_id FROM create_escrow(%s, %s::bigint[])",
             (payee, [1_500_000]), user=payer, settlement="on")
    esc_big = str(rows[0][1])
    r.check("big_escrow_created", rows[0][0] == "created", str(rows))
    out = scalar("SELECT dispute_escrow(%s)", (esc_big,),
                 user=payee, settlement="on")
    r.check("big_escrow_disputed", out == "disputed", out)
    r.check("disputed_at_stamped",
            scalar("SELECT disputed_at IS NOT NULL FROM escrow_agreements"
                   " WHERE escrow_id = %s", (esc_big,)) is True)
    out = scalar("SELECT resolve_escrow(%s, 'refund')", (esc_big,),
                 user=mod1, moderator="on", settlement="on")
    r.check("four_eyes_gate", out == "approval_required", out)
    appr = scalar("SELECT approval_id FROM escrow_resolve_approvals"
                  " WHERE escrow_id = %s AND state = 'pending'",
                  (esc_big,))
    r.check("approval_row_terms",
            appr is not None
            and scalar("SELECT remaining_minor FROM escrow_resolve_approvals"
                       " WHERE approval_id = %s", (appr,)) == 1_500_000
            and str(scalar("SELECT proposed_by FROM escrow_resolve_approvals"
                           " WHERE approval_id = %s", (appr,))) == mod1)
    r.check("no_value_moved_on_gate",
            scalar("SELECT state FROM escrow_agreements WHERE escrow_id = %s",
                   (esc_big,)) == "disputed"
            and scalar("SELECT count(*) FROM escrow_milestones"
                       " WHERE escrow_id = %s AND state = 'pending'",
                       (esc_big,)) == 1
            and balance(wallets[payer]) == FUNDED[payer] - 500_000)
            # ^ a pending hold parks funds without writing an entry
    out = scalar("SELECT approve_escrow_resolution(%s)", (appr,),
                 user=mod1, moderator="on", settlement="on")
    r.check("self_approval_refused", out == "self_approval", out)
    out = scalar("SELECT reject_escrow_resolution(%s)", (appr,),
                 user=mod2, moderator="on")
    r.check("reject_recorded",
            out == "rejected"
            and scalar("SELECT state FROM escrow_resolve_approvals"
                       " WHERE approval_id = %s", (appr,)) == "rejected"
            and str(scalar("SELECT decided_by FROM escrow_resolve_approvals"
                           " WHERE approval_id = %s", (appr,))) == mod2, out)
    r.check("escrow_still_disputed_after_reject",
            scalar("SELECT state FROM escrow_agreements WHERE escrow_id = %s",
                   (esc_big,)) == "disputed")
    out = scalar("SELECT resolve_escrow(%s, 'refund')", (esc_big,),
                 user=mod2, moderator="on", settlement="on")
    r.check("reproposal_after_reject", out == "approval_required", out)
    appr2 = scalar("SELECT approval_id FROM escrow_resolve_approvals"
                   " WHERE escrow_id = %s AND state = 'pending'", (esc_big,))
    out = scalar("SELECT approve_escrow_resolution(%s)", (appr2,),
                 user=mod1, moderator="on", settlement="on")
    r.check("second_pair_resolves", out == "resolved", out)
    r.check("refund_conservation",
            scalar("SELECT state FROM escrow_agreements WHERE escrow_id = %s",
                   (esc_big,)) == "refunded"
            and scalar("SELECT count(*) FROM escrow_milestones"
                       " WHERE escrow_id = %s AND state = 'refunded'",
                       (esc_big,)) == 1
            and scalar("SELECT h.state FROM wallet_holds h"
                       " JOIN escrow_agreements e ON e.hold_id = h.hold_id"
                       " WHERE e.escrow_id = %s", (esc_big,)) == "voided"
            and balance(wallets[payer]) == FUNDED[payer] - 500_000
            and balance(wallets[payee]) == 500_000)

    # ---------- phase 5: four-eyes release + per-decision approval match ---
    rows = q("SELECT outcome, escrow_id FROM create_escrow(%s, %s::bigint[])",
             (payee, [2_000_000]), user=payer, settlement="on")
    esc_rel = str(rows[0][1])
    scalar("SELECT dispute_escrow(%s)", (esc_rel,), user=payer,
           settlement="on")
    out = scalar("SELECT resolve_escrow(%s, 'refund')", (esc_rel,),
                 user=mod1, moderator="on", settlement="on")
    r.check("release_dispute_gated", out == "approval_required", out)
    # A release proposal while a refund approval pends must NOT match it.
    out = scalar("SELECT resolve_escrow(%s, 'release')", (esc_rel,),
                 user=mod2, moderator="on", settlement="on")
    r.check("approval_matches_decision", out == "approval_required", out)
    r.check("one_pending_per_escrow",
            scalar("SELECT count(*) FROM escrow_resolve_approvals"
                   " WHERE escrow_id = %s AND state = 'pending'",
                   (esc_rel,)) == 1)
    scalar("SELECT reject_escrow_resolution(approval_id)"
           " FROM escrow_resolve_approvals"
           " WHERE escrow_id = %s AND state = 'pending'",
           (esc_rel,), user=mod2, moderator="on")
    out = scalar("SELECT resolve_escrow(%s, 'release')", (esc_rel,),
                 user=mod2, moderator="on", settlement="on")
    r.check("release_reproposal_gated", out == "approval_required", out)
    appr3 = scalar("SELECT approval_id FROM escrow_resolve_approvals"
                   " WHERE escrow_id = %s AND state = 'pending'", (esc_rel,))
    out = scalar("SELECT approve_escrow_resolution(%s)", (appr3,),
                 user=mod1, moderator="on", settlement="on")
    r.check("release_approved_resolves", out == "resolved", out)
    r.check("release_conservation",
            scalar("SELECT state FROM escrow_agreements WHERE escrow_id = %s",
                   (esc_rel,)) == "completed"
            and balance(wallets[payee]) == 500_000 + 2_000_000
            and balance(wallets[payer]) == FUNDED[payer] - 500_000 - 2_000_000)

    # ------------- phase 6: below-threshold dispute stays single-moderator -
    rows = q("SELECT outcome, escrow_id FROM create_escrow(%s, %s::bigint[])",
             (payee, [600_000]), user=payer, settlement="on")
    esc_low = str(rows[0][1])
    scalar("SELECT dispute_escrow(%s)", (esc_low,), user=payee,
           settlement="on")
    out = scalar("SELECT resolve_escrow(%s, 'refund')", (esc_low,),
                 user=mod1, moderator="on", settlement="on")
    r.check("below_threshold_ungated", out == "resolved", out)
    r.check("below_threshold_no_approval_row",
            scalar("SELECT count(*) FROM escrow_resolve_approvals"
                   " WHERE escrow_id = %s", (esc_low,)) == 0)
    r.check("below_threshold_refunded",
            scalar("SELECT state FROM escrow_agreements WHERE escrow_id = %s",
                   (esc_low,)) == "refunded")

    # ---------------------------------- phase 7: marketplace composition ---
    q("INSERT INTO taxonomy_nodes (node_id, label, kind, sensitive, depth)"
      " VALUES ('goods.electronics', 'Electronics', 'category', false, 1)")
    r.check("lagos_market_seeded",
            scalar("SELECT count(*) FROM market_config"
                   " WHERE market_id = 'lagos' AND active") == 1)
    rows = q("SELECT outcome, listing_id FROM create_listing"
             " ('item', 'goods.electronics', %s, 'lagos')",
             (300_000,), user=seller)
    r.check("listing_created", rows[0][0] == "created", str(rows))
    lst_small = str(rows[0][1])
    out = scalar("SELECT list_listing(%s)", (lst_small,), user=seller)
    r.check("listing_listed", out == "listed", out)
    rows = q("SELECT outcome, order_id FROM purchase_listing(%s)",
             (lst_small,), user=buyer, settlement="on")
    r.check("purchase_created", rows[0][0] == "purchased", str(rows))
    ord_small = str(rows[0][1])
    r.check("purchase_escrow_composed",
            scalar("SELECT e.state FROM escrow_agreements e"
                   " JOIN marketplace_orders o ON o.escrow_id = e.escrow_id"
                   " WHERE o.order_id = %s", (ord_small,)) == "active")
    out = scalar("SELECT confirm_purchase(%s)", (ord_small,),
                 user=buyer, settlement="on")
    r.check("purchase_confirmed", out == "completed", out)
    r.check("purchase_settled",
            scalar("SELECT state FROM marketplace_orders WHERE order_id = %s",
                   (ord_small,)) == "completed"
            and scalar("SELECT state FROM marketplace_listings"
                       " WHERE listing_id = %s", (lst_small,)) == "sold"
            and balance(wallets[seller]) >= 300_000)
    seller_after_sale = balance(wallets[seller])

    rows = q("SELECT outcome, listing_id FROM create_listing"
             " ('item', 'goods.electronics', %s, 'lagos')",
             (2_000_000,), user=seller)
    lst_big = str(rows[0][1])
    scalar("SELECT list_listing(%s)", (lst_big,), user=seller)
    rows = q("SELECT outcome, order_id FROM purchase_listing(%s)",
             (lst_big,), user=buyer, settlement="on")
    ord_big = str(rows[0][1])
    out = scalar("SELECT dispute_purchase(%s)",
                 (ord_big,), user=buyer, settlement="on")
    r.check("purchase_disputed", out == "disputed", out)
    out = scalar("SELECT resolve_purchase(%s, 'refund')", (ord_big,),
                 user=mod1, moderator="on", settlement="on")
    r.check("marketplace_four_eyes_passthrough",
            out == "approval_required", out)
    appr4 = scalar("SELECT a.approval_id FROM escrow_resolve_approvals a"
                   " JOIN marketplace_orders o ON o.escrow_id = a.escrow_id"
                   " WHERE o.order_id = %s AND a.state = 'pending'",
                   (ord_big,))
    out = scalar("SELECT approve_escrow_resolution(%s)", (appr4,),
                 user=mod2, moderator="on", settlement="on")
    r.check("marketplace_approved_resolves", out == "resolved", out)
    order_state = scalar("SELECT state FROM marketplace_orders"
                         " WHERE order_id = %s", (ord_big,))
    listing_state = scalar("SELECT state FROM marketplace_listings"
                           " WHERE listing_id = %s", (lst_big,))
    buyer_bal = balance(wallets[buyer])
    seller_bal = balance(wallets[seller])
    r.check("marketplace_refund_conservation",
            order_state == "refunded"
            and listing_state == "listed"
            and buyer_bal == FUNDED[buyer] - 300_000
            and seller_bal == seller_after_sale,
            f"order={order_state} listing={listing_state}"
            f" buyer={buyer_bal} seller={seller_bal}"
            f" seller_after_sale={seller_after_sale}")

    # ----------------------------------------- phase 8: dating smoke -------
    out = scalar("SELECT set_dating_preferences('female', ARRAY['male'],"
                 " 'long_term', 25::smallint, 40::smallint)", (), user=d1)
    r.check("dating_prefs_recorded", out == "recorded", out)
    out = scalar("SELECT set_dating_preferences('male', ARRAY['female'],"
                 " 'long_term', 25::smallint, 40::smallint)", (), user=d2)
    r.check("dating_prefs_second", out == "recorded", out)
    out = scalar("SELECT set_dating_preferences('male', ARRAY['female'],"
                 " 'long_term', 25::smallint, 40::smallint)", (), user=d3)
    r.check("dating_compatible_match",
            scalar("SELECT dating_compatible(%s)", (d2,), user=d1) is True)
    r.check("dating_compatible_age_out",
            scalar("SELECT dating_compatible(%s)", (d3,), user=d1) is False)
    rows = q("SELECT peer FROM dating_filter_candidates(%s::uuid[])",
             ([d2, d3],), user=d1)
    r.check("dating_filter_candidates",
            [str(x[0]) for x in rows] == [d2], str(rows))
    rows = q("SELECT peer FROM dating_filter_candidates(%s::uuid[])",
             ([d2],), user=buyer)  # buyer has no dating profile
    r.check("dating_filter_inert_without_profile",
            [str(x[0]) for x in rows] == [d2], str(rows))

    # -------------------------------------- phase 8b: vertical flags -----
    # AMD-VERT-01..05: default-on, definer-only writes, locked core,
    # eligibility re-proof, all-or-nothing batch validation.
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"dating": false}', "onboarding"), user=d1)
    r.check("verticals_disable", out == "updated", out)
    r.check("verticals_disabled_narrows",
            scalar("SELECT vertical_enabled(%s)", ("dating",), user=d1)
            is False)
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"dating": true}', "settings"), user=d1)
    r.check("verticals_enable", out == "updated", out)
    r.check("verticals_enabled_restores",
            scalar("SELECT vertical_enabled(%s)", ("dating",), user=d1)
            is True)
    # The locked core refuses narrowing; affirming it is accepted.
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"discovery": false}', "settings"), user=d1)
    r.check("verticals_locked_core", out == "locked", out)
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"discovery": true}', "settings"), user=d1)
    r.check("verticals_locked_affirm", out == "updated", out)
    r.check("verticals_locked_still_on",
            scalar("SELECT vertical_enabled(%s)", ("discovery",), user=d1)
            is True)
    # Unknown keys, non-boolean values and empty patches refuse the batch.
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"bogus": true}', "settings"), user=d1)
    r.check("verticals_unknown_refused", out == "unknown_vertical", out)
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"dating": "yes"}', "settings"), user=d1)
    r.check("verticals_non_boolean_refused", out == "invalid_patch", out)
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ("{}", "settings"), user=d1)
    r.check("verticals_empty_refused", out == "invalid_patch", out)
    # Eligibility: a non-KYC caller can always narrow but cannot re-enable
    # a gated vertical.
    unv = str(uuid.uuid4())
    q("INSERT INTO users (user_id, birth_year, kyc_state)"
      " VALUES (%s, 1990, 'pending')", (unv,))
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"dating": false}', "onboarding"), user=unv)
    r.check("verticals_narrow_never_gated", out == "updated", out)
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"dating": true}', "settings"), user=unv)
    r.check("verticals_enable_requires_kyc", out == "kyc_required", out)
    # Batch 71 (AMD-VXT-01..03): the expansion rows join the catalogue.
    # The two deliberate opt-ins resolve off by default even for a fully
    # verified adult; the other expansion verticals default on.
    r.check("verticals_expansion_investments_opt_in",
            scalar("SELECT vertical_enabled(%s)", ("investments",), user=d1)
            is False)
    r.check("verticals_expansion_adult_opt_in",
            scalar("SELECT vertical_enabled(%s)", ("adult",), user=d1)
            is False)
    r.check("verticals_expansion_default_on",
            scalar("SELECT vertical_enabled(%s)", ("savings",), user=d1)
            is True)
    # A verified adult can enable the adult vertical explicitly.
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"adult": true}', "settings"), user=d1)
    r.check("verticals_expansion_adult_enable", out == "updated", out)
    r.check("verticals_expansion_adult_enabled",
            scalar("SELECT vertical_enabled(%s)", ("adult",), user=d1)
            is True)
    # An underage caller can never enable an adult-gated expansion
    # vertical, even with verified KYC.
    kid = str(uuid.uuid4())
    q("INSERT INTO users (user_id, birth_year, kyc_state)"
      " VALUES (%s, extract(year FROM now())::int - 17, 'verified')",
      (kid,))
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"adult": true}', "settings"), user=kid)
    r.check("verticals_expansion_underage_refused",
            out == "underage", out)
    # A non-KYC caller can never enable a KYC-gated expansion vertical.
    out = scalar("SELECT set_user_verticals(%s::jsonb, %s)",
                 ('{"savings": true}', "settings"), user=unv)
    r.check("verticals_expansion_enable_requires_kyc",
            out == "kyc_required", out)
    # The read model: twenty-two rows in catalogue order with effective
    # state (the batch-71 expansion appended at sort 90..200).
    rows = q("SELECT vertical, locked, eligible, enabled, explicit_choice"
             " FROM list_my_verticals()", (), user=d1)
    r.check("verticals_read_model_shape",
            len(rows) == 22
            and rows[0][0] == "discovery" and rows[0][1] is True
            and [str(x[0]) for x in rows] == [
                "discovery", "venues", "groups", "dating", "marketplace",
                "services", "payments", "trust", "introductions",
                "serendipity", "savings", "estates", "lending",
                "insurance", "events", "jobs", "utilities", "investments",
                "logistics", "education", "health", "adult"],
            str(rows[:2]))

    # -------------------------------------- phase 8c: barter swaps -------
    # AMD-SWP-01..05: category-cover matching over the TR-18 closure,
    # hold-at-propose, bond-backed confirmation, dispute -> moderated
    # release/refund with optional forfeiture, and the expiry clocks.
    q("INSERT INTO taxonomy_nodes (node_id, label, kind, sensitive, depth)"
      " VALUES ('goods', 'Goods', 'category', false, 0),"
      "        ('goods.vehicles', 'Vehicles', 'category', false, 1)")
    q("INSERT INTO taxonomy_closure (node_id, ancestor_id, hops, decay)"
      " VALUES ('goods.vehicles', 'goods', 1, 0.8)")
    r.check("swap_covers_closure_path",
            scalar("SELECT swap_category_covers('goods', 'goods.vehicles')")
            is True)
    r.check("swap_covers_self_not_descendant",
            scalar("SELECT swap_category_covers('goods.vehicles', 'goods')")
            is False)

    def mk_swap(user, have, wants, value, name):
        rows = q("SELECT outcome, swap_listing_id FROM create_swap_listing"
                 " (%s, %s::text[], %s, 'lagos')",
                 (have, wants, value), user=user)
        r.check(name, rows[0][0] == "created", str(rows))
        return str(rows[0][1])

    l1 = mk_swap(sw1, "goods.vehicles", ["goods.electronics"], 400_000,
                 "swap_listing_one_created")
    l2 = mk_swap(sw2, "goods.electronics", ["goods"], 400_000,
                 "swap_listing_two_created")
    r.check("swap_compatible_pair",
            scalar("SELECT swap_compatible(%s, %s)", (l1, l2)) is True)
    r.check("swap_compatible_self_refused",
            scalar("SELECT swap_compatible(%s, %s)", (l1, l1)) is False)
    rows = q("SELECT swap_listing_id FROM swap_candidates()", (), user=sw2)
    r.check("swap_candidates_reciprocal",
            [str(x[0]) for x in rows] == [l1], str(rows))
    rows = q("SELECT swap_listing_id FROM swap_candidates()", (), user=buyer)
    r.check("swap_candidates_require_own_listing", rows == [], str(rows))

    # Flow 1: propose with a balancer + bond, accept, dual confirm settles.
    sw1_start = balance(wallets[sw1])
    sw2_start = balance(wallets[sw2])
    rows = q("SELECT outcome, agreement_id FROM propose_swap"
             " (%s, %s, %s, true)", (l1, l2, 100_000),
             user=sw1, settlement="on")
    r.check("swap_proposed", rows[0][0] == "proposed", str(rows))
    agr1 = str(rows[0][1])
    r.check("swap_hold_at_propose",
            scalar("SELECT h.state FROM wallet_holds h"
                   " JOIN swap_agreements a ON a.balance_hold_id = h.hold_id"
                   " WHERE a.agreement_id = %s", (agr1,)) == "pending"
            and scalar("SELECT count(*) FROM swap_listings"
                       " WHERE swap_listing_id IN (%s, %s)"
                       " AND state = 'held'", (l1, l2)) == 2)
    out = scalar("SELECT respond_swap(%s, true)", (agr1,),
                 user=sw2, settlement="on")
    r.check("swap_respond_requires_bond", out == "bond_required", out)
    rows = q("SELECT outcome, swap_bond_id FROM stake_swap_bond(%s)",
             (agr1,), user=sw1, settlement="on")
    r.check("swap_bond_one_staked", rows[0][0] == "staked", str(rows))
    rows = q("SELECT outcome, swap_bond_id FROM stake_swap_bond(%s)",
             (agr1,), user=sw2, settlement="on")
    r.check("swap_bond_two_staked", rows[0][0] == "staked", str(rows))
    out = scalar("SELECT respond_swap(%s, true)", (agr1,),
                 user=sw2, settlement="on")
    r.check("swap_accepted", out == "accepted", out)
    out = scalar("SELECT confirm_swap_exchange(%s)", (agr1,),
                 user=sw1, settlement="on")
    r.check("swap_first_confirm", out == "confirmed", out)
    out = scalar("SELECT confirm_swap_exchange(%s)", (agr1,),
                 user=sw2, settlement="on")
    r.check("swap_completed", out == "completed", out)
    r.check("swap_settlement_conservation",
            balance(wallets[sw1]) == sw1_start - 100_000
            and balance(wallets[sw2]) == sw2_start + 100_000
            and scalar("SELECT count(*) FROM swap_bonds"
                       " WHERE agreement_id = %s AND state = 'released'",
                       (agr1,)) == 2
            and scalar("SELECT count(*) FROM swap_listings"
                       " WHERE swap_listing_id IN (%s, %s)"
                       " AND state = 'swapped'", (l1, l2)) == 2
            and scalar("SELECT count(*) FROM swap_events"
                       " WHERE agreement_id = %s AND to_state = 'completed'",
                       (agr1,)) == 1)

    # Flow 2: the proposer cancels an unanswered proposal; the unwind voids
    # the balancer hold and relists both listings.
    l3 = mk_swap(sw1, "goods.vehicles", ["goods.electronics"], 300_000,
                 "swap_listing_three_created")
    l4 = mk_swap(sw2, "goods.electronics", ["goods"], 300_000,
                 "swap_listing_four_created")
    rows = q("SELECT outcome, agreement_id FROM propose_swap"
             " (%s, %s, %s, false)", (l3, l4, 50_000),
             user=sw1, settlement="on")
    agr2 = str(rows[0][1])
    out = scalar("SELECT cancel_swap(%s)", (agr2,), user=sw1, settlement="on")
    r.check("swap_cancelled_by_proposer", out == "cancelled", out)
    r.check("swap_cancel_unwinds",
            scalar("SELECT h.state FROM wallet_holds h"
                   " JOIN swap_agreements a ON a.balance_hold_id = h.hold_id"
                   " WHERE a.agreement_id = %s", (agr2,)) == "voided"
            and scalar("SELECT count(*) FROM swap_listings"
                       " WHERE swap_listing_id IN (%s, %s)"
                       " AND state = 'listed'", (l3, l4)) == 2)

    # Flow 3: dispute an accepted swap; a moderated refund voids the
    # balancer and relists.
    l5 = mk_swap(sw1, "goods.vehicles", ["goods.electronics"], 300_000,
                 "swap_listing_five_created")
    l6 = mk_swap(sw2, "goods.electronics", ["goods"], 300_000,
                 "swap_listing_six_created")
    rows = q("SELECT outcome, agreement_id FROM propose_swap"
             " (%s, %s, %s, false)", (l5, l6, 50_000),
             user=sw1, settlement="on")
    agr3 = str(rows[0][1])
    out = scalar("SELECT respond_swap(%s, true)", (agr3,),
                 user=sw2, settlement="on")
    r.check("swap_three_accepted", out == "accepted", out)
    out = scalar("SELECT dispute_swap(%s)", (agr3,), user=sw2)
    r.check("swap_disputed", out == "disputed", out)
    out = scalar("SELECT resolve_swap(%s, 'refund')", (agr3,),
                 user=mod1, moderator="on", settlement="on")
    r.check("swap_refund_resolved", out == "resolved", out)
    r.check("swap_refund_unwinds",
            scalar("SELECT state FROM swap_agreements"
                   " WHERE agreement_id = %s", (agr3,)) == "cancelled"
            and scalar("SELECT count(*) FROM swap_listings"
                       " WHERE swap_listing_id IN (%s, %s)"
                       " AND state = 'listed'", (l5, l6)) == 2
            and scalar("SELECT h.state FROM wallet_holds h"
                       " JOIN swap_agreements a"
                       "   ON a.balance_hold_id = h.hold_id"
                       " WHERE a.agreement_id = %s", (agr3,)) == "voided")

    # Flow 4: moderated release with a bond forfeiture — the wronged party
    # is paid, never the platform (AMD-SWP-04).
    l7 = mk_swap(sw1, "goods.vehicles", ["goods.electronics"], 300_000,
                 "swap_listing_seven_created")
    l8 = mk_swap(sw2, "goods.electronics", ["goods"], 300_000,
                 "swap_listing_eight_created")
    rows = q("SELECT outcome, agreement_id FROM propose_swap"
             " (%s, %s, %s, true)", (l7, l8, 50_000),
             user=sw1, settlement="on")
    agr4 = str(rows[0][1])
    rows = q("SELECT outcome, swap_bond_id FROM stake_swap_bond(%s)",
             (agr4,), user=sw1, settlement="on")
    r.check("swap_four_bond_one", rows[0][0] == "staked", str(rows))
    rows = q("SELECT outcome, swap_bond_id FROM stake_swap_bond(%s)",
             (agr4,), user=sw2, settlement="on")
    r.check("swap_four_bond_two", rows[0][0] == "staked", str(rows))
    bond_sw2 = str(rows[0][1])
    out = scalar("SELECT respond_swap(%s, true)", (agr4,),
                 user=sw2, settlement="on")
    r.check("swap_four_accepted", out == "accepted", out)
    out = scalar("SELECT dispute_swap(%s)", (agr4,), user=sw1)
    r.check("swap_four_disputed", out == "disputed", out)
    sw1_mid = balance(wallets[sw1])
    sw2_mid = balance(wallets[sw2])
    out = scalar("SELECT resolve_swap(%s, 'release', %s::uuid)",
                 (agr4, bond_sw2), user=mod1, moderator="on",
                 settlement="on")
    r.check("swap_release_resolved", out == "resolved", out)
    r.check("swap_forfeit_pays_counterparty",
            balance(wallets[sw1]) == sw1_mid + 50_000
            and balance(wallets[sw2]) == sw2_mid - 50_000
            and scalar("SELECT state FROM swap_bonds"
                       " WHERE swap_bond_id = %s",
                       (bond_sw2,)) == "forfeited"
            and scalar("SELECT state FROM swap_agreements"
                       " WHERE agreement_id = %s", (agr4,)) == "completed")

    # Flow 5: an unanswered proposal expires at 72 h — cancelled, unwound,
    # relisted. Aging bypasses the row guards via the replica role.
    l9 = mk_swap(sw1, "goods.vehicles", ["goods.electronics"], 300_000,
                 "swap_listing_nine_created")
    l10 = mk_swap(sw2, "goods.electronics", ["goods"], 300_000,
                  "swap_listing_ten_created")
    rows = q("SELECT outcome, agreement_id FROM propose_swap"
             " (%s, %s, %s, false)", (l9, l10, 50_000),
             user=sw1, settlement="on")
    agr5 = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE swap_agreements"
                 "   SET created_at = now() - interval '73 hours'"
                 " WHERE agreement_id = %s", (agr5,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_swaps()", (), settlement="on")
    r.check("swap_proposal_expired", n == 1, str(n))
    r.check("swap_expiry_unwinds",
            scalar("SELECT state FROM swap_agreements"
                   " WHERE agreement_id = %s", (agr5,)) == "cancelled"
            and scalar("SELECT count(*) FROM swap_listings"
                       " WHERE swap_listing_id IN (%s, %s)"
                       " AND state = 'listed'", (l9, l10)) == 2)

    # Flow 6: an accepted swap with no completed exchange escalates to
    # disputed at 168 h (keyed on decided_at), then moderation refunds it.
    l11 = mk_swap(sw1, "goods.vehicles", ["goods.electronics"], 300_000,
                  "swap_listing_eleven_created")
    l12 = mk_swap(sw2, "goods.electronics", ["goods"], 300_000,
                  "swap_listing_twelve_created")
    rows = q("SELECT outcome, agreement_id FROM propose_swap"
             " (%s, %s, %s, false)", (l11, l12, 0),
             user=sw1, settlement="on")
    agr6 = str(rows[0][1])
    out = scalar("SELECT respond_swap(%s, true)", (agr6,),
                 user=sw2, settlement="on")
    r.check("swap_six_accepted", out == "accepted", out)
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE swap_agreements"
                 "   SET created_at = now() - interval '169 hours',"
                 "       decided_at = now() - interval '169 hours'"
                 " WHERE agreement_id = %s", (agr6,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_swaps()", (), settlement="on")
    r.check("swap_accepted_escalates", n == 1, str(n))
    r.check("swap_escalated_to_dispute",
            scalar("SELECT state FROM swap_agreements"
                   " WHERE agreement_id = %s", (agr6,)) == "disputed")
    out = scalar("SELECT resolve_swap(%s, 'refund')", (agr6,),
                 user=mod1, moderator="on", settlement="on")
    r.check("swap_escalation_refunded", out == "resolved", out)

    # The expirer refuses to run with the settlement rail off (value moves
    # on the unwind path), and the event log is append-only.
    try:
        scalar("SELECT expire_stale_swaps()")
        r.check("swap_expire_requires_settlement", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the expirer MUST raise
        r.check("swap_expire_requires_settlement",
                "AMD-SWP-03" in str(exc), str(exc)[:200])
    try:
        q("DELETE FROM swap_events")
        r.check("swap_events_guard_blocks_delete", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("swap_events_guard_blocks_delete",
                "AMD-SWP-05" in str(exc), str(exc)[:200])

    # AMD-SWP-05: the swap surface joins the DSAR export and the swap
    # dispute queue joins reconciliation.
    exp = scalar("SELECT dsar_export(%s)", (sw1,), user=sw1)
    r.check("swap_dsar_export",
            exp is not None and "swaps" in exp
            and len(exp["swaps"]["listings"]) >= 1
            and len(exp["swaps"]["agreements"]) >= 4,
            str(exp)[:200])
    rec_swap = scalar("SELECT wallet_reconciliation()", (),
                      user=mod1, moderator="on")
    r.check("swap_reconciliation_keys",
            rec_swap is not None
            and all(k in rec_swap for k in (
                "openSwapDisputes", "oldestSwapDisputeSeconds",
                "stuckSwaps"))
            and rec_swap["openSwapDisputes"] == 0,
            str(rec_swap)[:200])

    # ------------------------- phase 8d: service bookings ----------------
    # AMD-SVC-01..05: escrow-composed bookings on service-kind listings —
    # the listing stays listed, the provider start stops the ghosting
    # clock, milestone confirmation delegates to the escrow release, and
    # moderation inherits the AMD-ESC-01 four-eyes gate with the booking
    # resolved identically on the direct and the approved paths.
    svc1, svc2, svc3 = mkuser(), mkuser(), mkuser()
    wallets[svc1] = wallet_of(svc1)
    wallets[svc2] = wallet_of(svc2)
    wallets[svc3] = wallet_of(svc3)
    FUNDED[svc1] = 4_000_000
    fund(wallets[svc1], FUNDED[svc1], "rehearsal-fund-svc1-01")

    rows = q("SELECT outcome, listing_id FROM create_listing"
             " ('service', 'goods.electronics', %s, 'lagos')",
             (500_000,), user=svc2)
    r.check("svc_listing_created", rows[0][0] == "created", str(rows))
    lst_svc = str(rows[0][1])
    out = scalar("SELECT list_listing(%s)", (lst_svc,), user=svc2)
    r.check("svc_listing_listed", out == "listed", out)
    rows = q("SELECT outcome, listing_id FROM create_listing"
             " ('item', 'goods.electronics', %s, 'lagos')",
             (100_000,), user=seller)
    lst_item = str(rows[0][1])
    out = scalar("SELECT list_listing(%s)", (lst_item,), user=seller)
    r.check("svc_item_listing_listed", out == "listed", out)

    # Refusals the definer owns: gate off, wrong kind, self, bad milestone
    # count, insufficient funds.
    rows = q("SELECT outcome FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 100_000, 1), user=svc1)
    r.check("svc_book_gate_off", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM book_service(%s, %s, %s::smallint)",
             (lst_item, 100_000, 1), user=svc1, settlement="on")
    r.check("svc_book_not_a_service", rows[0][0] == "not_a_service", str(rows))
    rows = q("SELECT outcome FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 100_000, 1), user=svc2, settlement="on")
    r.check("svc_book_self_refused", rows[0][0] == "self", str(rows))
    rows = q("SELECT outcome FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 100_000, 13), user=svc1, settlement="on")
    r.check("svc_book_milestones_bound",
            rows[0][0] == "invalid_milestones", str(rows))
    rows = q("SELECT outcome FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 100_000, 1), user=svc3, settlement="on")
    r.check("svc_book_insufficient_funds",
            rows[0][0] == "insufficient_funds", str(rows))

    # Flow A: the happy path — book 600k in 2 milestones, start, confirm
    # both; the last release completes escrow and booking together.
    rows = q("SELECT outcome, booking_id FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 600_000, 2), user=svc1, settlement="on")
    r.check("svc_booked", rows[0][0] == "booked", str(rows))
    bk_a = str(rows[0][1])
    r.check("svc_booking_composed",
            scalar("SELECT b.state FROM service_bookings b"
                   " WHERE b.booking_id = %s", (bk_a,)) == "accepted"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN service_bookings b ON b.escrow_id = e.escrow_id"
                       " WHERE b.booking_id = %s", (bk_a,)) == "active"
            and scalar("SELECT state FROM marketplace_listings"
                       " WHERE listing_id = %s", (lst_svc,)) == "listed")
    r.check("svc_milestone_even_split",
            scalar("SELECT array_agg(amount_minor ORDER BY seq)"
                   " FROM escrow_milestones m"
                   " JOIN service_bookings b ON b.escrow_id = m.escrow_id"
                   " WHERE b.booking_id = %s", (bk_a,)) == [300_000, 300_000])
    out = scalar("SELECT start_service(%s)", (bk_a,), user=svc1)
    r.check("svc_start_provider_only", out == "forbidden", out)
    out = scalar("SELECT start_service(%s)", (bk_a,), user=svc2)
    r.check("svc_started", out == "started", out)
    out = scalar("SELECT confirm_service_milestone(%s, 1::smallint)",
                 (bk_a,), user=svc2, settlement="on")
    r.check("svc_confirm_customer_only", out == "forbidden", out)
    out = scalar("SELECT confirm_service_milestone(%s, 1::smallint)",
                 (bk_a,), user=svc1, settlement="on")
    r.check("svc_milestone_one_confirmed", out == "confirmed", out)
    out = scalar("SELECT confirm_service_milestone(%s, 2::smallint)",
                 (bk_a,), user=svc1, settlement="on")
    r.check("svc_last_milestone_completes", out == "completed", out)
    r.check("svc_completion_conservation",
            balance(wallets[svc2]) == 600_000
            and scalar("SELECT state FROM service_bookings"
                       " WHERE booking_id = %s", (bk_a,)) == "completed"
            and scalar("SELECT count(*) FROM service_events"
                       " WHERE booking_id = %s"
                       " AND to_state = 'milestone_confirmed'", (bk_a,)) == 1
            and scalar("SELECT count(*) FROM service_events"
                       " WHERE booking_id = %s AND to_state = 'completed'",
                       (bk_a,)) == 1)

    # Flow B: dispute mid-progress; a moderated refund returns the
    # remaining milestone and cancels the booking (below the four-eyes
    # threshold — resolves directly).
    rows = q("SELECT outcome, booking_id FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 400_000, 2), user=svc1, settlement="on")
    bk_b = str(rows[0][1])
    out = scalar("SELECT start_service(%s)", (bk_b,), user=svc2)
    r.check("svc_b_started", out == "started", out)
    out = scalar("SELECT confirm_service_milestone(%s, 1::smallint)",
                 (bk_b,), user=svc1, settlement="on")
    r.check("svc_b_milestone_one", out == "confirmed", out)
    out = scalar("SELECT dispute_service(%s)", (bk_b,), user=svc1)
    r.check("svc_b_disputed", out == "disputed", out)
    out = scalar("SELECT resolve_service(%s, 'refund')", (bk_b,),
                 user=mod1, moderator="on", settlement="on")
    r.check("svc_b_refund_resolved", out == "resolved", out)
    r.check("svc_b_refund_conservation",
            balance(wallets[svc2]) == 800_000
            and scalar("SELECT state FROM service_bookings"
                       " WHERE booking_id = %s", (bk_b,)) == "cancelled")

    # Flow C: above the four-eyes floor — the release request is recorded,
    # no value moves, the booking stays disputed; the second moderator's
    # approval resolves the booking identically (the b58 lesson).
    rows = q("SELECT outcome, booking_id FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 1_500_000, 1), user=svc1, settlement="on")
    bk_c = str(rows[0][1])
    out = scalar("SELECT dispute_service(%s)", (bk_c,), user=svc2)
    r.check("svc_c_disputed", out == "disputed", out)
    svc2_mid = balance(wallets[svc2])
    out = scalar("SELECT resolve_service(%s, 'release')", (bk_c,),
                 user=mod1, moderator="on", settlement="on")
    r.check("svc_c_four_eyes_gate", out == "approval_required", out)
    r.check("svc_c_no_value_on_gate",
            balance(wallets[svc2]) == svc2_mid
            and scalar("SELECT state FROM service_bookings"
                       " WHERE booking_id = %s", (bk_c,)) == "disputed")
    appr_svc = scalar("SELECT a.approval_id FROM escrow_resolve_approvals a"
                      " JOIN service_bookings b ON b.escrow_id = a.escrow_id"
                      " WHERE b.booking_id = %s AND a.state = 'pending'",
                      (bk_c,))
    r.check("svc_c_approval_recorded", appr_svc is not None)
    out = scalar("SELECT approve_escrow_resolution(%s)", (appr_svc,),
                 user=mod2, moderator="on", settlement="on")
    r.check("svc_c_second_pair_resolves", out == "resolved", out)
    r.check("svc_c_booking_propagated",
            scalar("SELECT state FROM service_bookings"
                   " WHERE booking_id = %s", (bk_c,)) == "completed"
            and scalar("SELECT completed_at IS NOT NULL"
                       " FROM service_bookings"
                       " WHERE booking_id = %s", (bk_c,)) is True
            and scalar("SELECT count(*) FROM service_events"
                       " WHERE booking_id = %s AND to_state = 'completed'"
                       " AND actor = %s", (bk_c, mod2)) == 1
            and balance(wallets[svc2]) == svc2_mid + 1_500_000)

    # Flow D: the ghosting clock — an accepted booking the provider never
    # starts auto-refunds at 168 h. Aging bypasses the row guards via the
    # replica role.
    svc1_before_d = balance(wallets[svc1])
    rows = q("SELECT outcome, booking_id FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 200_000, 1), user=svc1, settlement="on")
    bk_d = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE service_bookings"
                 "   SET created_at = now() - interval '169 hours'"
                 " WHERE booking_id = %s", (bk_d,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_services()", (), settlement="on")
    r.check("svc_ghost_booking_expired", n == 1, str(n))
    r.check("svc_ghost_refund_walks_legal_path",
            scalar("SELECT state FROM service_bookings"
                   " WHERE booking_id = %s", (bk_d,)) == "cancelled"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN service_bookings b ON b.escrow_id = e.escrow_id"
                       " WHERE b.booking_id = %s", (bk_d,)) == "refunded"
            and scalar("SELECT h.state FROM wallet_holds h"
                       " JOIN escrow_agreements e ON e.hold_id = h.hold_id"
                       " JOIN service_bookings b ON b.escrow_id = e.escrow_id"
                       " WHERE b.booking_id = %s", (bk_d,)) == "voided"
            and balance(wallets[svc1]) == svc1_before_d)

    # Flow E: stalled work escalates — an in_progress booking with no
    # completion for 30 days moves to disputed, then moderation refunds.
    rows = q("SELECT outcome, booking_id FROM book_service(%s, %s, %s::smallint)",
             (lst_svc, 200_000, 1), user=svc1, settlement="on")
    bk_e = str(rows[0][1])
    out = scalar("SELECT start_service(%s)", (bk_e,), user=svc2)
    r.check("svc_e_started", out == "started", out)
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE service_bookings"
                 "   SET started_at = now() - interval '31 days'"
                 " WHERE booking_id = %s", (bk_e,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_services()", (), settlement="on")
    r.check("svc_stale_work_escalates", n == 1, str(n))
    r.check("svc_e_disputed_by_clock",
            scalar("SELECT state FROM service_bookings"
                   " WHERE booking_id = %s", (bk_e,)) == "disputed")
    out = scalar("SELECT resolve_service(%s, 'refund')", (bk_e,),
                 user=mod1, moderator="on", settlement="on")
    r.check("svc_e_refunded", out == "resolved", out)

    # The expirer refuses to run with the settlement rail off (value moves
    # on the refund path), and the event log is append-only.
    try:
        scalar("SELECT expire_stale_services()")
        r.check("svc_expire_requires_settlement", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the expirer MUST raise
        r.check("svc_expire_requires_settlement",
                "AMD-SVC-04" in str(exc), str(exc)[:200])
    try:
        q("DELETE FROM service_events")
        r.check("svc_events_guard_blocks_delete", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("svc_events_guard_blocks_delete",
                "AMD-SVC-05" in str(exc), str(exc)[:200])

    # AMD-SVC-05: the services surface joins the DSAR export and the
    # service dispute queue joins reconciliation.
    exp = scalar("SELECT dsar_export(%s)", (svc1,), user=svc1)
    r.check("svc_dsar_export",
            exp is not None and "services" in exp
            and len(exp["services"]) >= 5
            and all("role" in b and "counterparty" in b
                    for b in exp["services"]),
            str(exp)[:200])
    rec_svc = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("svc_reconciliation_keys",
            rec_svc is not None
            and all(k in rec_svc for k in (
                "openServiceDisputes", "oldestServiceDisputeSeconds",
                "stuckServices"))
            and rec_svc["openServiceDisputes"] == 0
            and rec_svc["stuckServices"] == 0,
            str(rec_svc)[:200])

    # AMD-SVC-01: `services` holds its catalogue row (sort 45) and resolves
    # through the vertical_enabled definer like every other. Batch 71 grew
    # the catalogue to twenty-two rows (AMD-VXT-01).
    r.check("svc_vertical_catalogue_row",
            scalar("SELECT sort_order FROM vertical_catalogue"
                   " WHERE vertical = 'services'") == 45
            and scalar("SELECT count(*) FROM vertical_catalogue") == 22)
    r.check("svc_vertical_default_on",
            scalar("SELECT vertical_enabled('services')", (),
                   user=svc1) is True)
    out = scalar("SELECT set_user_verticals('{\"services\": false}'::jsonb,"
                 " 'settings')", (), user=svc1)
    r.check("svc_vertical_narrowed", out == "updated", out)
    r.check("svc_vertical_narrowed_resolves_off",
            scalar("SELECT vertical_enabled('services')", (),
                   user=svc1) is False)
    out = scalar("SELECT set_user_verticals('{\"services\": true}'::jsonb,"
                 " 'settings')", (), user=svc1)
    r.check("svc_vertical_restored", out == "updated", out)


    # ------------------------- phase 8e: stakeholder onboarding -----------
    # AMD-ONB-01..06: governed applications for the non-consumer kinds —
    # KYC-verified prerequisite, per-kind payload validation, four-eyes
    # moderation decisions with mandatory rejection reasons, venue
    # provisioning as a prospect with the venue_accounts binding and the
    # separate venue-ops activation, the consumer KYC review loop and the
    # stepper read model.
    onb_new = str(uuid.uuid4())
    q("INSERT INTO users (user_id, birth_year, kyc_state)"
      " VALUES (%s, 1992, 'pending')", (onb_new,))
    onb_app, onb_prov, onb_mod2 = mkuser(), mkuser(), mkuser()

    poly = json.dumps({"name": "Rooftop Lounge",
                       "polygon": [[3.37, 6.45], [3.38, 6.45],
                                   [3.38, 6.46], [3.37, 6.46]],
                       "statement": "We run a rooftop venue in Yaba."})
    out = scalar("SELECT outcome FROM submit_onboarding_application"
                 " ('venue_partner', %s::jsonb)", (poly,), user=onb_new)
    r.check("onb_unverified_refused", out == "kyc_required", out)
    rows = q("SELECT outcome, application_id FROM submit_onboarding_application"
             " ('venue_partner', %s::jsonb)", (poly,), user=onb_app)
    r.check("onb_submitted", rows[0][0] == "submitted", str(rows))
    onb_app_id = str(rows[0][1])
    rows = q("SELECT outcome, application_id FROM submit_onboarding_application"
             " ('venue_partner', %s::jsonb)", (poly,), user=onb_app)
    r.check("onb_resubmit_idempotent",
            rows[0][0] == "already_open" and str(rows[0][1]) == onb_app_id,
            str(rows))

    bad_poly = json.dumps({"name": "Rooftop Lounge",
                           "polygon": [[3.37, 6.45], [3.38, 6.45]],
                           "statement": "We run a rooftop venue in Yaba."})
    out = scalar("SELECT outcome FROM submit_onboarding_application"
                 " ('venue_partner', %s::jsonb)", (bad_poly,), user=onb_prov)
    r.check("onb_bad_polygon", out == "invalid_payload", out)
    bad_key = json.dumps({"termsVersion": "v1.0",
                          "statement": "I sell refurbished phones.",
                          "extra": True})
    out = scalar("SELECT outcome FROM submit_onboarding_application"
                 " ('provider', %s::jsonb)", (bad_key,), user=onb_prov)
    r.check("onb_bad_key_refused", out == "invalid_payload", out)
    bad_terms = json.dumps({"termsVersion": "1.0",
                            "statement": "I sell refurbished phones."})
    out = scalar("SELECT outcome FROM submit_onboarding_application"
                 " ('provider', %s::jsonb)", (bad_terms,), user=onb_prov)
    r.check("onb_bad_terms_refused", out == "invalid_payload", out)
    out = scalar("SELECT outcome FROM submit_onboarding_application"
                 " ('astrology', %s::jsonb)", (bad_terms,), user=onb_prov)
    r.check("onb_unknown_kind", out == "unknown_kind", out)

    out = scalar("SELECT outcome FROM decide_onboarding_application"
                 " (%s, 'approved', NULL)", (onb_app_id,), user=onb_app)
    r.check("onb_decide_needs_moderator", out == "forbidden", out)
    # Four-eyes: the applicant moderates but may never decide their own.
    rows = q("SELECT application_id FROM submit_onboarding_application"
             " ('provider', %s::jsonb)",
             (json.dumps({"termsVersion": "v1.0",
                          "statement": "I sell refurbished phones."}),),
             user=onb_mod2)
    onb_self_id = str(rows[0][0])
    out = scalar("SELECT outcome FROM decide_onboarding_application"
                 " (%s, 'approved', NULL)", (onb_self_id,),
                 user=onb_mod2, moderator="on")
    r.check("onb_four_eyes", out == "four_eyes", out)
    out = scalar("SELECT outcome FROM decide_onboarding_application"
                 " (%s, 'rejected', NULL)", (onb_app_id,),
                 user=mod1, moderator="on")
    r.check("onb_reject_needs_reason", out == "reason_required", out)
    out = scalar("SELECT outcome FROM decide_onboarding_application"
                 " (%s, 'rejected', %s)",
                 (onb_self_id, "The statement names no market presence."),
                 user=mod1, moderator="on")
    r.check("onb_rejected", out == "rejected", out)
    r.check("onb_rejection_reason_visible",
            scalar("SELECT decision_reason FROM onboarding_applications"
                   " WHERE application_id = %s", (onb_self_id,))
            == "The statement names no market presence.")

    # Venue approval provisions the prospect and binds the operator.
    rows = q("SELECT outcome, venue_id FROM decide_onboarding_application"
             " (%s, 'approved', NULL)", (onb_app_id,),
             user=mod1, moderator="on")
    r.check("onb_venue_approved", rows[0][0] == "approved", str(rows))
    onb_venue = str(rows[0][1])
    r.check("onb_venue_prospect",
            scalar("SELECT partner_status || ':' || active FROM venues"
                   " WHERE venue_id = %s", (onb_venue,)) == "prospect:false")
    r.check("onb_owner_bound",
            scalar("SELECT role FROM venue_accounts WHERE venue_id = %s"
                   " AND user_id = %s", (onb_venue, onb_app)) == "owner")
    r.check("onb_decided_immutable",
            scalar("SELECT outcome FROM decide_onboarding_application"
                   " (%s, 'approved', NULL)", (onb_app_id,),
                   user=mod2, moderator="on") == "not_pending")

    # The prospect goes live only through the separate venue-ops act.
    q("SELECT venue_activate(%s, %s)", (onb_venue, onb_mod2), venue_ops="on")
    r.check("onb_venue_live",
            scalar("SELECT partner_status || ':' || active FROM venues"
                   " WHERE venue_id = %s", (onb_venue,)) == "active:true")
    try:
        q("SELECT venue_activate(%s, %s)", (onb_venue, onb_mod2))
        r.check("onb_activate_twice_refused", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the definer MUST raise
        r.check("onb_activate_twice_refused",
                "venue is not a prospect" in str(exc), str(exc)[:200])

    # The consumer KYC loop: request, idempotency, worklist, decision
    # clears the stamp, re-request after rejection.
    out = scalar("SELECT request_kyc_review()", user=onb_new)
    r.check("onb_kyc_requested", out == "recorded", out)
    out = scalar("SELECT request_kyc_review()", user=onb_new)
    r.check("onb_kyc_request_idempotent", out == "already_requested", out)
    r.check("onb_kyc_queue_lists",
            scalar("SELECT count(*) FROM kyc_review_queue()",
                   (), moderator="on") == 1)
    out = scalar("SELECT record_kyc_decision(%s, 'mod1', 'rejected', NULL)",
                 (onb_new,), moderator="on")
    r.check("onb_kyc_rejected", out == "recorded", out)
    r.check("onb_kyc_stamp_cleared",
            scalar("SELECT kyc_review_requested_at IS NULL FROM users"
                   " WHERE user_id = %s", (onb_new,)) is True)
    out = scalar("SELECT request_kyc_review()", user=onb_new)
    r.check("onb_kyc_rerequest", out == "recorded", out)
    out = scalar("SELECT request_kyc_review()", user=onb_app)
    r.check("onb_kyc_verified_not_requestable", out == "not_requestable", out)
    # rejected -> pending -> verified is the legal re-review path.
    out = scalar("SELECT record_kyc_decision(%s, 'mod1', 'pending', NULL)",
                 (onb_new,), moderator="on")
    r.check("onb_kyc_back_to_pending", out == "recorded", out)
    r.check("onb_kyc_redecision_clears_stamp",
            scalar("SELECT kyc_review_requested_at IS NULL FROM users"
                   " WHERE user_id = %s", (onb_new,)) is True)
    out = scalar("SELECT record_kyc_decision(%s, 'mod1', 'verified', NULL)",
                 (onb_new,), moderator="on")
    r.check("onb_kyc_verified", out == "recorded", out)

    # The stepper: age -> kyc -> avatar -> verticals, then complete.
    doc = scalar("SELECT onboarding_status()", user=onb_new)
    r.check("onb_status_shape",
            doc is not None
            and doc["kycState"] == "verified"
            and doc["ageDeclared"] is False
            and doc["avatarSet"] is False
            and doc["verticalsChosen"] is False
            and doc["complete"] is False,
            str(doc))
    q("UPDATE users SET age_declared_at = now() WHERE user_id = %s", (onb_new,))
    q("INSERT INTO user_identities (user_id, handle, avatar_key,"
      " avatar_set_at) VALUES (%s, %s, 'sunrise', now())",
      (onb_new, "onb-" + onb_new[:8]))
    out = scalar("SELECT set_user_verticals(%s::jsonb, 'onboarding')",
                 (json.dumps({"venues": True}),), user=onb_new)
    r.check("onb_verticals_chosen", out == "updated", out)
    doc = scalar("SELECT onboarding_status()", user=onb_new)
    r.check("onb_complete", doc is not None and doc["complete"] is True,
            str(doc))

    # Withdrawal discipline and the offboard binding revocation.
    rows = q("SELECT application_id FROM submit_onboarding_application"
             " ('provider', %s::jsonb)",
             (json.dumps({"termsVersion": "v1.2",
                          "statement": "I tailor agbada in Surulere."}),),
             user=onb_prov)
    onb_prov_id = str(rows[0][0])
    out = scalar("SELECT withdraw_onboarding_application(%s)",
                 (onb_prov_id,), user=onb_app)
    r.check("onb_withdraw_other_refused", out == "forbidden", out)
    out = scalar("SELECT withdraw_onboarding_application(%s)",
                 (onb_prov_id,), user=onb_prov)
    r.check("onb_withdrawn", out == "withdrawn", out)
    out = scalar("SELECT withdraw_onboarding_application(%s)",
                 (onb_prov_id,), user=onb_prov)
    r.check("onb_withdraw_decided_refused", out == "not_pending", out)
    rows = q("SELECT application_id FROM submit_onboarding_application"
             " ('provider', %s::jsonb)",
             (json.dumps({"termsVersion": "v2.0",
                          "statement": "I repair generators in Ikeja."}),),
             user=onb_app)
    r.check("onb_second_application_opens", rows is not None and len(rows) == 1,
            str(rows))
    r.check("onb_queue_pending_first",
            scalar("SELECT status FROM onboarding_review_queue() LIMIT 1",
                   (), moderator="on") == "pending")
    q("SELECT venue_offboard(%s, %s)", (onb_venue, onb_mod2), venue_ops="on")
    r.check("onb_offboard_revokes_bindings",
            scalar("SELECT count(*) FROM venue_accounts WHERE venue_id = %s",
                   (onb_venue,)) == 0)
    r.check("onb_audit_trail",
            scalar("SELECT count(*) FROM admin_audit WHERE target_id IN"
                   " (%s, %s) AND action IN ('onboarding.submitted',"
                   " 'onboarding.approved', 'onboarding.rejected',"
                   " 'venue.provisioned', 'venue.activate',"
                   " 'venue.offboard', 'venue.bindings_revoked')",
                   (onb_app_id, onb_venue)) >= 5)
    rec = scalar("SELECT dsar_export(%s)", (onb_app,))
    r.check("onb_dsar_inclusion",
            rec is not None
            and "onboardingApplications" in rec
            and rec["onboardingApplications"][0]["kind"] == "venue_partner"
            and rec["onboardingApplications"][0]["status"] == "approved"
            and "kycReviewRequestedAt" in rec["user"],
            str(rec)[:200])

    # ------------------------- phase 8f: OpenKYC verification sessions -----
    # AMD-KYC-06..10: the session ledger, the liveness challenge digest,
    # the verdict composition under app.kyc_callback, the review routing
    # and the purge receipt — end to end on the real definer chain.
    import hashlib  # noqa: PLC0415

    def kyc_digest(seed: str) -> str:
        return hashlib.sha256(seed.encode()).hexdigest()

    def pending_user():
        uid = mkuser()
        q("UPDATE users SET kyc_state = 'pending' WHERE user_id = %s", (uid,))
        return uid

    def kyc_issue(uid, seed):
        rows = q("SELECT outcome, session_id FROM issue_kyc_session(%s, %s)",
                 (kyc_digest(seed), 600), user=uid)
        return rows[0][0], (str(rows[0][1]) if rows[0][1] else None)

    def kyc_complete(session, seed, outcome, kind="id_card", over18=True,
                     valid=True, auth=0.9, live=0.9, **gucs):
        rows = q("SELECT complete_kyc_session(%s, %s, %s, %s, %s, %s,"
                 " %s::numeric, %s::numeric, %s)",
                 (session, kyc_digest(seed), outcome, "travel_document"
                  if outcome == "review" else "id_card",
                  over18, valid, auth, live, "openkyc:rehearsal"), **gucs)
        return rows[0][0]

    k1 = pending_user()
    out, k1_session = kyc_issue(k1, "k1-challenge")
    r.check("ok_issue", out == "issued", out)
    r.check("ok_digest_pinned", scalar(
        "SELECT challenge_digest FROM kyc_sessions WHERE session_id = %s",
        (k1_session,)) == kyc_digest("k1-challenge"))
    out, _ = kyc_issue(k1, "k1-again")
    r.check("ok_already_open", out == "already_open", out)
    out, _ = kyc_issue(payer, "verified-user")
    r.check("ok_verified_member_refused", out == "not_requestable", out)
    rows = q("SELECT outcome FROM issue_kyc_session(%s, %s)",
             ("not-a-digest", 600), user=pending_user())
    r.check("ok_bad_digest_refused", rows[0][0] == "invalid_challenge", str(rows))
    out, _ = kyc_issue(pending_user(), "bad-ttl")
    rows = q("SELECT outcome FROM issue_kyc_session(%s, %s)",
             (kyc_digest("bad-ttl-2"), 30), user=pending_user())
    r.check("ok_bad_ttl_refused", rows[0][0] == "invalid_ttl", str(rows))

    # AMD-KYC-09: the callback GUC is mandatory; the digest is re-checked.
    out = kyc_complete(k1_session, "k1-challenge", "verified")
    r.check("ok_complete_needs_callback", out == "forbidden", out)
    out = kyc_complete(k1_session, "k1-wrong", "verified", kyc_callback="on")
    r.check("ok_challenge_mismatch", out == "challenge_mismatch", out)

    # The verified path composes record_kyc_decision and closes the row.
    out = kyc_complete(k1_session, "k1-challenge", "verified", kyc_callback="on")
    r.check("ok_verified_path", out == "completed", out)
    r.check("ok_user_verified",
            scalar("SELECT kyc_state FROM users WHERE user_id = %s", (k1,))
            == "verified")
    r.check("ok_session_closed",
            scalar("SELECT state FROM kyc_sessions WHERE session_id = %s",
                   (k1_session,)) == "verified")
    out = kyc_complete(k1_session, "k1-challenge", "verified", kyc_callback="on")
    r.check("ok_verdict_replay", out == "replayed", out)

    # AMD-KYC-08: a verified verdict without the over-18 fact is
    # unrepresentable — the storage CHECK refuses the whole transaction.
    k2 = pending_user()
    out, k2_session = kyc_issue(k2, "k2-challenge")
    r.check("ok_k2_issued", out == "issued", out)
    try:
        kyc_complete(k2_session, "k2-challenge", "verified", over18=False,
                     kyc_callback="on")
        r.check("ok_verified_requires_over18", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the CHECK MUST raise
        r.check("ok_verified_requires_over18",
                "kyc_sessions" in str(exc), str(exc)[:200])
    r.check("ok_failed_verdict_atomic",
            scalar("SELECT kyc_state FROM users WHERE user_id = %s", (k2,))
            == "pending")
    r.check("ok_failed_session_still_open",
            scalar("SELECT state FROM kyc_sessions WHERE session_id = %s",
                   (k2_session,)) == "issued")

    # The rejected path, then the legal rejected -> pending -> verified walk.
    out = kyc_complete(k2_session, "k2-challenge", "rejected", over18=False,
                       auth=0.2, live=0.2, kyc_callback="on")
    r.check("ok_rejected_path", out == "completed", out)
    r.check("ok_user_rejected",
            scalar("SELECT kyc_state FROM users WHERE user_id = %s", (k2,))
            == "rejected")
    out, k2_second = kyc_issue(k2, "k2-second")
    r.check("ok_rejected_member_reopens", out == "issued", out)
    out = kyc_complete(k2_second, "k2-second", "verified", kyc_callback="on")
    r.check("ok_walk_completed", out == "completed", out)
    r.check("ok_walk_verified",
            scalar("SELECT kyc_state FROM users WHERE user_id = %s", (k2,))
            == "verified")

    # AMD-KYC-09: the review verdict routes to the manual worklist instead
    # of auto-deciding; a moderator decision then closes the loop.
    k3 = pending_user()
    out, k3_session = kyc_issue(k3, "k3-challenge")
    out = kyc_complete(k3_session, "k3-challenge", "review",
                       auth=0.66, live=0.65, kyc_callback="on")
    r.check("ok_review_routed", out == "review_routed", out)
    r.check("ok_review_not_decided",
            scalar("SELECT kyc_state FROM users WHERE user_id = %s", (k3,))
            == "pending")
    r.check("ok_review_stamp",
            scalar("SELECT kyc_review_requested_at IS NOT NULL FROM users"
                   " WHERE user_id = %s", (k3,)) is True)
    rows = q("SELECT session_id FROM kyc_session_queue()",
             user=mod1, moderator="on")
    r.check("ok_review_queue", str(rows[0][0]) == k3_session, str(rows))
    q("SELECT record_kyc_decision(%s, %s, %s, %s)",
      (k3, "mod-console", "verified", "manual-ref"),
      user=mod1, moderator="on")
    r.check("ok_review_manual_close",
            scalar("SELECT kyc_state FROM users WHERE user_id = %s", (k3,))
            == "verified")
    r.check("ok_review_stamp_cleared",
            scalar("SELECT kyc_review_requested_at IS NULL FROM users"
                   " WHERE user_id = %s", (k3,)) is True)

    # Expiry: the sweeper ages out an issued session; a late verdict is
    # refused as expired.
    k4 = pending_user()
    out, k4_session = kyc_issue(k4, "k4-challenge")
    q("UPDATE kyc_sessions SET expires_at = now() - interval '1 second'"
      " WHERE session_id = %s", (k4_session,))
    swept = scalar("SELECT expire_kyc_sessions()")
    r.check("ok_expiry_sweep", swept >= 1, str(swept))
    r.check("ok_session_expired",
            scalar("SELECT state FROM kyc_sessions WHERE session_id = %s",
                   (k4_session,)) == "expired")
    out = kyc_complete(k4_session, "k4-challenge", "verified", kyc_callback="on")
    r.check("ok_late_verdict_refused", out == "replayed", out)

    # The ledger: events are append-only and the purge receipt precedes the
    # decision; the audit trail covers the session lifecycle.
    names = [row[0] for row in q(
        "SELECT event FROM kyc_session_events WHERE session_id = %s"
        " ORDER BY event_id", (k1_session,))]
    r.check("ok_event_order",
            names == ["issued", "capture_purged", "decided"], str(names))
    try:
        q("DELETE FROM kyc_session_events")
        r.check("ok_events_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("ok_events_guard", "AMD-KYC-08" in str(exc), str(exc)[:200])
    audits = scalar("SELECT count(*) FROM admin_audit"
                    " WHERE action LIKE %s", ("kyc.session.%",))
    r.check("ok_session_audits", audits >= 4, str(audits))

    # AMD-KYC-02/08: the ledger columns are exactly the pinned set — no
    # capture, name, number or birth-date column can sneak in.
    cols = {row[0] for row in q(
        "SELECT column_name FROM information_schema.columns"
        " WHERE table_name = 'kyc_sessions'")}
    r.check("ok_minimisation_columns", cols == {
        "session_id", "applicant", "state", "challenge_digest",
        "issued_at", "expires_at", "decided_at", "credential_kind",
        "over_18", "credential_valid", "authenticity_score",
        "liveness_score", "provider_ref"}, str(sorted(cols)))

    # The member read model projects state and timestamps only; the FR-62
    # export gains the session record.
    rows = q("SELECT session_id, state FROM my_kyc_session()", user=k1)
    r.check("ok_my_session", str(rows[0][0]) == k1_session
            and rows[0][1] == "verified", str(rows))
    exp = str(scalar("SELECT dsar_export(%s)", (k1,), user=k1))
    r.check("ok_dsar_kyc_sessions", "kycSessions" in exp
            and k1_session in exp, exp[:200])

    # ------------------------- phase 8g: NULL-safe GUC gates (hardening) ---
    # The batch-63 finding: a custom GUC never set in a SESSION reads NULL
    # through current_setting(..., true), and `IF NOT (NULL) THEN` skips a
    # refusal. The main connection cannot prove the fix — its placeholders
    # have stuck at '' since the first moderator call — so a fresh
    # connection (no GUC ever set) exercises the production cold-connection
    # case exactly.
    conn2 = psycopg.connect(srv.get_uri(), autocommit=True)

    def q2(sql, params=()):
        cur = conn2.execute(sql, params)
        if cur.pgresult.status == pq.ExecStatus.TUPLES_OK:
            return cur.fetchall()
        return []

    # The console helpers answer FALSE, never NULL, on a cold session.
    rows = q2("SELECT app_moderator(), app_taxonomist(),"
              " app_analyst(), app_venue_ops()")
    r.check("ok_helpers_false_not_null",
            list(rows[0]) == [False, False, False, False], str(rows))

    # record_kyc_decision refuses with neither gate set — pre-fix this
    # bypassed and would have VERIFIED a pending member with no authority.
    cold_user = pending_user()
    rows = q2("SELECT record_kyc_decision(%s, 'cold-probe', 'verified',"
              " NULL)", (cold_user,))
    r.check("ok_decision_needs_gate_cold", rows[0][0] == "forbidden",
            str(rows))
    r.check("ok_cold_decision_noop",
            scalar("SELECT kyc_state FROM users WHERE user_id = %s",
                   (cold_user,)) == "pending")

    # complete_kyc_session refuses without the callback GUC, cold.
    cold_user2 = pending_user()
    out, cold_session = kyc_issue(cold_user2, "cold-session")
    r.check("ok_cold_issue", out == "issued", out)
    rows = q2("SELECT complete_kyc_session(%s, %s, 'verified', 'id_card',"
              " true, true, 0.9::numeric, 0.9::numeric, 'openkyc:cold')",
              (cold_session, kyc_digest("cold-session")))
    r.check("ok_complete_needs_callback_cold", rows[0][0] == "forbidden",
            str(rows))

    # A moderator gate and a venue-ops gate refuse cold — the systemic case
    # the NULL hole exposed across every `IF NOT app_*()` call site. Only
    # app.user_id is set, so the probes reach the gate itself.
    conn2.execute("SELECT set_config('app.user_id', %s, false)", (mod1,))
    rows = q2("SELECT outcome FROM decide_onboarding_application"
              " (%s, 'approved', NULL)", (str(uuid.uuid4()),))
    r.check("ok_moderator_gate_cold", rows[0][0] == "forbidden", str(rows))
    rows = q2("SELECT redeem_disclosure_grant(%s, 'cold')",
              (str(uuid.uuid4()),))
    r.check("ok_venue_ops_gate_cold", rows[0][0] == "forbidden", str(rows))
    conn2.close()

    # The same refusals hold on a warm connection (placeholder stuck at '').
    out = scalar("SELECT record_kyc_decision(%s, 'warm-probe', 'verified',"
                 " NULL)", (pending_user(),))
    r.check("ok_decision_needs_gate_warm", out == "forbidden", out)

    # ------------------------- phase 8h: WhatsApp channel (AMD-WA) --------
    # The full member lifecycle on the real definer chain: link with the
    # digest-only code, cooldown, mismatch counting, verify, the dispatch
    # leg's reserve/finalize with dedupe and cap, the monotonic status
    # advance, inbound STOP/START/HELP with wamid idempotency, unlink —
    # then the cold-connection gate probes (the batch-63 hardening).
    wa = mkuser()
    wa_phone = "+2348012345678"

    def wa_digest(code: str) -> str:
        return hashlib.sha256(f"{wa}:{code}".encode()).hexdigest()

    out = scalar(
        "SELECT whatsapp_link_phone(%s, %s,"
        " now() + interval '10 minutes', now())",
        (wa_phone, wa_digest("123456")), user=wa)
    r.check("wa_link", out == "linked", out)
    out = scalar(
        "SELECT whatsapp_link_phone(%s, %s,"
        " now() + interval '10 minutes', now())",
        (wa_phone, wa_digest("123456")), user=wa)
    r.check("wa_link_cooldown", out == "cooldown", out)
    out = scalar("SELECT whatsapp_verify_code(%s, now())",
                 (wa_digest("000000"),), user=wa)
    r.check("wa_verify_mismatch", out == "mismatch", out)
    r.check("wa_verify_attempt_counted",
            scalar("SELECT verify_attempts FROM whatsapp_opt_ins"
                   " WHERE user_id = %s", (wa,)) == 1)
    out = scalar("SELECT whatsapp_verify_code(%s, now())",
                 (wa_digest("123456"),), user=wa)
    r.check("wa_verify_ok", out == "verified", out)
    r.check("wa_verify_clears_digest",
            scalar("SELECT verify_digest IS NULL AND state = 'active'"
                   " AND verified_at IS NOT NULL FROM whatsapp_opt_ins"
                   " WHERE user_id = %s", (wa,)) is True)
    out = scalar("SELECT whatsapp_verify_code(%s, now())",
                 (wa_digest("123456"),), user=wa)
    r.check("wa_verify_not_pending", out == "not_pending", out)

    # The dispatch leg: target lookup, reserve, dedupe, cap, finalize.
    out = scalar("SELECT whatsapp_dispatch_target(%s)", (wa,),
                 whatsapp_callback="on")
    r.check("wa_dispatch_target", out == wa_phone, str(out))
    dedupe = "match_notice:pair-1:2026-11-27"
    out = scalar("SELECT whatsapp_record_delivery(%s, 'match_notice', %s, 20)",
                 (wa, dedupe), whatsapp_callback="on")
    r.check("wa_record", out == "recorded", out)
    out = scalar("SELECT whatsapp_record_delivery(%s, 'match_notice', %s, 20)",
                 (wa, dedupe), whatsapp_callback="on")
    r.check("wa_record_duplicate", out == "duplicate", out)
    out = scalar("SELECT whatsapp_record_delivery(%s, 'pair_opened', %s, 1)",
                 (wa, "pair_opened:pair-1:2026-11-27"), whatsapp_callback="on")
    r.check("wa_record_capped", out == "capped", out)
    out = scalar("SELECT whatsapp_finalize_delivery"
                 "(%s, %s, 'wamid.REH_0001', true, NULL)",
                 (wa, dedupe), whatsapp_callback="on")
    r.check("wa_finalize", out == "updated", out)
    out = scalar("SELECT whatsapp_finalize_delivery"
                 "(%s, %s, 'wamid.REH_0001', true, NULL)",
                 (wa, dedupe), whatsapp_callback="on")
    r.check("wa_finalize_twice_unknown", out == "unknown", out)
    r.check("wa_delivery_sent",
            scalar("SELECT status = 'sent' AND wamid = 'wamid.REH_0001'"
                   " AND error IS NULL FROM whatsapp_deliveries"
                   " WHERE dedupe_key = %s", (dedupe,)) is True)
    out = scalar("SELECT whatsapp_apply_status('wamid.REH_0001', 'delivered',"
                 " NULL)", (), whatsapp_callback="on")
    r.check("wa_status_advance", out == "updated", out)
    out = scalar("SELECT whatsapp_apply_status('wamid.REH_0001', 'sent',"
                 " NULL)", (), whatsapp_callback="on")
    r.check("wa_status_stale", out == "stale", out)
    out = scalar("SELECT whatsapp_apply_status('wamid.REH_9999', 'sent',"
                 " NULL)", (), whatsapp_callback="on")
    r.check("wa_status_unknown_wamid", out == "unknown", out)
    # The failed-send path: reserved, finalized failed with the reason.
    out = scalar("SELECT whatsapp_record_delivery(%s, 'match_notice', %s, 20)",
                 (wa, "match_notice:pair-2:2026-11-27"), whatsapp_callback="on")
    r.check("wa_record_fail_leg", out == "recorded", out)
    out = scalar("SELECT whatsapp_finalize_delivery"
                 "(%s, %s, NULL, false, 'http 500')",
                 (wa, "match_notice:pair-2:2026-11-27"), whatsapp_callback="on")
    r.check("wa_finalize_failed", out == "updated", out)
    r.check("wa_delivery_failed_row",
            scalar("SELECT status = 'failed' AND error = 'http 500'"
                   " AND wamid IS NULL FROM whatsapp_deliveries"
                   " WHERE dedupe_key = 'match_notice:pair-2:2026-11-27'")
            is True)

    # Inbound: STOP revokes from any state; the wamid dedupes; START
    # resumes a stopped, once-verified row; HELP records; an unknown
    # sender is receipted without a user link.
    out = scalar("SELECT whatsapp_apply_inbound('wamid.REH_IN1', %s, 'stop',"
                 " now())", (wa_phone,), whatsapp_callback="on")
    r.check("wa_inbound_stop", out == "stopped", out)
    out = scalar("SELECT whatsapp_dispatch_target(%s)", (wa,),
                 whatsapp_callback="on")
    r.check("wa_dispatch_stopped_is_null", out is None, str(out))
    out = scalar("SELECT whatsapp_apply_inbound('wamid.REH_IN1', %s, 'stop',"
                 " now())", (wa_phone,), whatsapp_callback="on")
    r.check("wa_inbound_duplicate", out == "duplicate", out)
    out = scalar("SELECT whatsapp_apply_inbound('wamid.REH_IN2', %s, 'start',"
                 " now())", (wa_phone,), whatsapp_callback="on")
    r.check("wa_inbound_resume", out == "resumed", out)
    out = scalar("SELECT whatsapp_dispatch_target(%s)", (wa,),
                 whatsapp_callback="on")
    r.check("wa_dispatch_resumed", out == wa_phone, str(out))
    out = scalar("SELECT whatsapp_apply_inbound('wamid.REH_IN3', %s, 'help',"
                 " now())", (wa_phone,), whatsapp_callback="on")
    r.check("wa_inbound_help", out == "help", out)
    out = scalar("SELECT whatsapp_apply_inbound('wamid.REH_IN4',"
                 " '+15550001111', 'other', now())", (),
                 whatsapp_callback="on")
    r.check("wa_inbound_unknown_sender", out == "unknown_sender", out)
    r.check("wa_unknown_receipt_kept",
            scalar("SELECT user_id IS NULL AND keyword = 'other'"
                   " FROM whatsapp_inbound WHERE wamid = 'wamid.REH_IN4'")
            is True)

    # Unlink: the member's own revocation; a second unlink is a 404-class
    # outcome, and a pending-only row cannot resume via START.
    out = scalar("SELECT whatsapp_unlink(now())", (), user=wa)
    r.check("wa_unlink", out == "unlinked", out)
    out = scalar("SELECT whatsapp_unlink(now())", (), user=wa)
    r.check("wa_unlink_not_linked", out == "not_linked", out)
    out = scalar("SELECT whatsapp_apply_inbound('wamid.REH_IN5', %s, 'start',"
                 " now())", (wa_phone,), whatsapp_callback="on")
    r.check("wa_resume_after_unlink", out == "resumed", out)
    # (verified_at survives unlink, so START resumes — the phone ownership
    # was proven; a NEVER-verified row cannot resume:)
    wa2 = mkuser()
    q("SELECT whatsapp_link_phone(%s, %s, now() + interval '10 minutes',"
      " now())", ("+15550002222", wa_digest("654321")), user=wa2)
    q("SELECT whatsapp_apply_inbound('wamid.REH_IN6', '+15550002222',"
      " 'stop', now())", (), whatsapp_callback="on")
    out = scalar("SELECT whatsapp_apply_inbound('wamid.REH_IN7',"
                 " '+15550002222', 'start', now())", (),
                 whatsapp_callback="on")
    r.check("wa_pending_not_resumable", out == "not_resumable", out)

    # The event ledger is the complete history, append-only.
    names = [row[0] for row in q(
        "SELECT event FROM whatsapp_opt_in_events WHERE user_id = %s"
        " ORDER BY event_id", (wa,))]
    r.check("wa_event_order",
            names == ["link_requested", "verify_failed", "verified",
                      "stopped_inbound", "resumed_inbound", "help_requested",
                      "unlinked", "resumed_inbound"], str(names))
    try:
        q("DELETE FROM whatsapp_inbound")
        r.check("wa_inbound_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("wa_inbound_guard", "AMD-WA-02" in str(exc), str(exc)[:200])
    try:
        q("DELETE FROM whatsapp_opt_in_events")
        r.check("wa_events_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("wa_events_guard", "AMD-WA-03" in str(exc), str(exc)[:200])

    # Cold-connection probes (the phase-8g discipline): a fresh connection
    # with NO GUC ever set must be refused by every callback gate, and the
    # member definers refuse without app.user_id.
    conn3 = psycopg.connect(srv.get_uri(), autocommit=True)

    def q3(sql, params=()):
        cur = conn3.execute(sql, params)
        if cur.pgresult.status == pq.ExecStatus.TUPLES_OK:
            return cur.fetchall()
        return []

    rows = q3("SELECT whatsapp_apply_inbound('wamid.REH_COLD', %s, 'stop',"
              " now())", (wa_phone,))
    r.check("wa_inbound_needs_callback_cold", rows[0][0] == "forbidden",
            str(rows))
    rows = q3("SELECT whatsapp_dispatch_target(%s)", (wa,))
    r.check("wa_target_needs_callback_cold", rows[0][0] is None, str(rows))
    rows = q3("SELECT whatsapp_record_delivery(%s, 'x', 'y', 20)", (wa,))
    r.check("wa_record_needs_callback_cold", rows[0][0] == "forbidden",
            str(rows))
    rows = q3("SELECT whatsapp_finalize_delivery(%s, 'y', NULL, true, NULL)",
            (wa,))
    r.check("wa_finalize_needs_callback_cold", rows[0][0] == "forbidden",
            str(rows))
    rows = q3("SELECT whatsapp_apply_status('wamid.REH_0001', 'read', NULL)")
    r.check("wa_status_needs_callback_cold", rows[0][0] == "forbidden",
            str(rows))
    rows = q3("SELECT whatsapp_link_phone('+15550003333', %s, now(), now())",
              (wa_digest("000000"),))
    r.check("wa_link_needs_user_cold", rows[0][0] == "forbidden", str(rows))
    rows = q3("SELECT whatsapp_unlink(now())")
    r.check("wa_unlink_needs_user_cold", rows[0][0] == "forbidden", str(rows))
    conn3.close()

    # The warm connection (callback placeholder stuck at '') refuses too.
    out = scalar("SELECT whatsapp_record_delivery(%s, 'x', 'y2', 20)", (wa,))
    r.check("wa_record_needs_callback_warm", out == "forbidden", out)

    # The FR-62 export carries the channel block: state, own phone,
    # timestamps and the event history.
    exp = str(scalar("SELECT dsar_export(%s)", (wa,), user=wa))
    r.check("wa_dsar_block", "whatsapp" in exp and wa_phone in exp
            and "stopped_inbound" in exp, exp[:200])

    # ------------------------- phase 8i: next-gen maps (AMD-MAP) ----------
    # TR-44 / AMD-MAP-02/05 on the real definer chain: the venue-ops-gated
    # register, the version-monotonic publish with the supersede pair, the
    # member-facing manifest read, and the venues-near-cell read model over
    # the stubbed h3 surface (the stub disk is the centre cell only and
    # every centroid hashes to the constant rehearsal cell, so match and
    # no-match are exercised by cell choice — see STUB_SQL). Then the
    # phase-8g discipline: cold-connection probes on every gate.
    map_op = mkuser()

    def tiles_hash(tag: str) -> str:
        return hashlib.sha256(
            f"presence-rehearsal-tiles-{tag}".encode()).hexdigest()

    lagos_bbox = json.dumps({"type": "Polygon", "coordinates": [[
        [3.20, 6.38], [3.70, 6.38], [3.70, 6.66],
        [3.20, 6.66], [3.20, 6.38]]]})

    # Nothing published yet: the member read is NULL (clients keep their
    # last cached manifest — the AMD-MAP-03 cache contract).
    r.check("map_manifest_empty_initially",
            scalar("SELECT active_tile_manifest()") is None)

    bid1 = str(scalar(
        "SELECT register_tile_bundle(%s, %s, %s, 10, 14, 465, %s, %s)",
        ("1.0.0", "Lagos launch basemap", lagos_bbox, tiles_hash("1.0.0"),
         "Presence cartography"), user=map_op, venue_ops="on"))
    r.check("map_register_returns_id", bid1 is not None)
    r.check("map_register_state_draft",
            scalar("SELECT state FROM map_tile_bundles WHERE bundle_id = %s",
                   (bid1,)) == "draft")
    r.check("map_registered_event",
            scalar("SELECT event FROM map_tile_bundle_events"
                   " WHERE bundle_id = %s", (bid1,)) == "registered")
    r.check("map_draft_not_serving",
            scalar("SELECT active_tile_manifest()") is None)

    out = scalar("SELECT publish_tile_bundle(%s)", (bid1,),
                 user=map_op, venue_ops="on")
    r.check("map_publish", out == "published", out)
    man = scalar("SELECT active_tile_manifest()")
    r.check("map_manifest_version",
            man is not None and man["version"] == "1.0.0", str(man)[:300])
    r.check("map_manifest_shape",
            man["urlTemplate"] == "/tiles/{z}/{x}/{y}.png"
            and man["vectorsUrl"] == "/tiles/vectors.json"
            and man["minZoom"] == 10 and man["maxZoom"] == 14
            and man["tileCount"] == 465
            and man["tilesSha256"] == tiles_hash("1.0.0")
            and man["publishedAt"] is not None, str(man)[:300])
    r.check("map_manifest_bbox_geojson",
            man["bbox"]["type"] == "Polygon"
            and man["bbox"]["coordinates"][0][0] == [3.2, 6.38],
            str(man["bbox"])[:200])

    # The supersede: publishing 1.1.0 archives 1.0.0 in the same
    # transaction, with the event pair on both sides.
    bid2 = str(scalar(
        "SELECT register_tile_bundle(%s, %s, %s, 10, 14, 465, %s, %s)",
        ("1.1.0", "Lagos basemap refresh", lagos_bbox, tiles_hash("1.1.0"),
         "Presence cartography"), user=map_op, venue_ops="on"))
    out = scalar("SELECT publish_tile_bundle(%s)", (bid2,),
                 user=map_op, venue_ops="on")
    r.check("map_publish_supersede", out == "published", out)
    r.check("map_old_archived",
            scalar("SELECT state = 'archived' AND archived_at IS NOT NULL"
                   " FROM map_tile_bundles WHERE bundle_id = %s", (bid1,))
            is True)
    names = [row[0] for row in q(
        "SELECT event FROM map_tile_bundle_events WHERE bundle_id = %s"
        " ORDER BY event_id", (bid1,))]
    r.check("map_superseded_event_order",
            names == ["registered", "published", "superseded"], str(names))
    r.check("map_v2_published_event",
            scalar("SELECT detail->>'supersedes' FROM map_tile_bundle_events"
                   " WHERE bundle_id = %s AND event = 'published'", (bid2,))
            == "1.0.0")
    man = scalar("SELECT active_tile_manifest()")
    r.check("map_manifest_after_supersede", man["version"] == "1.1.0",
            str(man)[:200])

    # Version-monotonic: a stale render can never displace a newer serving
    # bundle, and the refusal leaves both sides untouched.
    bid0 = str(scalar(
        "SELECT register_tile_bundle(%s, %s, %s, 10, 14, 465, %s, %s)",
        ("1.0.9", "Stale render", lagos_bbox, tiles_hash("1.0.9"),
         "Presence cartography"), user=map_op, venue_ops="on"))
    r.check("map_register_stale", len(bid0) == 36)
    out = scalar("SELECT publish_tile_bundle(%s)", (bid0,),
                 user=map_op, venue_ops="on")
    r.check("map_publish_not_monotonic", out == "version_not_monotonic", out)
    out = scalar("SELECT publish_tile_bundle(%s)", (bid0,),
                 user=map_op, venue_ops="on")
    r.check("map_publish_not_monotonic_retry",
            out == "version_not_monotonic", out)
    r.check("map_stale_stays_draft",
            scalar("SELECT state FROM map_tile_bundles WHERE bundle_id = %s",
                   (bid0,)) == "draft")
    r.check("map_serving_unchanged",
            scalar("SELECT active_tile_manifest()->>'version'") == "1.1.0")
    out = scalar("SELECT publish_tile_bundle(%s)", (bid1,),
                 user=map_op, venue_ops="on")
    r.check("map_publish_archived_refused", out == "not_draft", out)
    out = scalar("SELECT publish_tile_bundle(%s)", (str(uuid.uuid4()),),
                 user=map_op, venue_ops="on")
    r.check("map_publish_unknown", out == "unknown", out)

    bundles = scalar("SELECT list_tile_bundles()", (),
                     user=map_op, venue_ops="on")
    r.check("map_list_bundles",
            {b["version"]: b["state"] for b in bundles}
            == {"1.0.0": "archived", "1.1.0": "published",
                "1.0.9": "draft"}, str(bundles)[:300])

    # The venues-near-cell read model. The 8e venue is offboarded (the
    # venues_sync_active trigger dropped its active flag), so exactly the
    # two live fixtures below match. Geofences are GeoJSON text (the
    # ST_AsGeoJSON stub is identity); the shorter polygon is the nearer one
    # under the length-as-distance stub.
    roof_cell = "8928342e20fffff"
    geo_a = json.dumps({"type": "Polygon", "coordinates": [[
        [3.38, 6.50], [3.40, 6.50], [3.40, 6.52],
        [3.38, 6.52], [3.38, 6.50]]]})
    geo_b = json.dumps({"type": "Polygon", "coordinates": [[
        [3.3000, 6.4400], [3.3600, 6.4400], [3.3600, 6.4700],
        [3.3300, 6.4900], [3.3000, 6.4700], [3.3000, 6.4400]]]})
    r.check("map_fixture_lengths_differ", len(geo_a) < len(geo_b))
    va, vb = str(uuid.uuid4()), str(uuid.uuid4())
    q("INSERT INTO venues (venue_id, name, geofence, partner_status)"
      " VALUES (%s, 'Rehearsal Rooftop', %s, 'active')", (va, geo_a))
    q("INSERT INTO venues (venue_id, name, geofence, partner_status)"
      " VALUES (%s, 'Rehearsal Garden Terrace', %s, 'active')", (vb, geo_b))
    q("INSERT INTO venue_floors (venue_id, floor_id, label)"
      " VALUES (%s, 'G', 'Ground'), (%s, 'L1', 'Level 1')", (va, va))
    q("INSERT INTO venues (name, geofence, partner_status)"
      " VALUES ('Rehearsal Shuttered', %s, 'suspended')", (geo_a,))
    q("INSERT INTO venues (name, partner_status)"
      " VALUES ('Rehearsal Unfenced', 'active')")
    r.check("map_fixture_active_flags",
            scalar("SELECT count(*) FROM venues WHERE active") == 3)

    near = scalar("SELECT venues_near_cell(%s::h3index, 40)", (roof_cell,))
    r.check("map_near_count", len(near) == 2, str(near)[:300])
    r.check("map_near_nearest_first",
            [v["label"] for v in near]
            == ["Rehearsal Rooftop", "Rehearsal Garden Terrace"],
            str(near)[:300])
    r.check("map_near_floors", near[0]["floors"] == ["G", "L1"],
            str(near[0])[:200])
    r.check("map_near_floorless_null", near[1]["floors"] is None,
            str(near[1])[:200])
    r.check("map_near_payload",
            near[0]["venueId"] == va
            and near[0]["geofence"]["type"] == "Polygon",
            str(near[0])[:200])
    r.check("map_near_cap_low",
            len(scalar("SELECT venues_near_cell(%s::h3index, 1)",
                       (roof_cell,))) == 1)
    r.check("map_near_cap_high",
            len(scalar("SELECT venues_near_cell(%s::h3index, 999)",
                       (roof_cell,))) == 2)
    r.check("map_near_null_limit",
            len(scalar("SELECT venues_near_cell(%s::h3index, NULL)",
                       (roof_cell,))) == 2)
    r.check("map_near_other_cell_empty",
            scalar("SELECT venues_near_cell('8928342e21fffff'::h3index, 40)")
            == [])
    r.check("map_near_invalid_cell_empty",
            scalar("SELECT venues_near_cell('bogus'::h3index, 40)") == [])
    r.check("map_near_null_cell_empty",
            scalar("SELECT venues_near_cell(NULL::h3index, 40)") == [])

    estate = scalar("SELECT estate_geofence_geojson()", (),
                    user=map_op, venue_ops="on")
    r.check("map_estate_geojson",
            {e["label"] for e in estate}
            == {"Rehearsal Rooftop", "Rehearsal Garden Terrace"},
            str(estate)[:300])
    r.check("map_estate_payload",
            all(e["geofence"]["type"] == "Polygon" and e["venueId"]
                for e in estate), str(estate)[:200])

    # Cold-connection probes (the phase-8g discipline): a fresh connection
    # with NO GUC ever set must be refused by every venue-ops gate — these
    # definers RAISE (42501), unlike the outcome-returning helpers — while
    # the member-facing reads work with no gate at all.
    conn4 = psycopg.connect(srv.get_uri(), autocommit=True)

    def q4(sql, params=()):
        cur = conn4.execute(sql, params)
        if cur.pgresult.status == pq.ExecStatus.TUPLES_OK:
            return cur.fetchall()
        return []

    cold_gated = (
        ("map_register_needs_ops_cold",
         "SELECT register_tile_bundle('9.9.9', 'cold', 'cold-bbox', 10, 14,"
         " 1, '" + "a" * 64 + "', 'cold')"),
        ("map_publish_needs_ops_cold",
         f"SELECT publish_tile_bundle('{bid2}')"),
        ("map_list_needs_ops_cold", "SELECT list_tile_bundles()"),
        ("map_estate_needs_ops_cold", "SELECT estate_geofence_geojson()"),
    )
    for probe, sql in cold_gated:
        try:
            q4(sql)
            r.check(probe, False, "no exception")
        except Exception as exc:  # noqa: BLE001 — the gate MUST raise
            r.check(probe, "venue-ops gate required" in str(exc),
                    str(exc)[:200])
    rows = q4("SELECT venues_near_cell(%s::h3index, 40)", (roof_cell,))
    r.check("map_near_needs_no_gate_cold", len(rows[0][0]) == 2,
            str(rows)[:200])
    rows = q4("SELECT active_tile_manifest()")
    r.check("map_manifest_needs_no_gate_cold",
            rows[0][0]["version"] == "1.1.0", str(rows)[:200])
    conn4.close()

    # The warm connection (venue-ops placeholder stuck at '') refuses too.
    try:
        q("SELECT list_tile_bundles()", (), user=map_op)
        r.check("map_list_needs_ops_warm", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the gate MUST raise
        r.check("map_list_needs_ops_warm",
                "venue-ops gate required" in str(exc), str(exc)[:200])
    try:
        q("SELECT register_tile_bundle('8.8.8', 'warm', 'warm-bbox', 10, 14,"
          " 1, %s, 'warm')", ("b" * 64,), user=map_op)
        r.check("map_register_needs_ops_warm", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the gate MUST raise
        r.check("map_register_needs_ops_warm",
                "venue-ops gate required" in str(exc), str(exc)[:200])

    # ------------------------- phase 8j: rotating savings circles ---------
    # AMD-SAV-01..06: roster-ordered rotation over wallet holds — the slot
    # IS the payout order, every value move rides the settlement gate,
    # disputes stay available with the rail down, and the ghost clock
    # cleans circles that never start.
    sav1, sav2, sav3, sav4 = mkuser(), mkuser(), mkuser(), mkuser()
    nk = str(uuid.uuid4())
    q("INSERT INTO users (user_id, birth_year, kyc_state)"
      " VALUES (%s, 1990, 'pending')", (nk,))
    wallets[sav1] = wallet_of(sav1)
    wallets[sav2] = wallet_of(sav2)
    wallets[sav3] = wallet_of(sav3)
    FUNDED[sav1] = 3_000_000
    FUNDED[sav2] = 2_000_000
    FUNDED[sav3] = 1_000_000
    fund(wallets[sav1], FUNDED[sav1], "rehearsal-fund-sav1-01")
    fund(wallets[sav2], FUNDED[sav2], "rehearsal-fund-sav2-01")
    fund(wallets[sav3], FUNDED[sav3], "rehearsal-fund-sav3-01")

    # Refusals the create definer owns: no caller, KYC, amount, cadence,
    # capacity.
    rows = q("SELECT outcome FROM create_savings_circle"
             " (%s, %s, %s::smallint)", (100_000, "weekly", 3))
    r.check("sav_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_savings_circle"
             " (%s, %s, %s::smallint)", (100_000, "weekly", 3), user=nk)
    r.check("sav_create_kyc_required",
            rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM create_savings_circle"
             " (%s, %s, %s::smallint)", (0, "weekly", 3), user=sav1)
    r.check("sav_create_invalid_amount",
            rows[0][0] == "invalid_amount", str(rows))
    rows = q("SELECT outcome FROM create_savings_circle"
             " (%s, %s, %s::smallint)", (100_000, "daily", 3), user=sav1)
    r.check("sav_create_invalid_cadence",
            rows[0][0] == "invalid_cadence", str(rows))
    rows = q("SELECT outcome FROM create_savings_circle"
             " (%s, %s, %s::smallint)", (100_000, "weekly", 25), user=sav1)
    r.check("sav_create_invalid_capacity",
            rows[0][0] == "invalid_capacity", str(rows))

    # Flow A: a full capacity-3 rotation — two rounds settle in slot
    # order, then the disputed third round resolves as a refund.
    rows = q("SELECT outcome, circle_id FROM create_savings_circle"
             " (%s, %s, %s::smallint)", (100_000, "weekly", 3), user=sav1)
    r.check("sav_a_created", rows[0][0] == "created", str(rows))
    ca = str(rows[0][1])
    r.check("sav_a_creator_slot_one",
            scalar("SELECT slot FROM savings_memberships"
                   " WHERE circle_id = %s AND member = %s",
                   (ca, sav1)) == 1)
    rows = q("SELECT outcome, slot FROM join_savings_circle(%s)",
             (ca,), user=sav2)
    r.check("sav_a_sav2_joined",
            rows[0][0] == "joined" and rows[0][1] == 2, str(rows))
    rows = q("SELECT outcome FROM join_savings_circle(%s)", (ca,), user=sav2)
    r.check("sav_a_double_join_refused",
            rows[0][0] == "already_member", str(rows))
    out = scalar("SELECT start_savings_circle(%s)", (ca,), user=sav1)
    r.check("sav_a_start_not_full", out == "not_full", out)
    rows = q("SELECT outcome, slot FROM join_savings_circle(%s)",
             (ca,), user=sav3)
    r.check("sav_a_sav3_joined",
            rows[0][0] == "joined" and rows[0][1] == 3, str(rows))
    rows = q("SELECT outcome FROM join_savings_circle(%s)", (ca,), user=sav4)
    r.check("sav_a_circle_full", rows[0][0] == "circle_full", str(rows))
    out = scalar("SELECT start_savings_circle(%s)", (ca,), user=sav2)
    r.check("sav_a_start_creator_only", out == "forbidden", out)
    out = scalar("SELECT start_savings_circle(%s)", (ca,), user=sav1)
    r.check("sav_a_started", out == "started", out)
    r.check("sav_a_round_one_opened",
            scalar("SELECT current_round FROM savings_circles"
                   " WHERE circle_id = %s", (ca,)) == 1
            and scalar("SELECT round_opened_at IS NOT NULL"
                       " FROM savings_circles WHERE circle_id = %s",
                       (ca,)) is True)
    rows = q("SELECT outcome FROM join_savings_circle(%s)", (ca,), user=sav4)
    r.check("sav_join_active_refused",
            rows[0][0] == "illegal_state", str(rows))

    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav1)
    r.check("sav_contribute_gate_off", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav4, settlement="on")
    r.check("sav_contribute_not_a_member",
            rows[0][0] == "not_a_member", str(rows))
    rows = q("SELECT outcome, contribution_id FROM"
             " contribute_savings_round(%s)",
             (ca,), user=sav1, settlement="on")
    r.check("sav_a_r1_sav1_contributed",
            rows[0][0] == "contributed", str(rows))
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav1, settlement="on")
    r.check("sav_contribute_twice_refused",
            rows[0][0] == "already_contributed", str(rows))
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav2, settlement="on")
    r.check("sav_a_r1_sav2_contributed",
            rows[0][0] == "contributed", str(rows))
    out = scalar("SELECT settle_savings_round(%s)",
                 (ca,), user=sav1, settlement="on")
    r.check("sav_settle_incomplete_round", out == "incomplete_round", out)
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav3, settlement="on")
    r.check("sav_a_r1_sav3_contributed",
            rows[0][0] == "contributed", str(rows))
    out = scalar("SELECT settle_savings_round(%s)",
                 (ca,), user=sav2, settlement="on")
    r.check("sav_a_round_one_settled", out == "settled", out)
    r.check("sav_a_slot_one_paid",
            balance(wallets[sav1]) == 3_200_000
            and balance(wallets[sav2]) == 1_900_000
            and balance(wallets[sav3]) == 900_000
            and scalar("SELECT current_round FROM savings_circles"
                       " WHERE circle_id = %s", (ca,)) == 2
            and scalar("SELECT count(*) FROM savings_contributions"
                       " WHERE circle_id = %s AND round_no = 1"
                       " AND state = 'settled'", (ca,)) == 3)

    # Round 2 pays slot 2 — the roster order IS the payout order.
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav1, settlement="on")
    r.check("sav_a_r2_sav1_contributed",
            rows[0][0] == "contributed", str(rows))
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav2, settlement="on")
    r.check("sav_a_r2_sav2_contributed",
            rows[0][0] == "contributed", str(rows))
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav3, settlement="on")
    r.check("sav_a_r2_sav3_contributed",
            rows[0][0] == "contributed", str(rows))
    out = scalar("SELECT settle_savings_round(%s)",
                 (ca,), user=sav3, settlement="on")
    r.check("sav_a_round_two_settled", out == "settled", out)
    r.check("sav_a_slot_two_paid",
            balance(wallets[sav2]) == 2_100_000
            and balance(wallets[sav1]) == 3_100_000
            and balance(wallets[sav3]) == 800_000
            and scalar("SELECT current_round FROM savings_circles"
                       " WHERE circle_id = %s", (ca,)) == 3)

    # Round 3 never completes: one contribution held, a member disputes
    # (no settlement gate on the dispute path), settle refuses, and
    # moderation refunds the held contribution back to its owner.
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (ca,), user=sav1, settlement="on")
    r.check("sav_a_r3_sav1_contributed",
            rows[0][0] == "contributed", str(rows))
    out = scalar("SELECT dispute_savings_circle(%s)", (ca,), user=sav2)
    r.check("sav_a_disputed_without_gate", out == "disputed", out)
    out = scalar("SELECT settle_savings_round(%s)",
                 (ca,), user=sav1, settlement="on")
    r.check("sav_settle_disputed_refused", out == "illegal_state", out)
    out = scalar("SELECT resolve_savings_circle(%s, 'bogus')", (ca,),
                 user=mod1, moderator="on", settlement="on")
    r.check("sav_resolve_invalid_decision", out == "invalid_decision", out)
    out = scalar("SELECT resolve_savings_circle(%s, 'refund')", (ca,),
                 user=mod1, moderator="on", settlement="on")
    r.check("sav_a_refund_resolved", out == "resolved", out)
    r.check("sav_a_refund_conservation",
            scalar("SELECT state FROM savings_circles"
                   " WHERE circle_id = %s", (ca,)) == "cancelled"
            and scalar("SELECT state FROM savings_contributions"
                       " WHERE circle_id = %s AND round_no = 3"
                       " AND member = %s", (ca, sav1)) == "refunded"
            and balance(wallets[sav1]) == 3_100_000
            and scalar("SELECT count(*) FROM wallet_holds h"
                       " JOIN savings_contributions c"
                       "   ON c.hold_id = h.hold_id"
                       " WHERE c.circle_id = %s AND h.state = 'pending'",
                       (ca,)) == 0)

    # Flow B: a defaulted member — the janitor flags the stalled round,
    # release pays the partial pot to the slot holder and marks the
    # non-contributor defaulted; the circle resumes at round 2.
    rows = q("SELECT outcome, circle_id FROM create_savings_circle"
             " (%s, %s, %s::smallint)", (100_000, "weekly", 2), user=sav1)
    r.check("sav_b_created", rows[0][0] == "created", str(rows))
    cb = str(rows[0][1])
    rows = q("SELECT outcome FROM join_savings_circle(%s)", (cb,), user=sav2)
    r.check("sav_b_sav2_joined", rows[0][0] == "joined", str(rows))
    out = scalar("SELECT start_savings_circle(%s)", (cb,), user=sav1)
    r.check("sav_b_started", out == "started", out)
    rows = q("SELECT outcome FROM contribute_savings_round(%s)",
             (cb,), user=sav1, settlement="on")
    r.check("sav_b_r1_sav1_contributed",
            rows[0][0] == "contributed", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE savings_circles"
                 "   SET round_opened_at = now() - interval '8 days'"
                 " WHERE circle_id = %s", (cb,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_savings()", (), settlement="on")
    r.check("sav_b_stale_round_escalates", n == 1, str(n))
    r.check("sav_b_disputed_by_clock",
            scalar("SELECT state FROM savings_circles"
                   " WHERE circle_id = %s", (cb,)) == "disputed")
    out = scalar("SELECT resolve_savings_circle(%s, 'release')", (cb,),
                 user=mod1, moderator="on", settlement="on")
    r.check("sav_b_release_resolved", out == "resolved", out)
    r.check("sav_b_partial_pot_paid",
            scalar("SELECT state FROM savings_circles"
                   " WHERE circle_id = %s", (cb,)) == "active"
            and scalar("SELECT current_round FROM savings_circles"
                       " WHERE circle_id = %s", (cb,)) == 2
            and scalar("SELECT state FROM savings_memberships"
                       " WHERE circle_id = %s AND member = %s",
                       (cb, sav2)) == "defaulted"
            and balance(wallets[sav1]) == 3_100_000
            and scalar("SELECT count(*) FROM wallet_holds h"
                       " JOIN savings_contributions c"
                       "   ON c.hold_id = h.hold_id"
                       " WHERE c.circle_id = %s AND h.state = 'pending'",
                       (cb,)) == 0)

    # Flow C: the ghost clock — an open circle never started cancels at
    # 168 h with nobody's money moved.
    rows = q("SELECT outcome, circle_id FROM create_savings_circle"
             " (%s, %s, %s::smallint)", (50_000, "weekly", 2), user=sav4)
    r.check("sav_c_created", rows[0][0] == "created", str(rows))
    cc = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE savings_circles"
                 "   SET created_at = now() - interval '169 hours'"
                 " WHERE circle_id = %s", (cc,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_savings()", (), settlement="on")
    r.check("sav_ghost_circle_cancelled", n == 1, str(n))
    r.check("sav_ghost_state_cancelled",
            scalar("SELECT state FROM savings_circles"
                   " WHERE circle_id = %s", (cc,)) == "cancelled"
            and scalar("SELECT count(*) FROM savings_contributions"
                       " WHERE circle_id = %s", (cc,)) == 0)

    # The expirer refuses to run with the settlement rail off, and the
    # event log is append-only.
    try:
        scalar("SELECT expire_stale_savings()")
        r.check("sav_expire_requires_settlement", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the expirer MUST raise
        r.check("sav_expire_requires_settlement",
                "AMD-SAV-05" in str(exc), str(exc)[:200])
    try:
        q("DELETE FROM savings_events")
        r.check("sav_events_guard_blocks_delete", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("sav_events_guard_blocks_delete",
                "AMD-SAV-06" in str(exc), str(exc)[:200])

    # AMD-SAV-06: the savings surface joins the DSAR export and the
    # savings dispute/stuck queues join reconciliation.
    exp = scalar("SELECT dsar_export(%s)", (sav1,), user=sav1)
    r.check("sav_dsar_export",
            exp is not None and "savings" in exp
            and len(exp["savings"]) >= 2
            and all("role" in c and "slot" in c and "contributions" in c
                    for c in exp["savings"]),
            str(exp)[:200])
    rec_sav = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("sav_reconciliation_keys",
            rec_sav is not None
            and all(k in rec_sav for k in (
                "openSavingsDisputes", "oldestSavingsDisputeSeconds",
                "stuckSavingsRounds"))
            and rec_sav["openSavingsDisputes"] == 0
            and rec_sav["stuckSavingsRounds"] == 0,
            str(rec_sav)[:200])
    r.check("sav_vertical_default_on",
            scalar("SELECT vertical_enabled('savings')", (),
                   user=sav4) is True)

    # ------------------------- phase 8k: estate & compound management -----
    # AMD-EST-01..06: one roster, four surfaces — hold-backed dues with
    # manager collect and member dispute, digest-only one-time visitor
    # passes, capacity-capped facility bookings and bounded notices; every
    # value move rides the settlement gate, and the housekeeping expirer
    # refuses to run without it.
    est1, est2, est3, est4 = mkuser(), mkuser(), mkuser(), mkuser()
    wallets[est1] = wallet_of(est1)
    wallets[est2] = wallet_of(est2)
    wallets[est3] = wallet_of(est3)
    wallets[est4] = wallet_of(est4)
    FUNDED[est2] = 2_000_000
    FUNDED[est3] = 1_500_000
    FUNDED[est4] = 500_000
    fund(wallets[est2], FUNDED[est2], "rehearsal-fund-est2-01")
    fund(wallets[est3], FUNDED[est3], "rehearsal-fund-est3-01")
    fund(wallets[est4], FUNDED[est4], "rehearsal-fund-est4-01")

    # Refusals the create definer owns: no caller, KYC, name.
    rows = q("SELECT outcome FROM create_estate(%s)", ("Sunrise Estate",))
    r.check("est_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_estate(%s)",
             ("Sunrise Estate",), user=nk)
    r.check("est_create_kyc_required",
            rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM create_estate(%s)", ("",), user=est1)
    r.check("est_create_invalid_name",
            rows[0][0] == "invalid_name", str(rows))

    # Roster: join, double join, bad label, leave, rejoin, manager remove
    # and rejoin again — the membership row never disappears, it flips.
    rows = q("SELECT outcome, estate_id FROM create_estate(%s)",
             ("Sunrise Estate",), user=est1)
    r.check("est_a_created", rows[0][0] == "created", str(rows))
    ea = str(rows[0][1])
    out = scalar("SELECT join_estate(%s, %s)", (ea, "Block A-12"), user=est2)
    r.check("est_a_est2_joined", out == "joined", out)
    r.check("est_a_member_count_one",
            scalar("SELECT member_count FROM estates WHERE estate_id = %s",
                   (ea,)) == 1)
    out = scalar("SELECT join_estate(%s, %s)", (ea, "Block A-12"), user=est2)
    r.check("est_double_join_refused", out == "already_member", out)
    out = scalar("SELECT join_estate(%s, %s)",
                 (ea, "x" * 65), user=est3)
    r.check("est_join_invalid_label", out == "invalid_unit_label", out)
    out = scalar("SELECT join_estate(%s, %s)", (ea, "Block B-3"), user=est3)
    r.check("est_a_est3_joined", out == "joined", out)
    out = scalar("SELECT leave_estate(%s)", (ea,), user=est3)
    r.check("est_leave", out == "left", out)
    out = scalar("SELECT leave_estate(%s)", (ea,), user=est3)
    r.check("est_leave_twice_refused", out == "member_removed", out)
    out = scalar("SELECT join_estate(%s, %s)", (ea, "Block B-3"), user=est3)
    r.check("est_rejoin_clears_stamp",
            out == "joined"
            and scalar("SELECT removed_at IS NULL FROM estate_memberships"
                       " WHERE estate_id = %s AND member = %s",
                       (ea, est3)) is True, out)
    out = scalar("SELECT remove_estate_member(%s, %s)", (ea, est1),
                 user=est1)
    r.check("est_remove_manager_refused",
            out == "manager_cannot_be_removed", out)
    out = scalar("SELECT remove_estate_member(%s, %s)", (ea, est2),
                 user=est3)
    r.check("est_remove_non_mgr_refused", out == "forbidden", out)
    out = scalar("SELECT remove_estate_member(%s, %s)", (ea, est2),
                 user=est1)
    r.check("est_remove_member", out == "removed", out)
    out = scalar("SELECT join_estate(%s, %s)", (ea, "Block A-12"), user=est2)
    r.check("est_rejoin_after_remove", out == "joined", out)
    r.check("est_a_member_count_two",
            scalar("SELECT member_count FROM estates WHERE estate_id = %s",
                   (ea,)) == 2)

    # Flow A: a dues run that collects — the manager opens a period, both
    # residents pay (holds), and the collect pays the manager's wallet.
    rows = q("SELECT outcome FROM create_due_period(%s, %s, %s)",
             (ea, "2026-11", 100_000), user=est2)
    r.check("est_due_create_non_mgr", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome, period_id FROM create_due_period(%s, %s, %s)",
             (ea, "2026-11", 100_000), user=est1)
    r.check("est_a_period_created", rows[0][0] == "created", str(rows))
    pa = str(rows[0][1])
    rows = q("SELECT outcome FROM create_due_period(%s, %s, %s)",
             (ea, "2026-11", 100_000), user=est1)
    r.check("est_due_duplicate_refused",
            rows[0][0] == "duplicate_period", str(rows))
    rows = q("SELECT outcome FROM create_due_period(%s, %s, %s)",
             (ea, "2026-x", 5_000_001), user=est1)
    r.check("est_due_invalid_amount",
            rows[0][0] == "invalid_amount", str(rows))
    rows = q("SELECT outcome FROM pay_estate_due(%s)", (pa,), user=est2)
    r.check("est_pay_gate_off", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM pay_estate_due(%s)",
             (pa,), user=nk, settlement="on")
    r.check("est_pay_kyc_required",
            rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM pay_estate_due(%s)",
             (pa,), user=est4, settlement="on")
    r.check("est_pay_not_a_member",
            rows[0][0] == "not_a_member", str(rows))
    rows = q("SELECT outcome, payment_id FROM pay_estate_due(%s)",
             (pa,), user=est2, settlement="on")
    r.check("est_a_est2_paid", rows[0][0] == "paid", str(rows))
    rows = q("SELECT outcome FROM pay_estate_due(%s)",
             (pa,), user=est2, settlement="on")
    r.check("est_pay_twice_refused",
            rows[0][0] == "already_paid", str(rows))
    rows = q("SELECT outcome, payment_id FROM pay_estate_due(%s)",
             (pa,), user=est3, settlement="on")
    r.check("est_a_est3_paid", rows[0][0] == "paid", str(rows))
    out = scalar("SELECT collect_due_period(%s)", (pa,), user=est1)
    r.check("est_collect_gate_off", out == "forbidden", out)
    out = scalar("SELECT collect_due_period(%s)",
                 (pa,), user=est2, settlement="on")
    r.check("est_collect_non_mgr", out == "forbidden", out)
    out = scalar("SELECT collect_due_period(%s)",
                 (pa,), user=est1, settlement="on")
    r.check("est_a_collected", out == "collected", out)
    r.check("est_a_collect_balances",
            balance(wallets[est1]) == 200_000
            and balance(wallets[est2]) == 1_900_000
            and balance(wallets[est3]) == 1_400_000
            and scalar("SELECT count(*) FROM estate_due_payments"
                       " WHERE period_id = %s AND state = 'settled'",
                       (pa,)) == 2
            and scalar("SELECT state FROM estate_due_periods"
                       " WHERE period_id = %s", (pa,)) == "closed")
    out = scalar("SELECT collect_due_period(%s)",
                 (pa,), user=est1, settlement="on")
    r.check("est_collect_closed_refused", out == "illegal_state", out)
    rows = q("SELECT outcome FROM pay_estate_due(%s)",
             (pa,), user=est2, settlement="on")
    r.check("est_pay_closed_period_refused",
            rows[0][0] == "illegal_state", str(rows))

    # Flow B: disputes — refund voids the hold back, release pays the
    # disputed payment over; the dispute path needs no settlement gate.
    rows = q("SELECT outcome, period_id FROM create_due_period(%s, %s, %s)",
             (ea, "2026-12", 50_000), user=est1)
    r.check("est_b_period_created", rows[0][0] == "created", str(rows))
    pb = str(rows[0][1])
    rows = q("SELECT outcome, payment_id FROM pay_estate_due(%s)",
             (pb,), user=est2, settlement="on")
    r.check("est_b_est2_paid", rows[0][0] == "paid", str(rows))
    pay_b1 = str(rows[0][1])
    rows = q("SELECT outcome, payment_id FROM pay_estate_due(%s)",
             (pb,), user=est3, settlement="on")
    r.check("est_b_est3_paid", rows[0][0] == "paid", str(rows))
    pay_b2 = str(rows[0][1])
    out = scalar("SELECT dispute_estate_due(%s)", (pay_b1,), user=est2)
    r.check("est_b_disputed_without_gate", out == "disputed", out)
    out = scalar("SELECT dispute_estate_due(%s)", (pay_b1,), user=est1)
    r.check("est_dispute_not_the_member", out == "forbidden", out)
    out = scalar("SELECT dispute_estate_due(%s)", (pay_b1,), user=est2)
    r.check("est_dispute_twice_refused", out == "illegal_state", out)
    out = scalar("SELECT resolve_estate_due(%s, 'bogus')", (pay_b1,),
                 user=est1, settlement="on")
    r.check("est_resolve_invalid_decision",
            out == "invalid_decision", out)
    out = scalar("SELECT resolve_estate_due(%s, 'refund')", (pay_b1,),
                 user=est1)
    r.check("est_resolve_gate_off", out == "forbidden", out)
    out = scalar("SELECT resolve_estate_due(%s, 'refund')", (pay_b1,),
                 user=est1, settlement="on")
    r.check("est_b_refund_resolved", out == "resolved", out)
    r.check("est_b_refund_conservation",
            scalar("SELECT state FROM estate_due_payments"
                   " WHERE payment_id = %s", (pay_b1,)) == "refunded"
            and balance(wallets[est2]) == 1_900_000
            and scalar("SELECT count(*) FROM wallet_holds h"
                       " JOIN estate_due_payments d"
                       "   ON d.hold_id = h.hold_id"
                       " WHERE d.period_id = %s AND h.state = 'pending'",
                       (pb,)) == 1)
    out = scalar("SELECT dispute_estate_due(%s)", (pay_b2,), user=est3)
    r.check("est_b_second_disputed", out == "disputed", out)
    out = scalar("SELECT resolve_estate_due(%s, 'release')", (pay_b2,),
                 user=est1, settlement="on")
    r.check("est_b_release_resolved", out == "resolved", out)
    r.check("est_b_release_balances",
            scalar("SELECT state FROM estate_due_payments"
                   " WHERE payment_id = %s", (pay_b2,)) == "settled"
            and balance(wallets[est1]) == 250_000
            and balance(wallets[est3]) == 1_350_000
            and scalar("SELECT count(*) FROM wallet_holds h"
                       " JOIN estate_due_payments d"
                       "   ON d.hold_id = h.hold_id"
                       " WHERE d.period_id = %s AND h.state = 'pending'",
                       (pb,)) == 0)
    out = scalar("SELECT resolve_estate_due(%s, 'refund')", (pay_b2,),
                 user=est1, settlement="on")
    r.check("est_resolve_settled_refused", out == "illegal_state", out)

    # Passes: mint, validate once, replay, future window, revoke, and the
    # digest-only discipline — the raw code is never stored.
    rows = q("SELECT outcome, pass_id, code FROM create_visitor_pass"
             " (%s, %s, now() - interval '1 hour',"
             " now() + interval '3 hours')",
             (ea, "Plumber John"), user=est2)
    r.check("est_pass_created",
            rows[0][0] == "created" and len(rows[0][2]) == 8, str(rows))
    ps1, code1 = str(rows[0][1]), rows[0][2]
    r.check("est_pass_digest_only",
            scalar("SELECT code_digest = digest(%s, 'sha256')"
                   " FROM estate_visitor_passes WHERE pass_id = %s",
                   (code1, ps1)) is True
            and scalar("SELECT count(*) FROM estate_visitor_passes"
                       " WHERE pass_id = %s"
                       " AND code_digest = decode(%s, 'hex')",
                       (ps1, code1.encode().hex())) == 0)
    rows = q("SELECT outcome FROM validate_visitor_pass(%s, %s)",
             (ea, code1), user=est2)
    r.check("est_pass_validate_non_mgr",
            rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome, pass_id FROM validate_visitor_pass(%s, %s)",
             (ea, code1), user=est1)
    r.check("est_pass_admitted",
            rows[0][0] == "admitted" and str(rows[0][1]) == ps1, str(rows))
    rows = q("SELECT outcome FROM validate_visitor_pass(%s, %s)",
             (ea, code1), user=est1)
    r.check("est_pass_replay_refused",
            rows[0][0] == "already_used", str(rows))
    rows = q("SELECT outcome, pass_id, code FROM create_visitor_pass"
             " (%s, %s, now() + interval '1 hour',"
             " now() + interval '4 hours')",
             (ea, "Future Guest"), user=est2)
    r.check("est_pass_future_created", rows[0][0] == "created", str(rows))
    code_f = rows[0][2]
    rows = q("SELECT outcome FROM validate_visitor_pass(%s, %s)",
             (ea, code_f), user=est1)
    r.check("est_pass_not_yet_valid",
            rows[0][0] == "not_yet_valid", str(rows))
    rows = q("SELECT outcome, pass_id, code FROM create_visitor_pass"
             " (%s, %s, now() - interval '2 hours',"
             " now() + interval '2 hours')",
             (ea, "Cousin Ade"), user=est3)
    r.check("est_pass_second_created", rows[0][0] == "created", str(rows))
    ps2, code2 = str(rows[0][1]), rows[0][2]
    out = scalar("SELECT revoke_visitor_pass(%s)", (ps2,), user=est2)
    r.check("est_pass_revoke_non_owner", out == "forbidden", out)
    out = scalar("SELECT revoke_visitor_pass(%s)", (ps2,), user=est1)
    r.check("est_pass_revoked_by_mgr", out == "revoked", out)
    rows = q("SELECT outcome FROM validate_visitor_pass(%s, %s)",
             (ea, code2), user=est1)
    r.check("est_pass_validate_revoked",
            rows[0][0] == "revoked", str(rows))
    rows = q("SELECT outcome FROM validate_visitor_pass(%s, 'ZZZZZZZZ')",
             (ea,), user=est1)
    r.check("est_pass_unknown_code", rows[0][0] == "not_found", str(rows))
    rows = q("SELECT outcome FROM create_visitor_pass"
             " (%s, %s, now(), now() + interval '80 hours')",
             (ea, "Overstay"), user=est2)
    r.check("est_pass_window_too_long",
            rows[0][0] == "invalid_window", str(rows))
    rows = q("SELECT outcome FROM create_visitor_pass"
             " (%s, %s, now() - interval '3 hours',"
             " now() - interval '1 hour')",
             (ea, "Ghost"), user=est2)
    r.check("est_pass_dead_window",
            rows[0][0] == "invalid_window", str(rows))

    # Facilities: a capacity-1 day fills, cancels reopen the slot, past
    # and far dates refuse, and a closed facility refuses new bookings.
    rows = q("SELECT outcome FROM create_facility(%s, %s, 1::smallint)",
             (ea, "Clubhouse"), user=est2)
    r.check("est_fac_create_non_mgr", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome, facility_id FROM create_facility"
             " (%s, %s, 1::smallint)", (ea, "Clubhouse"), user=est1)
    r.check("est_fac_created", rows[0][0] == "created", str(rows))
    fac = str(rows[0][1])
    day1 = scalar("SELECT (current_date + 5)::text")
    rows = q("SELECT outcome, booking_id FROM book_facility(%s, %s)",
             (fac, day1), user=est2)
    r.check("est_book_created", rows[0][0] == "booked", str(rows))
    bk1 = str(rows[0][1])
    rows = q("SELECT outcome FROM book_facility(%s, %s)",
             (fac, day1), user=est2)
    r.check("est_book_twice_refused",
            rows[0][0] == "already_booked", str(rows))
    rows = q("SELECT outcome FROM book_facility(%s, %s)",
             (fac, day1), user=est3)
    r.check("est_book_full_refused",
            rows[0][0] == "facility_full", str(rows))
    rows = q("SELECT outcome FROM book_facility"
             " (%s, current_date - 1)", (fac,), user=est3)
    r.check("est_book_past_refused",
            rows[0][0] == "invalid_date", str(rows))
    rows = q("SELECT outcome FROM book_facility"
             " (%s, current_date + 31)", (fac,), user=est3)
    r.check("est_book_far_refused",
            rows[0][0] == "invalid_date", str(rows))
    out = scalar("SELECT cancel_facility_booking(%s)", (bk1,), user=est3)
    r.check("est_cancel_not_owner", out == "forbidden", out)
    out = scalar("SELECT cancel_facility_booking(%s)", (bk1,), user=est1)
    r.check("est_cancel_by_mgr", out == "cancelled", out)
    rows = q("SELECT outcome, booking_id FROM book_facility(%s, %s)",
             (fac, day1), user=est3)
    r.check("est_book_reopened", rows[0][0] == "booked", str(rows))
    bk2 = str(rows[0][1])
    out = scalar("SELECT close_facility(%s)", (fac,), user=est2)
    r.check("est_fac_close_non_mgr", out == "forbidden", out)
    out = scalar("SELECT close_facility(%s)", (fac,), user=est1)
    r.check("est_fac_closed", out == "closed", out)
    rows = q("SELECT outcome FROM book_facility(%s, %s)",
             (fac, day1), user=est2)
    r.check("est_book_closed_facility",
            rows[0][0] == "illegal_state", str(rows))

    # Notices: the manager posts and withdraws; the row stays append-only.
    rows = q("SELECT outcome, notice_id FROM post_estate_notice(%s, %s)",
             (ea, "Water maintenance on Saturday 9am-12pm."), user=est1)
    r.check("est_notice_posted", rows[0][0] == "posted", str(rows))
    nt = str(rows[0][1])
    rows = q("SELECT outcome FROM post_estate_notice(%s, %s)",
             (ea, "x"), user=est2)
    r.check("est_notice_non_mgr", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM post_estate_notice(%s, %s)",
             (ea, "y" * 2001), user=est1)
    r.check("est_notice_invalid_body",
            rows[0][0] == "invalid_body", str(rows))
    out = scalar("SELECT withdraw_estate_notice(%s)", (nt,), user=est1)
    r.check("est_notice_withdrawn", out == "withdrawn", out)
    out = scalar("SELECT withdraw_estate_notice(%s)", (nt,), user=est1)
    r.check("est_notice_withdraw_twice", out == "illegal_state", out)

    # The janitor: an aged pass expires and an aged booking completes; the
    # expirer refuses to run with the settlement rail off.
    rows = q("SELECT outcome, pass_id FROM create_visitor_pass"
             " (%s, %s, now() - interval '2 hours',"
             " now() + interval '1 hour')",
             (ea, "Old Guest"), user=est2)
    r.check("est_pass_third_created", rows[0][0] == "created", str(rows))
    ps3 = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE estate_visitor_passes"
                 "   SET valid_to = now() - interval '1 hour'"
                 " WHERE pass_id = %s", (ps3,))
    conn.execute("UPDATE estate_facility_bookings"
                 "   SET slot_date = current_date - 1"
                 " WHERE booking_id = %s", (bk2,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_estate_rows()", (), settlement="on")
    r.check("est_expire_moves_rows", n == 2, str(n))
    r.check("est_pass_expired_by_clock",
            scalar("SELECT state FROM estate_visitor_passes"
                   " WHERE pass_id = %s", (ps3,)) == "expired")
    r.check("est_booking_completed_by_clock",
            scalar("SELECT state FROM estate_facility_bookings"
                   " WHERE booking_id = %s", (bk2,)) == "completed")
    try:
        scalar("SELECT expire_stale_estate_rows()")
        r.check("est_expire_requires_settlement", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the expirer MUST raise
        r.check("est_expire_requires_settlement",
                "AMD-EST-06" in str(exc), str(exc)[:200])
    try:
        q("DELETE FROM estate_events")
        r.check("est_events_guard_blocks_delete", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("est_events_guard_blocks_delete",
                "AMD-EST-06" in str(exc), str(exc)[:200])

    # Close: one-way, and every live surface refuses afterwards.
    out = scalar("SELECT close_estate(%s)", (ea,), user=est2)
    r.check("est_close_non_mgr", out == "forbidden", out)
    out = scalar("SELECT close_estate(%s)", (ea,), user=est1)
    r.check("est_closed", out == "closed", out)
    out = scalar("SELECT close_estate(%s)", (ea,), user=est1)
    r.check("est_close_twice", out == "illegal_state", out)
    out = scalar("SELECT join_estate(%s, 'x')", (ea,), user=est4)
    r.check("est_join_closed_refused", out == "illegal_state", out)
    rows = q("SELECT outcome FROM create_visitor_pass"
             " (%s, %s, now(), now() + interval '1 hour')",
             (ea, "Late"), user=est2)
    r.check("est_pass_closed_refused",
            rows[0][0] == "illegal_state", str(rows))
    rows = q("SELECT outcome FROM create_due_period(%s, %s, %s)",
             (ea, "2027-01", 1_000), user=est1)
    r.check("est_due_closed_refused",
            rows[0][0] == "illegal_state", str(rows))
    rows = q("SELECT outcome FROM post_estate_notice(%s, %s)",
             (ea, "late"), user=est1)
    r.check("est_notice_closed_refused",
            rows[0][0] == "illegal_state", str(rows))

    # AMD-EST-06: the estates surface joins the DSAR export and the dues
    # queues join reconciliation.
    exp_est = scalar("SELECT dsar_export(%s)", (est2,), user=est2)
    r.check("est_dsar_export",
            exp_est is not None and "estates" in exp_est
            and len(exp_est["estates"]) >= 1
            and all("role" in e and "unitLabel" in e
                    and "memberState" in e and "dues" in e
                    and "passes" in e for e in exp_est["estates"])
            and all(k in exp_est for k in (
                "savings", "onboardingApplications", "whatsapp")),
            str(exp_est)[:200])
    rec_est = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("est_reconciliation_keys",
            rec_est is not None
            and all(k in rec_est for k in (
                "openEstateDueDisputes", "oldestEstateDueDisputeSeconds",
                "stuckEstateDuePeriods"))
            and rec_est["openEstateDueDisputes"] == 0
            and rec_est["stuckEstateDuePeriods"] == 0,
            str(rec_est)[:200])
    r.check("est_vertical_default_on",
            scalar("SELECT vertical_enabled('estates')", (),
                   user=est4) is True)

    # ------------------------- phase 8l: member-to-member lending ---------
    # AMD-LND-01..06: borrower-initiated credit over wallet holds — atomic
    # funding, one-shot repayment with truncating bps maths, disputes that
    # stay available with the rail down, lender forgiveness, and the
    # request-expiry / default clocks.
    lnd1, lnd2, lnd3, lnd4 = mkuser(), mkuser(), mkuser(), mkuser()
    lnd5, lnd6 = mkuser(), mkuser()
    under = mkuser(2010)
    for u in (lnd1, lnd2, lnd3, lnd4, lnd5, lnd6):
        wallets[u] = wallet_of(u)
    FUNDED[lnd2] = 2_000_000
    FUNDED[lnd4] = 1_000_000
    FUNDED[lnd6] = 300_000
    FUNDED[lnd1] = 200_000
    FUNDED[lnd3] = 100_000
    fund(wallets[lnd2], FUNDED[lnd2], "rehearsal-fund-lnd2-01")
    fund(wallets[lnd4], FUNDED[lnd4], "rehearsal-fund-lnd4-01")
    fund(wallets[lnd6], FUNDED[lnd6], "rehearsal-fund-lnd6-01")

    # Refusals the create definer owns: no caller, KYC, adult, and the
    # AMD-LND-01 bounds.
    rows = q("SELECT outcome FROM create_loan_request(1000, 100, 30)")
    r.check("lnd_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_loan_request(1000, 100, 30)",
             (), user=nk)
    r.check("lnd_create_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM create_loan_request(1000, 100, 30)",
             (), user=under)
    r.check("lnd_create_underage", rows[0][0] == "adult_required", str(rows))
    for bad in (0, 5_000_001):
        rows = q("SELECT outcome FROM create_loan_request(%s, 100, 30)",
                 (bad,), user=lnd1)
        r.check(f"lnd_create_bad_principal_{bad}",
                rows[0][0] == "invalid_principal", str(rows))
    for bad in (-1, 2001):
        rows = q("SELECT outcome FROM create_loan_request(1000, %s, 30)",
                 (bad,), user=lnd1)
        r.check(f"lnd_create_bad_interest_{bad}",
                rows[0][0] == "invalid_interest", str(rows))
    for bad in (6, 366):
        rows = q("SELECT outcome FROM create_loan_request(1000, 100, %s)",
                 (bad,), user=lnd1)
        r.check(f"lnd_create_bad_term_{bad}",
                rows[0][0] == "invalid_term", str(rows))

    # Flow A: a funded-and-repaid loan.
    rows = q("SELECT outcome, loan_id FROM create_loan_request"
             " (1000000, 1000, 30)", (), user=lnd1)
    r.check("lnd_created_a", rows[0][0] == "created", str(rows))
    loan_a = str(rows[0][1])
    r.check("lnd_rls_open_visible",
            scalar("SELECT count(*) FROM lending_loans WHERE loan_id = %s",
                   (loan_a,), user=lnd2) == 1)
    rows = q("SELECT cancel_loan_request(%s)", (loan_a,), user=lnd2)
    r.check("lnd_cancel_not_borrower",
            rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT fund_loan(%s)", (loan_a,), user=lnd2)
    r.check("lnd_fund_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT fund_loan(%s)", (loan_a,), user=nk, settlement="on")
    r.check("lnd_fund_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT fund_loan(%s)", (loan_a,), user=under, settlement="on")
    r.check("lnd_fund_underage", rows[0][0] == "adult_required", str(rows))
    rows = q("SELECT fund_loan(%s)", (str(uuid.uuid4()),),
             user=lnd2, settlement="on")
    r.check("lnd_fund_unknown", rows[0][0] == "unknown_loan", str(rows))
    rows = q("SELECT fund_loan(%s)", (loan_a,), user=lnd1, settlement="on")
    r.check("lnd_fund_self", rows[0][0] == "self_funding", str(rows))
    q("INSERT INTO blocks (blocker, blocked) VALUES (%s, %s)", (lnd2, lnd1))
    rows = q("SELECT fund_loan(%s)", (loan_a,), user=lnd2, settlement="on")
    r.check("lnd_fund_blocked", rows[0][0] == "blocked", str(rows))
    q("DELETE FROM blocks WHERE blocker = %s AND blocked = %s", (lnd2, lnd1))
    rows = q("SELECT fund_loan(%s)", (loan_a,), user=lnd5, settlement="on")
    r.check("lnd_fund_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))
    rows = q("SELECT fund_loan(%s)", (loan_a,), user=lnd2, settlement="on")
    r.check("lnd_funded_a", rows[0][0] == "funded", str(rows))
    rows = q("SELECT fund_loan(%s)", (loan_a,), user=lnd2, settlement="on")
    r.check("lnd_fund_again", rows[0][0] == "illegal_state", str(rows))
    r.check("lnd_fund_balances",
            balance(wallets[lnd2]) == 1_000_000
            and balance(wallets[lnd1]) == 1_000_000,
            f"{balance(wallets[lnd2])} / {balance(wallets[lnd1])}")
    r.check("lnd_no_pending_after_fund",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)
    r.check("lnd_due_at_set",
            scalar("SELECT due_at BETWEEN funded_at + interval '29 days'"
                   " AND funded_at + interval '31 days'"
                   " FROM lending_loans WHERE loan_id = %s",
                   (loan_a,)) is True)
    rows = q("SELECT outcome FROM repay_loan(%s)", (loan_a,),
             user=lnd2, settlement="on")
    r.check("lnd_repay_not_borrower", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM repay_loan(%s)", (loan_a,),
             user=lnd1, settlement="on")
    r.check("lnd_repay_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))
    fund(wallets[lnd1], FUNDED[lnd1], "rehearsal-fund-lnd1-01")
    rows = q("SELECT outcome, repayment_id FROM repay_loan(%s)", (loan_a,),
             user=lnd1, settlement="on")
    r.check("lnd_repaid_held", rows[0][0] == "held", str(rows))
    rep_a = str(rows[0][1])
    r.check("lnd_repay_amount",
            scalar("SELECT amount_minor FROM lending_repayments"
                   " WHERE repayment_id = %s", (rep_a,)) == 1_100_000)
    rows = q("SELECT outcome FROM repay_loan(%s)", (loan_a,),
             user=lnd1, settlement="on")
    r.check("lnd_repay_pending", rows[0][0] == "repayment_pending", str(rows))
    rows = q("SELECT confirm_repayment(%s)", (loan_a,),
             user=lnd1, settlement="on")
    r.check("lnd_confirm_not_lender", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT confirm_repayment(%s)", (loan_a,),
             user=lnd2, settlement="on")
    r.check("lnd_confirmed", rows[0][0] == "confirmed", str(rows))
    r.check("lnd_loan_repaid",
            scalar("SELECT state FROM lending_loans WHERE loan_id = %s",
                   (loan_a,)) == "repaid")
    r.check("lnd_final_balances",
            balance(wallets[lnd1]) == 100_000
            and balance(wallets[lnd2]) == 2_100_000,
            f"{balance(wallets[lnd1])} / {balance(wallets[lnd2])}")
    rows = q("SELECT confirm_repayment(%s)", (loan_a,),
             user=lnd2, settlement="on")
    r.check("lnd_confirm_again", rows[0][0] == "illegal_state", str(rows))

    # Flow B: dispute -> refund (loan stands) -> re-repay -> release.
    rows = q("SELECT outcome, loan_id FROM create_loan_request"
             " (400000, 500, 14)", (), user=lnd3)
    r.check("lnd_created_b", rows[0][0] == "created", str(rows))
    loan_b = str(rows[0][1])
    rows = q("SELECT fund_loan(%s)", (loan_b,), user=lnd4, settlement="on")
    r.check("lnd_funded_b", rows[0][0] == "funded", str(rows))
    fund(wallets[lnd3], FUNDED[lnd3], "rehearsal-fund-lnd3-01")
    rows = q("SELECT outcome, repayment_id FROM repay_loan(%s)", (loan_b,),
             user=lnd3, settlement="on")
    r.check("lnd_b_repaid_held", rows[0][0] == "held", str(rows))
    rep_b = str(rows[0][1])
    r.check("lnd_b_held_amount",
            scalar("SELECT amount_minor FROM lending_repayments"
                   " WHERE repayment_id = %s", (rep_b,)) == 420_000)
    rows = q("SELECT dispute_repayment(%s)", (rep_b,), user=lnd4)
    r.check("lnd_dispute_not_borrower",
            rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT dispute_repayment(%s)", (rep_b,), user=lnd3)
    r.check("lnd_disputed", rows[0][0] == "disputed", str(rows))
    rows = q("SELECT confirm_repayment(%s)", (loan_b,),
             user=lnd4, settlement="on")
    r.check("lnd_confirm_disputed",
            rows[0][0] == "illegal_state", str(rows))
    rows = q("SELECT resolve_loan_repayment(%s, 'refund')", (rep_b,),
             user=lnd3, settlement="on")
    r.check("lnd_resolve_not_mod", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT resolve_loan_repayment(%s, 'split')", (rep_b,),
             user=mod1, moderator="on", settlement="on")
    r.check("lnd_resolve_bad_decision",
            rows[0][0] == "invalid_decision", str(rows))
    rows = q("SELECT resolve_loan_repayment(%s, 'refund')", (rep_b,),
             user=mod1, moderator="on", settlement="on")
    r.check("lnd_resolved_refund", rows[0][0] == "resolved", str(rows))
    r.check("lnd_refund_restored",
            balance(wallets[lnd3]) == 500_000, str(balance(wallets[lnd3])))
    r.check("lnd_loan_still_active",
            scalar("SELECT state FROM lending_loans WHERE loan_id = %s",
                   (loan_b,)) == "active")
    rows = q("SELECT resolve_loan_repayment(%s, 'refund')", (rep_b,),
             user=mod1, moderator="on", settlement="on")
    r.check("lnd_resolve_twice", rows[0][0] == "illegal_state", str(rows))
    rows = q("SELECT outcome, repayment_id FROM repay_loan(%s)", (loan_b,),
             user=lnd3, settlement="on")
    r.check("lnd_re_repay_held", rows[0][0] == "held", str(rows))
    rep_b2 = str(rows[0][1])
    r.check("lnd_re_repay_new_row", rep_b2 != rep_b)
    rows = q("SELECT dispute_repayment(%s)", (rep_b2,), user=lnd3)
    r.check("lnd_re_disputed", rows[0][0] == "disputed", str(rows))
    rows = q("SELECT forgive_loan(%s)", (loan_b,), user=lnd4)
    r.check("lnd_forgive_with_dispute",
            rows[0][0] == "repayment_pending", str(rows))
    rows = q("SELECT resolve_loan_repayment(%s, 'release')", (rep_b2,),
             user=mod2, moderator="on", settlement="on")
    r.check("lnd_resolved_release", rows[0][0] == "resolved", str(rows))
    r.check("lnd_b_repaid",
            scalar("SELECT state FROM lending_loans WHERE loan_id = %s",
                   (loan_b,)) == "repaid")
    r.check("lnd_b_release_balances",
            balance(wallets[lnd3]) == 80_000
            and balance(wallets[lnd4]) == 1_020_000,
            f"{balance(wallets[lnd3])} / {balance(wallets[lnd4])}")

    # Flow C: the default clock, then forgiveness.
    rows = q("SELECT outcome, loan_id FROM create_loan_request"
             " (200000, 0, 7)", (), user=lnd5)
    r.check("lnd_created_c", rows[0][0] == "created", str(rows))
    loan_c = str(rows[0][1])
    rows = q("SELECT fund_loan(%s)", (loan_c,), user=lnd6, settlement="on")
    r.check("lnd_funded_c", rows[0][0] == "funded", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE lending_loans SET due_at = now() - interval '8 days'"
                 " WHERE loan_id = %s", (loan_c,))
    conn.execute("SET session_replication_role = DEFAULT")
    try:
        q("SELECT expire_stale_lending()")
        r.check("lnd_expirer_raise", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the definer MUST raise
        r.check("lnd_expirer_raise", "AMD-LND-05" in str(exc),
                str(exc)[:200])
    r.check("lnd_expire_default",
            scalar("SELECT expire_stale_lending()", (),
                   settlement="on") == 1)
    r.check("lnd_loan_defaulted",
            scalar("SELECT state FROM lending_loans WHERE loan_id = %s",
                   (loan_c,)) == "defaulted")
    rows = q("SELECT outcome FROM repay_loan(%s)", (loan_c,),
             user=lnd5, settlement="on")
    r.check("lnd_repay_defaulted", rows[0][0] == "illegal_state", str(rows))
    rows = q("SELECT forgive_loan(%s)", (loan_c,), user=lnd5)
    r.check("lnd_forgive_not_lender", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT forgive_loan(%s)", (loan_c,), user=lnd6)
    r.check("lnd_forgiven", rows[0][0] == "forgiven", str(rows))
    rows = q("SELECT forgive_loan(%s)", (loan_c,), user=lnd6)
    r.check("lnd_forgive_twice", rows[0][0] == "illegal_state", str(rows))

    # Flow D: an unfunded request expires at 30 days.
    rows = q("SELECT outcome, loan_id FROM create_loan_request"
             " (50000, 0, 7)", (), user=lnd5)
    r.check("lnd_created_d", rows[0][0] == "created", str(rows))
    loan_d = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE lending_loans"
                 " SET created_at = now() - interval '31 days'"
                 " WHERE loan_id = %s", (loan_d,))
    conn.execute("SET session_replication_role = DEFAULT")
    r.check("lnd_expire_request",
            scalar("SELECT expire_stale_lending()", (),
                   settlement="on") == 1)
    r.check("lnd_loan_expired",
            scalar("SELECT state FROM lending_loans WHERE loan_id = %s",
                   (loan_d,)) == "expired")
    rows = q("SELECT fund_loan(%s)", (loan_d,), user=lnd6, settlement="on")
    r.check("lnd_fund_expired", rows[0][0] == "illegal_state", str(rows))

    # AMD-LND-06: append-only events, immutable terms, the DSAR surface,
    # reconciliation and the default-on vertical.
    try:
        q("DELETE FROM lending_events WHERE loan_id = %s", (loan_a,))
        r.check("lnd_events_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("lnd_events_guard", "AMD-LND-06" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE lending_loans SET principal_minor = 1 WHERE loan_id = %s",
          (loan_a,))
        r.check("lnd_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("lnd_terms_immutable", "AMD-LND-01" in str(exc),
                str(exc)[:200])
    exp_lnd = scalar("SELECT dsar_export(%s)", (lnd3,), user=lnd3)
    r.check("lnd_dsar_export",
            exp_lnd is not None and "lending" in exp_lnd
            and any(l["role"] == "borrower"
                    and l["principalMinor"] == 400000
                    and len(l["repayments"]) == 2
                    for l in exp_lnd["lending"])
            and all(k in exp_lnd for k in (
                "estates", "savings", "onboardingApplications",
                "whatsapp")),
            str(exp_lnd)[:200])
    rec_lnd = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("lnd_reconciliation_keys",
            rec_lnd is not None
            and all(k in rec_lnd for k in (
                "openLendingDisputes", "oldestLendingDisputeSeconds",
                "stuckLendingLoans"))
            and rec_lnd["openLendingDisputes"] == 0
            and rec_lnd["stuckLendingLoans"] == 0,
            str(rec_lnd)[:200])
    r.check("lnd_vertical_default_on",
            scalar("SELECT vertical_enabled('lending')", (),
                   user=lnd5) is True)

    # ------------------------- phase 8m: member-to-member micro-cover ------
    # AMD-INS-01..06: two-sided escrow cover over wallet holds — atomic
    # underwriting (stake collateral + earned premium, void-before-return),
    # claims that stay available with the rail down, provider decisions,
    # moderated disputes, and the request-expiry / term-settle clocks.
    ins1, ins2, ins3, ins4 = mkuser(), mkuser(), mkuser(), mkuser()
    ins5, ins6 = mkuser(), mkuser()
    for u in (ins1, ins2, ins3, ins4, ins5, ins6):
        wallets[u] = wallet_of(u)
    FUNDED[ins1] = 300_000
    FUNDED[ins2] = 2_500_000
    FUNDED[ins3] = 150_000
    FUNDED[ins4] = 1_500_000
    FUNDED[ins6] = 400_000
    fund(wallets[ins1], FUNDED[ins1], "rehearsal-fund-ins1-01")
    fund(wallets[ins2], FUNDED[ins2], "rehearsal-fund-ins2-01")
    fund(wallets[ins3], FUNDED[ins3], "rehearsal-fund-ins3-01")
    fund(wallets[ins4], FUNDED[ins4], "rehearsal-fund-ins4-01")
    fund(wallets[ins6], FUNDED[ins6], "rehearsal-fund-ins6-01")

    # Refusals the create definer owns: no caller, KYC, adult, and the
    # AMD-INS-01 bounds.
    rows = q("SELECT outcome FROM create_cover_request"
             " (1000000, 50000, 'device', 30)")
    r.check("ins_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_cover_request"
             " (1000000, 50000, 'device', 30)", (), user=nk)
    r.check("ins_create_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM create_cover_request"
             " (1000000, 50000, 'device', 30)", (), user=under)
    r.check("ins_create_underage", rows[0][0] == "adult_required", str(rows))
    for bad in (0, 5_000_001):
        rows = q("SELECT outcome FROM create_cover_request"
                 " (%s, 50000, 'device', 30)", (bad,), user=ins1)
        r.check(f"ins_create_bad_cover_{bad}",
                rows[0][0] == "invalid_cover", str(rows))
    for bad in (0, 1_000_000):
        rows = q("SELECT outcome FROM create_cover_request"
                 " (1000000, %s, 'device', 30)", (bad,), user=ins1)
        r.check(f"ins_create_bad_premium_{bad}",
                rows[0][0] == "invalid_premium", str(rows))
    rows = q("SELECT outcome FROM create_cover_request"
             " (1000000, 50000, 'life', 30)", (), user=ins1)
    r.check("ins_create_bad_category",
            rows[0][0] == "invalid_category", str(rows))
    for bad in (6, 366):
        rows = q("SELECT outcome FROM create_cover_request"
                 " (1000000, 50000, 'device', %s)", (bad,), user=ins1)
        r.check(f"ins_create_bad_term_{bad}",
                rows[0][0] == "invalid_term", str(rows))

    # Atomicity: the premium hold fails — the stake voids before the
    # refusal returns, and the policy stays open.
    rows = q("SELECT outcome, policy_id FROM create_cover_request"
             " (200000, 150000, 'asset', 30)", (), user=ins5)
    r.check("ins_created_atomic", rows[0][0] == "created", str(rows))
    pol_at = str(rows[0][1])
    rows = q("SELECT underwrite_policy(%s)", (pol_at,),
             user=ins2, settlement="on")
    r.check("ins_underwrite_premium_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))
    r.check("ins_atomic_stake_voided",
            balance(wallets[ins2]) == 2_500_000,
            str(balance(wallets[ins2])))
    r.check("ins_atomic_no_pending",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)
    r.check("ins_atomic_still_open",
            scalar("SELECT state FROM insurance_policies"
                   " WHERE policy_id = %s", (pol_at,)) == "open")
    rows = q("SELECT cancel_cover_request(%s)", (pol_at,), user=ins2)
    r.check("ins_cancel_not_covered", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_cover_request(%s)", (pol_at,), user=ins5)
    r.check("ins_cancelled", rows[0][0] == "cancelled", str(rows))
    rows = q("SELECT cancel_cover_request(%s)", (pol_at,), user=ins5)
    r.check("ins_cancel_twice", rows[0][0] == "illegal_state", str(rows))

    # Flow A: underwrite -> claim -> accept (the payout path).
    rows = q("SELECT outcome, policy_id FROM create_cover_request"
             " (1000000, 50000, 'device', 30)", (), user=ins1)
    r.check("ins_created_a", rows[0][0] == "created", str(rows))
    pol_a = str(rows[0][1])
    r.check("ins_rls_open_visible",
            scalar("SELECT count(*) FROM insurance_policies"
                   " WHERE policy_id = %s", (pol_a,), user=ins2) == 1)
    rows = q("SELECT underwrite_policy(%s)", (pol_a,), user=ins2)
    r.check("ins_underwrite_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT underwrite_policy(%s)", (pol_a,),
             user=nk, settlement="on")
    r.check("ins_underwrite_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT underwrite_policy(%s)", (pol_a,),
             user=under, settlement="on")
    r.check("ins_underwrite_underage",
            rows[0][0] == "adult_required", str(rows))
    rows = q("SELECT underwrite_policy(%s)", (str(uuid.uuid4()),),
             user=ins2, settlement="on")
    r.check("ins_underwrite_unknown",
            rows[0][0] == "unknown_policy", str(rows))
    rows = q("SELECT underwrite_policy(%s)", (pol_a,),
             user=ins1, settlement="on")
    r.check("ins_underwrite_self",
            rows[0][0] == "self_underwriting", str(rows))
    q("INSERT INTO blocks (blocker, blocked) VALUES (%s, %s)", (ins2, ins1))
    rows = q("SELECT underwrite_policy(%s)", (pol_a,),
             user=ins2, settlement="on")
    r.check("ins_underwrite_blocked", rows[0][0] == "blocked", str(rows))
    q("DELETE FROM blocks WHERE blocker = %s AND blocked = %s", (ins2, ins1))
    rows = q("SELECT underwrite_policy(%s)", (pol_a,),
             user=ins6, settlement="on")
    r.check("ins_underwrite_stake_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))
    rows = q("SELECT underwrite_policy(%s)", (pol_a,),
             user=ins2, settlement="on")
    r.check("ins_underwritten_a", rows[0][0] == "underwritten", str(rows))
    rows = q("SELECT underwrite_policy(%s)", (pol_a,),
             user=ins4, settlement="on")
    r.check("ins_underwrite_again", rows[0][0] == "illegal_state", str(rows))
    r.check("ins_two_holds_pending",
            scalar("SELECT count(*) FROM wallet_holds h"
                   " JOIN insurance_policies p"
                   " ON h.hold_id = p.stake_hold_id"
                   " OR h.hold_id = p.premium_hold_id"
                   " WHERE p.policy_id = %s AND h.state = 'pending'",
                   (pol_a,)) == 2)
    r.check("ins_term_ends_set",
            scalar("SELECT term_ends_at BETWEEN underwritten_at + interval '29 days'"
                   " AND underwritten_at + interval '31 days'"
                   " FROM insurance_policies WHERE policy_id = %s",
                   (pol_a,)) is True)
    rows = q("SELECT outcome FROM file_claim(%s, 'damage', current_date)",
             (pol_a,), user=ins2)
    r.check("ins_claim_not_covered", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM file_claim(%s, 'act_of_god', current_date)",
             (pol_a,), user=ins1)
    r.check("ins_claim_bad_reason",
            rows[0][0] == "invalid_reason", str(rows))
    rows = q("SELECT outcome FROM file_claim"
             " (%s, 'damage', current_date + 1)", (pol_a,), user=ins1)
    r.check("ins_claim_future_date",
            rows[0][0] == "invalid_incident_date", str(rows))
    rows = q("SELECT outcome, claim_id FROM file_claim"
             " (%s, 'damage', current_date)", (pol_a,), user=ins1)
    r.check("ins_claimed_a", rows[0][0] == "filed", str(rows))
    claim_a = str(rows[0][1])
    rows = q("SELECT outcome FROM file_claim(%s, 'loss', current_date)",
             (pol_a,), user=ins1)
    r.check("ins_claim_pending", rows[0][0] == "claim_pending", str(rows))
    rows = q("SELECT accept_claim(%s)", (claim_a,), user=ins1)
    r.check("ins_accept_not_provider", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT accept_claim(%s)", (claim_a,), user=ins2)
    r.check("ins_accept_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT accept_claim(%s)", (claim_a,),
             user=ins2, settlement="on")
    r.check("ins_accepted_a", rows[0][0] == "accepted", str(rows))
    r.check("ins_policy_paid_out",
            scalar("SELECT state FROM insurance_policies"
                   " WHERE policy_id = %s", (pol_a,)) == "paid_out")
    r.check("ins_a_balances",
            balance(wallets[ins1]) == 1_250_000
            and balance(wallets[ins2]) == 1_550_000,
            f"{balance(wallets[ins1])} / {balance(wallets[ins2])}")
    r.check("ins_no_pending_after_payout",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)
    rows = q("SELECT accept_claim(%s)", (claim_a,),
             user=ins2, settlement="on")
    r.check("ins_accept_again", rows[0][0] == "illegal_state", str(rows))

    # Flow B: reject -> re-file -> dispute -> uphold.
    rows = q("SELECT outcome, policy_id FROM create_cover_request"
             " (500000, 40000, 'asset', 14)", (), user=ins3)
    r.check("ins_created_b", rows[0][0] == "created", str(rows))
    pol_b = str(rows[0][1])
    rows = q("SELECT underwrite_policy(%s)", (pol_b,),
             user=ins4, settlement="on")
    r.check("ins_underwritten_b", rows[0][0] == "underwritten", str(rows))
    rows = q("SELECT outcome, claim_id FROM file_claim"
             " (%s, 'loss', current_date)", (pol_b,), user=ins3)
    r.check("ins_claimed_b", rows[0][0] == "filed", str(rows))
    claim_b = str(rows[0][1])
    rows = q("SELECT reject_claim(%s)", (claim_b,), user=ins3)
    r.check("ins_reject_not_provider", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT reject_claim(%s)", (claim_b,), user=ins4)
    r.check("ins_rejected_b", rows[0][0] == "rejected", str(rows))
    rows = q("SELECT outcome, claim_id FROM file_claim"
             " (%s, 'theft', current_date)", (pol_b,), user=ins3)
    r.check("ins_refile_after_rejection", rows[0][0] == "filed", str(rows))
    claim_b2 = str(rows[0][1])
    r.check("ins_refile_new_row", claim_b2 != claim_b)
    rows = q("SELECT reject_claim(%s)", (claim_b2,), user=ins4)
    r.check("ins_rejected_b2", rows[0][0] == "rejected", str(rows))
    rows = q("SELECT dispute_claim(%s)", (claim_b2,), user=ins4)
    r.check("ins_dispute_not_covered", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT dispute_claim(%s)", (claim_b2,), user=ins3)
    r.check("ins_disputed_b", rows[0][0] == "disputed", str(rows))
    rec_ins = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("ins_recon_counts_dispute",
            rec_ins is not None and rec_ins["openInsuranceDisputes"] == 1,
            str(rec_ins)[:200])
    rows = q("SELECT resolve_insurance_claim(%s, 'uphold')", (claim_b2,),
             user=ins3, settlement="on")
    r.check("ins_resolve_not_mod", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT resolve_insurance_claim(%s, 'uphold')", (claim_b2,),
             user=mod1, moderator="on")
    r.check("ins_resolve_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT resolve_insurance_claim(%s, 'split')", (claim_b2,),
             user=mod1, moderator="on", settlement="on")
    r.check("ins_resolve_bad_decision",
            rows[0][0] == "invalid_decision", str(rows))
    rows = q("SELECT resolve_insurance_claim(%s, 'uphold')", (claim_b2,),
             user=mod1, moderator="on", settlement="on")
    r.check("ins_resolved_uphold", rows[0][0] == "resolved", str(rows))
    r.check("ins_b_claim_upheld",
            scalar("SELECT state FROM insurance_claims"
                   " WHERE claim_id = %s", (claim_b2,)) == "upheld")
    r.check("ins_b_policy_settled",
            scalar("SELECT state FROM insurance_policies"
                   " WHERE policy_id = %s", (pol_b,)) == "settled")
    r.check("ins_b_balances",
            balance(wallets[ins3]) == 110_000
            and balance(wallets[ins4]) == 1_540_000,
            f"{balance(wallets[ins3])} / {balance(wallets[ins4])}")
    rows = q("SELECT resolve_insurance_claim(%s, 'uphold')", (claim_b2,),
             user=mod1, moderator="on", settlement="on")
    r.check("ins_resolve_twice", rows[0][0] == "illegal_state", str(rows))

    # Flow C: dispute -> payout.
    rows = q("SELECT outcome, policy_id FROM create_cover_request"
             " (800000, 60000, 'travel', 60)", (), user=ins1)
    r.check("ins_created_c", rows[0][0] == "created", str(rows))
    pol_c = str(rows[0][1])
    rows = q("SELECT underwrite_policy(%s)", (pol_c,),
             user=ins2, settlement="on")
    r.check("ins_underwritten_c", rows[0][0] == "underwritten", str(rows))
    rows = q("SELECT outcome, claim_id FROM file_claim"
             " (%s, 'theft', current_date)", (pol_c,), user=ins1)
    r.check("ins_claimed_c", rows[0][0] == "filed", str(rows))
    claim_c = str(rows[0][1])
    rows = q("SELECT reject_claim(%s)", (claim_c,), user=ins2)
    r.check("ins_rejected_c", rows[0][0] == "rejected", str(rows))
    rows = q("SELECT dispute_claim(%s)", (claim_c,), user=ins1)
    r.check("ins_disputed_c", rows[0][0] == "disputed", str(rows))
    rows = q("SELECT resolve_insurance_claim(%s, 'payout')", (claim_c,),
             user=mod2, moderator="on", settlement="on")
    r.check("ins_resolved_payout", rows[0][0] == "resolved", str(rows))
    r.check("ins_c_claim_paid",
            scalar("SELECT state FROM insurance_claims"
                   " WHERE claim_id = %s", (claim_c,)) == "paid")
    r.check("ins_c_balances",
            balance(wallets[ins1]) == 1_990_000
            and balance(wallets[ins2]) == 810_000,
            f"{balance(wallets[ins1])} / {balance(wallets[ins2])}")

    # Flow D: a live claim pauses the term clock, then the provider pays.
    rows = q("SELECT outcome, policy_id FROM create_cover_request"
             " (200000, 20000, 'health', 7)", (), user=ins3)
    r.check("ins_created_d", rows[0][0] == "created", str(rows))
    pol_d = str(rows[0][1])
    rows = q("SELECT underwrite_policy(%s)", (pol_d,),
             user=ins4, settlement="on")
    r.check("ins_underwritten_d", rows[0][0] == "underwritten", str(rows))
    rows = q("SELECT outcome, claim_id FROM file_claim"
             " (%s, 'accident', current_date)", (pol_d,), user=ins3)
    r.check("ins_claimed_d", rows[0][0] == "filed", str(rows))
    claim_d = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE insurance_policies"
                 " SET term_ends_at = now() - interval '8 days'"
                 " WHERE policy_id = %s", (pol_d,))
    conn.execute("SET session_replication_role = DEFAULT")
    rec_ins = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("ins_stuck_recon_counts",
            rec_ins is not None and rec_ins["stuckInsurancePolicies"] == 1,
            str(rec_ins)[:200])
    r.check("ins_live_claim_shields_clock",
            scalar("SELECT expire_stale_insurance()", (),
                   settlement="on") == 0)
    r.check("ins_d_still_active",
            scalar("SELECT state FROM insurance_policies"
                   " WHERE policy_id = %s", (pol_d,)) == "active")
    rows = q("SELECT outcome FROM file_claim(%s, 'loss', current_date)",
             (pol_d,), user=ins3)
    r.check("ins_claim_after_term", rows[0][0] == "cover_ended", str(rows))
    rows = q("SELECT accept_claim(%s)", (claim_d,),
             user=ins4, settlement="on")
    r.check("ins_accepted_d", rows[0][0] == "accepted", str(rows))
    r.check("ins_d_balances",
            balance(wallets[ins3]) == 290_000
            and balance(wallets[ins4]) == 1_360_000,
            f"{balance(wallets[ins3])} / {balance(wallets[ins4])}")

    # Flow E: a clean term settles on the clock — stake voided, premium
    # earned.
    rows = q("SELECT outcome, policy_id FROM create_cover_request"
             " (150000, 10000, 'other', 7)", (), user=ins3)
    r.check("ins_created_e", rows[0][0] == "created", str(rows))
    pol_e = str(rows[0][1])
    rows = q("SELECT underwrite_policy(%s)", (pol_e,),
             user=ins4, settlement="on")
    r.check("ins_underwritten_e", rows[0][0] == "underwritten", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE insurance_policies"
                 " SET term_ends_at = now() - interval '1 day'"
                 " WHERE policy_id = %s", (pol_e,))
    conn.execute("SET session_replication_role = DEFAULT")
    r.check("ins_term_settle",
            scalar("SELECT expire_stale_insurance()", (),
                   settlement="on") == 1)
    r.check("ins_e_settled",
            scalar("SELECT state FROM insurance_policies"
                   " WHERE policy_id = %s", (pol_e,)) == "settled")
    r.check("ins_e_balances",
            balance(wallets[ins3]) == 280_000
            and balance(wallets[ins4]) == 1_370_000,
            f"{balance(wallets[ins3])} / {balance(wallets[ins4])}")

    # Flow F: an ununderwritten request expires at 30 days; the expirer
    # refuses to run without the settlement gate.
    rows = q("SELECT outcome, policy_id FROM create_cover_request"
             " (50000, 10000, 'event', 7)", (), user=ins5)
    r.check("ins_created_f", rows[0][0] == "created", str(rows))
    pol_f = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE insurance_policies"
                 " SET created_at = now() - interval '31 days'"
                 " WHERE policy_id = %s", (pol_f,))
    conn.execute("SET session_replication_role = DEFAULT")
    try:
        q("SELECT expire_stale_insurance()")
        r.check("ins_expirer_raise", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the definer MUST raise
        r.check("ins_expirer_raise", "AMD-INS-05" in str(exc),
                str(exc)[:200])
    r.check("ins_expire_request",
            scalar("SELECT expire_stale_insurance()", (),
                   settlement="on") == 1)
    r.check("ins_f_expired",
            scalar("SELECT state FROM insurance_policies"
                   " WHERE policy_id = %s", (pol_f,)) == "expired")
    rows = q("SELECT underwrite_policy(%s)", (pol_f,),
             user=ins6, settlement="on")
    r.check("ins_underwrite_expired", rows[0][0] == "illegal_state", str(rows))

    # AMD-INS-06: append-only events, immutable terms, the DSAR surface,
    # reconciliation and the default-on vertical.
    try:
        q("DELETE FROM insurance_events WHERE policy_id = %s", (pol_a,))
        r.check("ins_events_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("ins_events_guard", "AMD-INS-06" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE insurance_policies SET cover_amount_minor = 1"
          " WHERE policy_id = %s", (pol_a,))
        r.check("ins_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("ins_terms_immutable", "AMD-INS-01" in str(exc),
                str(exc)[:200])
    exp_ins = scalar("SELECT dsar_export(%s)", (ins3,), user=ins3)
    r.check("ins_dsar_export",
            exp_ins is not None and "insurance" in exp_ins
            and any(p["role"] == "covered"
                    and p["coverAmountMinor"] == 200000
                    and len(p["claims"]) == 1
                    for p in exp_ins["insurance"])
            and all(k in exp_ins for k in (
                "estates", "savings", "lending", "onboardingApplications",
                "whatsapp")),
            str(exp_ins)[:200])
    rec_ins = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("ins_reconciliation_keys",
            rec_ins is not None
            and all(k in rec_ins for k in (
                "openInsuranceDisputes", "oldestInsuranceDisputeSeconds",
                "stuckInsurancePolicies"))
            and rec_ins["openInsuranceDisputes"] == 0
            and rec_ins["stuckInsurancePolicies"] == 0,
            str(rec_ins)[:200])
    r.check("ins_vertical_default_on",
            scalar("SELECT vertical_enabled('insurance')", (),
                   user=ins5) is True)
    r.check("ins_events_recorded",
            scalar("SELECT count(*) FROM insurance_events"
                   " WHERE policy_id = %s", (pol_a,)) == 4)
    r.check("ins_final_zero_pending_holds",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)

    # ------------------------- phase 8n: ticketed gatherings --------------
    # AMD-EVT-01..06: single-sided ticket escrow over wallet holds —
    # atomic purchase with capacity and duplicate refusals, the ungated
    # one-time door stamp, atomic completion paying the held tickets
    # (disputed stay put), atomic cancellation refunding held and
    # disputed alike, moderated refund/release resolution, and the
    # 30-day auto-cancel clock.
    evt1, evt2, evt3, evt4 = mkuser(), mkuser(), mkuser(), mkuser()
    evt5 = mkuser()
    for u in (evt1, evt2, evt3, evt4, evt5):
        wallets[u] = wallet_of(u)
    FUNDED[evt1] = 100_000
    FUNDED[evt2] = 500_000
    FUNDED[evt3] = 300_000
    FUNDED[evt4] = 200_000
    fund(wallets[evt1], FUNDED[evt1], "rehearsal-fund-evt1-01")
    fund(wallets[evt2], FUNDED[evt2], "rehearsal-fund-evt2-01")
    fund(wallets[evt3], FUNDED[evt3], "rehearsal-fund-evt3-01")
    fund(wallets[evt4], FUNDED[evt4], "rehearsal-fund-evt4-01")

    # Refusals the create definer owns: no caller, KYC (never adult —
    # events are all-ages), and the AMD-EVT-01 bounds.
    rows = q("SELECT outcome FROM create_event"
             " ('Gig', 'concert', 50000, 100, now() + interval '2 days')")
    r.check("evt_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_event"
             " ('Gig', 'concert', 50000, 100, now() + interval '2 days')",
             (), user=nk)
    r.check("evt_create_kyc", rows[0][0] == "kyc_required", str(rows))
    for bad in ("", "x" * 121):
        rows = q("SELECT outcome FROM create_event"
                 " (%s, 'concert', 50000, 100,"
                 "  now() + interval '2 days')", (bad,), user=evt1)
        r.check(f"evt_create_bad_title_{len(bad)}",
                rows[0][0] == "invalid_title", str(rows))
    rows = q("SELECT outcome FROM create_event"
             " ('Gig', 'rave', 50000, 100, now() + interval '2 days')",
             (), user=evt1)
    r.check("evt_create_bad_category",
            rows[0][0] == "invalid_category", str(rows))
    for bad in (0, 5_000_001):
        rows = q("SELECT outcome FROM create_event"
                 " ('Gig', 'concert', %s, 100,"
                 "  now() + interval '2 days')", (bad,), user=evt1)
        r.check(f"evt_create_bad_price_{bad}",
                rows[0][0] == "invalid_price", str(rows))
    for bad in (0, 10_001):
        rows = q("SELECT outcome FROM create_event"
                 " ('Gig', 'concert', 50000, %s,"
                 "  now() + interval '2 days')", (bad,), user=evt1)
        r.check(f"evt_create_bad_capacity_{bad}",
                rows[0][0] == "invalid_capacity", str(rows))
    rows = q("SELECT outcome FROM create_event"
             " ('Gig', 'concert', 50000, 100, now() - interval '1 day')",
             (), user=evt1)
    r.check("evt_create_past_start",
            rows[0][0] == "invalid_starts_at", str(rows))
    rows = q("SELECT outcome FROM create_event"
             " ('Gig', 'concert', 50000, 100, now() + interval '366 days')",
             (), user=evt1)
    r.check("evt_create_far_start",
            rows[0][0] == "invalid_starts_at", str(rows))
    # Events are all-ages: a KYC-verified minor lists fine — the
    # catalogue carries no adult gate for this vertical.
    rows = q("SELECT outcome FROM create_event"
             " ('School Fair', 'other', 1000, 50,"
             "  now() + interval '10 days')", (), user=under)
    r.check("evt_create_underage_ok", rows[0][0] == "created", str(rows))

    # Flow A: purchase -> check-in -> dispute -> complete -> moderated
    # refund. Completion pays the held tickets; the disputed one stays.
    rows = q("SELECT outcome, event_id FROM create_event"
             " ('Jazz Night', 'concert', 50000, 3,"
             "  now() + interval '2 days')", (), user=evt1)
    r.check("evt_created_a", rows[0][0] == "created", str(rows))
    evt_a = str(rows[0][1])
    r.check("evt_rls_open_visible",
            scalar("SELECT count(*) FROM event_listings"
                   " WHERE event_id = %s", (evt_a,), user=evt2) == 1)
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_a,), user=evt2)
    r.check("evt_buy_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_a,),
             user=nk, settlement="on")
    r.check("evt_buy_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM buy_ticket(%s)", (str(uuid.uuid4()),),
             user=evt2, settlement="on")
    r.check("evt_buy_unknown", rows[0][0] == "unknown_event", str(rows))
    rows = q("SELECT outcome, ticket_id FROM buy_ticket(%s)", (evt_a,),
             user=evt2, settlement="on")
    r.check("evt_bought_a2", rows[0][0] == "purchased", str(rows))
    tick_a2 = str(rows[0][1])
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_a,),
             user=evt2, settlement="on")
    r.check("evt_buy_duplicate", rows[0][0] == "duplicate_ticket", str(rows))
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_a,),
             user=evt1, settlement="on")
    r.check("evt_buy_self", rows[0][0] == "self_purchase", str(rows))
    q("INSERT INTO blocks (blocker, blocked) VALUES (%s, %s)", (evt4, evt1))
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_a,),
             user=evt4, settlement="on")
    r.check("evt_buy_blocked", rows[0][0] == "blocked", str(rows))
    q("DELETE FROM blocks WHERE blocker = %s AND blocked = %s", (evt4, evt1))
    rows = q("SELECT outcome, ticket_id FROM buy_ticket(%s)", (evt_a,),
             user=evt3, settlement="on")
    r.check("evt_bought_a3", rows[0][0] == "purchased", str(rows))
    tick_a3 = str(rows[0][1])
    r.check("evt_a_hold_pending",
            scalar("SELECT h.state FROM wallet_holds h"
                   " JOIN event_tickets t ON t.hold_id = h.hold_id"
                   " WHERE t.ticket_id = %s", (tick_a2,)) == "pending")
    # The door: organizer-only, once, ungated.
    rows = q("SELECT check_in_ticket(%s)", (tick_a2,), user=evt2)
    r.check("evt_checkin_not_org", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT check_in_ticket(%s)", (tick_a2,), user=evt1)
    r.check("evt_checked_in_a2", rows[0][0] == "checked_in", str(rows))
    rows = q("SELECT check_in_ticket(%s)", (tick_a2,), user=evt1)
    r.check("evt_checkin_twice",
            rows[0][0] == "already_checked_in", str(rows))
    # The dispute: attendee-only, ungated.
    rows = q("SELECT dispute_ticket(%s)", (tick_a3,), user=evt1)
    r.check("evt_dispute_not_attendee", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT dispute_ticket(%s)", (tick_a3,), user=evt3)
    r.check("evt_disputed_a3", rows[0][0] == "disputed", str(rows))
    # Completion refuses before the start; sales close after it.
    rows = q("SELECT complete_event(%s)", (evt_a,),
             user=evt1, settlement="on")
    r.check("evt_complete_not_started",
            rows[0][0] == "not_started", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE event_listings"
                 " SET starts_at = now() - interval '1 hour'"
                 " WHERE event_id = %s", (evt_a,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_a,),
             user=evt4, settlement="on")
    r.check("evt_buy_started", rows[0][0] == "event_started", str(rows))
    rows = q("SELECT complete_event(%s)", (evt_a,), user=evt2)
    r.check("evt_complete_not_org", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT complete_event(%s)", (evt_a,), user=evt1)
    r.check("evt_complete_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT complete_event(%s)", (evt_a,),
             user=evt1, settlement="on")
    r.check("evt_completed_a", rows[0][0] == "completed", str(rows))
    # A hold parks value without a ledger entry — the ledger moves only
    # when _event_pay_held posts the paired transfer entries. evt2's
    # settled ticket debited 50,000; evt3's disputed ticket is still
    # parked, so evt3's ledger has not moved.
    r.check("evt_a_balances",
            balance(wallets[evt1]) == 150_000
            and balance(wallets[evt2]) == 450_000
            and balance(wallets[evt3]) == 300_000,
            f"{balance(wallets[evt1])} / {balance(wallets[evt2])}"
            f" / {balance(wallets[evt3])}")
    r.check("evt_a_disputed_survives",
            scalar("SELECT state FROM event_tickets"
                   " WHERE ticket_id = %s", (tick_a3,)) == "disputed")
    rows = q("SELECT complete_event(%s)", (evt_a,),
             user=evt1, settlement="on")
    r.check("evt_complete_again", rows[0][0] == "illegal_state", str(rows))
    # The moderated refund.
    rows = q("SELECT resolve_event_ticket(%s, 'refund')", (tick_a3,),
             user=evt1, settlement="on")
    r.check("evt_resolve_not_mod", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT resolve_event_ticket(%s, 'split')", (tick_a3,),
             user=mod1, moderator="on", settlement="on")
    r.check("evt_resolve_bad_decision",
            rows[0][0] == "invalid_decision", str(rows))
    rows = q("SELECT resolve_event_ticket(%s, 'refund')", (tick_a3,),
             user=mod1, moderator="on", settlement="on")
    r.check("evt_resolved_refund", rows[0][0] == "resolved", str(rows))
    r.check("evt_a3_refunded",
            scalar("SELECT state FROM event_tickets"
                   " WHERE ticket_id = %s", (tick_a3,)) == "refunded")
    r.check("evt_a3_balance",
            balance(wallets[evt3]) == 300_000,
            str(balance(wallets[evt3])))

    # Flow D: a moderated release — the organizer is paid while the
    # event is still open.
    rows = q("SELECT outcome, event_id FROM create_event"
             " ('Tech Meetup', 'meetup', 50000, 5,"
             "  now() + interval '5 days')", (), user=evt1)
    r.check("evt_created_d", rows[0][0] == "created", str(rows))
    evt_d = str(rows[0][1])
    rows = q("SELECT outcome, ticket_id FROM buy_ticket(%s)", (evt_d,),
             user=evt2, settlement="on")
    r.check("evt_bought_d2", rows[0][0] == "purchased", str(rows))
    tick_d2 = str(rows[0][1])
    rows = q("SELECT dispute_ticket(%s)", (tick_d2,), user=evt2)
    r.check("evt_disputed_d2", rows[0][0] == "disputed", str(rows))
    rows = q("SELECT resolve_event_ticket(%s, 'release')", (tick_d2,),
             user=mod1, moderator="on", settlement="on")
    r.check("evt_resolved_release", rows[0][0] == "resolved", str(rows))
    r.check("evt_d2_settled",
            scalar("SELECT state FROM event_tickets"
                   " WHERE ticket_id = %s", (tick_d2,)) == "settled")
    r.check("evt_d_balances",
            balance(wallets[evt1]) == 200_000
            and balance(wallets[evt2]) == 400_000,
            f"{balance(wallets[evt1])} / {balance(wallets[evt2])}")

    # Flow B: a capacity-of-one event sells out; the cancellation
    # refunds the live ticket atomically.
    rows = q("SELECT outcome, event_id FROM create_event"
             " ('Cup Final', 'sports', 50000, 1,"
             "  now() + interval '3 days')", (), user=evt5)
    r.check("evt_created_b", rows[0][0] == "created", str(rows))
    evt_b = str(rows[0][1])
    rows = q("SELECT outcome, ticket_id FROM buy_ticket(%s)", (evt_b,),
             user=evt3, settlement="on")
    r.check("evt_bought_b3", rows[0][0] == "purchased", str(rows))
    tick_b3 = str(rows[0][1])
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_b,),
             user=evt4, settlement="on")
    r.check("evt_buy_sold_out", rows[0][0] == "sold_out", str(rows))
    rows = q("SELECT cancel_event(%s)", (evt_b,), user=evt3)
    r.check("evt_cancel_not_org", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_event(%s)", (evt_b,), user=evt5)
    r.check("evt_cancel_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_event(%s)", (evt_b,),
             user=evt5, settlement="on")
    r.check("evt_cancelled_b", rows[0][0] == "cancelled", str(rows))
    r.check("evt_b3_refunded",
            scalar("SELECT state FROM event_tickets"
                   " WHERE ticket_id = %s", (tick_b3,)) == "refunded")
    r.check("evt_b3_balance",
            balance(wallets[evt3]) == 300_000,
            str(balance(wallets[evt3])))
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_b,),
             user=evt4, settlement="on")
    r.check("evt_buy_cancelled", rows[0][0] == "illegal_state", str(rows))
    rows = q("SELECT cancel_event(%s)", (evt_b,),
             user=evt5, settlement="on")
    r.check("evt_cancel_twice", rows[0][0] == "illegal_state", str(rows))

    # Flow C: the auto-cancel clock — an event still open 30 days after
    # its start cancels with a full refund; the expirer refuses to run
    # without the settlement gate.
    rows = q("SELECT outcome, event_id FROM create_event"
             " ('Book Club', 'other', 50000, 10,"
             "  now() + interval '1 day')", (), user=evt1)
    r.check("evt_created_c", rows[0][0] == "created", str(rows))
    evt_c = str(rows[0][1])
    rows = q("SELECT outcome, ticket_id FROM buy_ticket(%s)", (evt_c,),
             user=evt4, settlement="on")
    r.check("evt_bought_c4", rows[0][0] == "purchased", str(rows))
    tick_c4 = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE event_listings"
                 " SET starts_at = now() - interval '31 days'"
                 " WHERE event_id = %s", (evt_c,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM buy_ticket(%s)", (evt_c,),
             user=evt2, settlement="on")
    r.check("evt_buy_c_started", rows[0][0] == "event_started", str(rows))
    try:
        q("SELECT expire_stale_events()")
        r.check("evt_expirer_raise", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the definer MUST raise
        r.check("evt_expirer_raise", "AMD-EVT-06" in str(exc),
                str(exc)[:200])
    r.check("evt_expire_c",
            scalar("SELECT expire_stale_events()", (),
                   settlement="on") == 1)
    r.check("evt_c_cancelled",
            scalar("SELECT state FROM event_listings"
                   " WHERE event_id = %s", (evt_c,)) == "cancelled")
    r.check("evt_c4_refunded",
            scalar("SELECT state FROM event_tickets"
                   " WHERE ticket_id = %s", (tick_c4,)) == "refunded")
    r.check("evt_c4_balance",
            balance(wallets[evt4]) == 200_000,
            str(balance(wallets[evt4])))

    # AMD-EVT-01/03/06: append-only log, immutable terms, the one-time
    # stamp, the DSAR surface, reconciliation and the default-on
    # vertical.
    try:
        q("DELETE FROM event_log WHERE event_id = %s", (evt_a,))
        r.check("evt_log_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("evt_log_guard", "AMD-EVT-06" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE event_listings SET title = 'x' WHERE event_id = %s",
          (evt_a,))
        r.check("evt_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("evt_terms_immutable", "AMD-EVT-01" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE event_tickets SET checked_in_at = now()"
          " WHERE ticket_id = %s", (tick_a3,))
        r.check("evt_stamp_once", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("evt_stamp_once", "AMD-EVT-03" in str(exc),
                str(exc)[:200])
    exp_evt = scalar("SELECT dsar_export(%s)", (evt1,), user=evt1)
    r.check("evt_dsar_export",
            exp_evt is not None and "events" in exp_evt
            and any(e["role"] == "organizer"
                    and e["ticketPriceMinor"] == 50000
                    and e["title"] == "Jazz Night"
                    and len(e["tickets"]) == 2
                    for e in exp_evt["events"])
            and all(k in exp_evt for k in (
                "estates", "savings", "lending", "insurance",
                "onboardingApplications", "whatsapp")),
            str(exp_evt)[:200])
    rec_evt = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("evt_reconciliation_keys",
            rec_evt is not None
            and all(k in rec_evt for k in (
                "openEventDisputes", "oldestEventDisputeSeconds",
                "stuckEventTickets"))
            and rec_evt["openEventDisputes"] == 0
            and rec_evt["stuckEventTickets"] == 0,
            str(rec_evt)[:200])
    r.check("evt_vertical_default_on",
            scalar("SELECT vertical_enabled('events')", (),
                   user=evt5) is True)
    # created, purchased x2, checked_in, disputed, settled, completed,
    # refund-resolved.
    r.check("evt_log_recorded",
            scalar("SELECT count(*) FROM event_log"
                   " WHERE event_id = %s", (evt_a,)) == 8)
    r.check("evt_final_zero_pending_holds",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)

    # ------------------------- phase 8o: gig and shift work -----------------
    # AMD-JOB-01..06: poster-side escrow over wallet holds — ungated
    # posting, atomic acceptance placing the hold on the POSTER's
    # wallet with taken/self/blocked refusals and at most one live
    # engagement per job, the ungated one-time done stamp, atomic
    # completion paying the engaged engagements (disputed stay put),
    # atomic cancellation refunding engaged and disputed alike, the
    # either-party ungated dispute, moderated refund/release
    # resolution, and the 30-day auto-cancel clock.
    job1, job2, job3, job4 = mkuser(), mkuser(), mkuser(), mkuser()
    job5 = mkuser()
    for u in (job1, job2, job3, job4, job5):
        wallets[u] = wallet_of(u)
    FUNDED[job1] = 200_000
    FUNDED[job5] = 50_000
    fund(wallets[job1], FUNDED[job1], "rehearsal-fund-job1-01")
    fund(wallets[job5], FUNDED[job5], "rehearsal-fund-job5-01")

    # Refusals the create definer owns: no caller, KYC (never adult —
    # jobs are all-ages), and the AMD-JOB-01 bounds. Posting moves no
    # value, so create works without the settlement gate.
    rows = q("SELECT outcome FROM create_job"
             " ('Market Run', 'errand', 25000,"
             "  now() + interval '2 days')")
    r.check("job_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_job"
             " ('Market Run', 'errand', 25000,"
             "  now() + interval '2 days')", (), user=nk)
    r.check("job_create_kyc", rows[0][0] == "kyc_required", str(rows))
    for bad in ("", "x" * 121):
        rows = q("SELECT outcome FROM create_job"
                 " (%s, 'errand', 25000, now() + interval '2 days')",
                 (bad,), user=job1)
        r.check(f"job_create_bad_title_{len(bad)}",
                rows[0][0] == "invalid_title", str(rows))
    rows = q("SELECT outcome FROM create_job"
             " ('Market Run', 'gambling', 25000,"
             "  now() + interval '2 days')", (), user=job1)
    r.check("job_create_bad_category",
            rows[0][0] == "invalid_category", str(rows))
    for bad in (0, 5_000_001):
        rows = q("SELECT outcome FROM create_job"
                 " ('Market Run', 'errand', %s,"
                 "  now() + interval '2 days')", (bad,), user=job1)
        r.check(f"job_create_bad_pay_{bad}",
                rows[0][0] == "invalid_pay", str(rows))
    rows = q("SELECT outcome FROM create_job"
             " ('Market Run', 'errand', 25000, now() - interval '1 day')",
             (), user=job1)
    r.check("job_create_past_needed_by",
            rows[0][0] == "invalid_needed_by", str(rows))
    rows = q("SELECT outcome FROM create_job"
             " ('Market Run', 'errand', 25000,"
             "  now() + interval '91 days')", (), user=job1)
    r.check("job_create_far_needed_by",
            rows[0][0] == "invalid_needed_by", str(rows))
    # Jobs are all-ages: a KYC-verified minor posts fine — the
    # catalogue carries no adult gate for this vertical.
    rows = q("SELECT outcome FROM create_job"
             " ('Homework Help', 'tutoring', 1000,"
             "  now() + interval '10 days')", (), user=under)
    r.check("job_create_underage_ok", rows[0][0] == "created", str(rows))

    # Flow A: accept -> mark done -> complete. The hold parks on the
    # POSTER's wallet at acceptance; completion pays the worker.
    rows = q("SELECT outcome, job_id FROM create_job"
             " ('Market Run', 'errand', 25000,"
             "  now() + interval '2 days')", (), user=job1)
    r.check("job_created_a", rows[0][0] == "created", str(rows))
    job_a = str(rows[0][1])
    r.check("job_rls_open_visible",
            scalar("SELECT count(*) FROM job_listings"
                   " WHERE job_id = %s", (job_a,), user=job2) == 1)
    rows = q("SELECT outcome FROM accept_job(%s)", (job_a,), user=job2)
    r.check("job_accept_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM accept_job(%s)", (job_a,),
             user=nk, settlement="on")
    r.check("job_accept_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM accept_job(%s)", (str(uuid.uuid4()),),
             user=job2, settlement="on")
    r.check("job_accept_unknown", rows[0][0] == "unknown_job", str(rows))
    rows = q("SELECT outcome FROM accept_job(%s)", (job_a,),
             user=job1, settlement="on")
    r.check("job_accept_self", rows[0][0] == "self_accept", str(rows))
    q("INSERT INTO blocks (blocker, blocked) VALUES (%s, %s)",
      (job4, job1))
    rows = q("SELECT outcome FROM accept_job(%s)", (job_a,),
             user=job4, settlement="on")
    r.check("job_accept_blocked", rows[0][0] == "blocked", str(rows))
    q("DELETE FROM blocks WHERE blocker = %s AND blocked = %s",
      (job4, job1))
    rows = q("SELECT outcome, engagement_id FROM accept_job(%s)",
             (job_a,), user=job2, settlement="on")
    r.check("job_accepted_a2", rows[0][0] == "accepted", str(rows))
    eng_a2 = str(rows[0][1])
    rows = q("SELECT outcome FROM accept_job(%s)", (job_a,),
             user=job3, settlement="on")
    r.check("job_accept_taken", rows[0][0] == "job_taken", str(rows))
    r.check("job_a_hold_pending",
            scalar("SELECT h.state FROM wallet_holds h"
                   " JOIN job_engagements g ON g.hold_id = h.hold_id"
                   " WHERE g.engagement_id = %s", (eng_a2,)) == "pending")
    # A hold parks availability without a ledger entry — the poster's
    # balance only moves when _job_pay_held posts the paired entries.
    r.check("job_a_poster_balance_parked",
            balance(wallets[job1]) == 200_000,
            str(balance(wallets[job1])))
    # The done stamp: worker-only, once, ungated.
    rows = q("SELECT mark_job_done(%s)", (eng_a2,), user=job1)
    r.check("job_done_not_worker", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT mark_job_done(%s)", (eng_a2,), user=job2)
    r.check("job_marked_done_a2", rows[0][0] == "marked_done", str(rows))
    rows = q("SELECT mark_job_done(%s)", (eng_a2,), user=job2)
    r.check("job_done_twice",
            rows[0][0] == "already_marked_done", str(rows))
    rows = q("SELECT complete_job(%s)", (job_a,), user=job2)
    r.check("job_complete_not_poster", rows[0][0] == "forbidden",
            str(rows))
    rows = q("SELECT complete_job(%s)", (job_a,), user=job1)
    r.check("job_complete_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT complete_job(%s)", (job_a,),
             user=job1, settlement="on")
    r.check("job_completed_a", rows[0][0] == "completed", str(rows))
    r.check("job_a_balances",
            balance(wallets[job1]) == 175_000
            and balance(wallets[job2]) == 25_000,
            f"{balance(wallets[job1])} / {balance(wallets[job2])}")
    rows = q("SELECT complete_job(%s)", (job_a,),
             user=job1, settlement="on")
    r.check("job_complete_again", rows[0][0] == "illegal_state",
            str(rows))

    # Flow D: a worker-raised dispute — completion leaves it parked;
    # the moderated release pays the worker after the job has closed.
    rows = q("SELECT outcome, job_id FROM create_job"
             " ('Parcel Delivery', 'delivery', 40000,"
             "  now() + interval '5 days')", (), user=job1)
    r.check("job_created_d", rows[0][0] == "created", str(rows))
    job_d = str(rows[0][1])
    rows = q("SELECT outcome, engagement_id FROM accept_job(%s)",
             (job_d,), user=job3, settlement="on")
    r.check("job_accepted_d3", rows[0][0] == "accepted", str(rows))
    eng_d3 = str(rows[0][1])
    rows = q("SELECT dispute_job(%s)", (eng_d3,), user=job5)
    r.check("job_dispute_not_party", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT dispute_job(%s)", (eng_d3,), user=job3)
    r.check("job_disputed_d3", rows[0][0] == "disputed", str(rows))
    rows = q("SELECT complete_job(%s)", (job_d,),
             user=job1, settlement="on")
    r.check("job_completed_d", rows[0][0] == "completed", str(rows))
    r.check("job_d_disputed_survives",
            scalar("SELECT state FROM job_engagements"
                   " WHERE engagement_id = %s", (eng_d3,)) == "disputed")
    r.check("job_d_balances_parked",
            balance(wallets[job1]) == 175_000
            and balance(wallets[job3]) == 0,
            f"{balance(wallets[job1])} / {balance(wallets[job3])}")
    rows = q("SELECT resolve_job(%s, 'release')", (eng_d3,),
             user=job1, settlement="on")
    r.check("job_resolve_not_mod", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT resolve_job(%s, 'split')", (eng_d3,),
             user=mod1, moderator="on", settlement="on")
    r.check("job_resolve_bad_decision",
            rows[0][0] == "invalid_decision", str(rows))
    rows = q("SELECT resolve_job(%s, 'release')", (eng_d3,),
             user=mod1, moderator="on", settlement="on")
    r.check("job_resolved_release", rows[0][0] == "resolved", str(rows))
    r.check("job_d3_paid",
            scalar("SELECT state FROM job_engagements"
                   " WHERE engagement_id = %s", (eng_d3,)) == "paid")
    r.check("job_d_balances",
            balance(wallets[job1]) == 135_000
            and balance(wallets[job3]) == 40_000,
            f"{balance(wallets[job1])} / {balance(wallets[job3])}")

    # Flow E: the worker never stamps done — completion refuses
    # not_marked_done; the POSTER raises the dispute (either-party)
    # and the moderated refund makes the poster whole.
    rows = q("SELECT outcome, job_id FROM create_job"
             " ('Shelf Assembly', 'repairs', 10000,"
             "  now() + interval '5 days')", (), user=job1)
    r.check("job_created_e", rows[0][0] == "created", str(rows))
    job_e = str(rows[0][1])
    rows = q("SELECT outcome, engagement_id FROM accept_job(%s)",
             (job_e,), user=job4, settlement="on")
    r.check("job_accepted_e4", rows[0][0] == "accepted", str(rows))
    eng_e4 = str(rows[0][1])
    rows = q("SELECT complete_job(%s)", (job_e,),
             user=job1, settlement="on")
    r.check("job_complete_not_marked",
            rows[0][0] == "not_marked_done", str(rows))
    rows = q("SELECT dispute_job(%s)", (eng_e4,), user=job1)
    r.check("job_disputed_e_poster", rows[0][0] == "disputed", str(rows))
    rows = q("SELECT resolve_job(%s, 'refund')", (eng_e4,),
             user=mod1, moderator="on", settlement="on")
    r.check("job_resolved_refund", rows[0][0] == "resolved", str(rows))
    r.check("job_e4_refunded",
            scalar("SELECT state FROM job_engagements"
                   " WHERE engagement_id = %s", (eng_e4,)) == "refunded")
    r.check("job_e_balances",
            balance(wallets[job1]) == 135_000
            and balance(wallets[job4]) == 0,
            f"{balance(wallets[job1])} / {balance(wallets[job4])}")

    # Flow B: a cancellation refunds the live engagement atomically.
    rows = q("SELECT outcome, job_id FROM create_job"
             " ('Airport Pickup', 'delivery', 30000,"
             "  now() + interval '3 days')", (), user=job5)
    r.check("job_created_b", rows[0][0] == "created", str(rows))
    job_b = str(rows[0][1])
    rows = q("SELECT outcome, engagement_id FROM accept_job(%s)",
             (job_b,), user=job3, settlement="on")
    r.check("job_accepted_b3", rows[0][0] == "accepted", str(rows))
    eng_b3 = str(rows[0][1])
    rows = q("SELECT cancel_job(%s)", (job_b,), user=job3)
    r.check("job_cancel_not_poster", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_job(%s)", (job_b,), user=job5)
    r.check("job_cancel_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_job(%s)", (job_b,),
             user=job5, settlement="on")
    r.check("job_cancelled_b", rows[0][0] == "cancelled", str(rows))
    r.check("job_b3_refunded",
            scalar("SELECT state FROM job_engagements"
                   " WHERE engagement_id = %s", (eng_b3,)) == "refunded")
    r.check("job_b_balances",
            balance(wallets[job5]) == 50_000
            and balance(wallets[job3]) == 40_000,
            f"{balance(wallets[job5])} / {balance(wallets[job3])}")
    rows = q("SELECT outcome FROM accept_job(%s)", (job_b,),
             user=job4, settlement="on")
    r.check("job_accept_cancelled", rows[0][0] == "illegal_state",
            str(rows))
    rows = q("SELECT cancel_job(%s)", (job_b,),
             user=job5, settlement="on")
    r.check("job_cancel_twice", rows[0][0] == "illegal_state", str(rows))

    # Flow C: the auto-cancel clock — a job still open 30 days after
    # its needed-by cancels with a full refund; acceptance closes at
    # the needed-by; the expirer refuses to run without the gate.
    rows = q("SELECT outcome, job_id FROM create_job"
             " ('Garden Cleanup', 'cleaning', 20000,"
             "  now() + interval '1 day')", (), user=job1)
    r.check("job_created_c", rows[0][0] == "created", str(rows))
    job_c = str(rows[0][1])
    rows = q("SELECT outcome, engagement_id FROM accept_job(%s)",
             (job_c,), user=job4, settlement="on")
    r.check("job_accepted_c4", rows[0][0] == "accepted", str(rows))
    eng_c4 = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE job_listings"
                 " SET needed_by = now() - interval '31 days'"
                 " WHERE job_id = %s", (job_c,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM accept_job(%s)", (job_c,),
             user=job2, settlement="on")
    r.check("job_accept_c_expired",
            rows[0][0] == "listing_expired", str(rows))
    try:
        q("SELECT expire_stale_jobs()")
        r.check("job_expirer_raise", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the definer MUST raise
        r.check("job_expirer_raise", "AMD-JOB-06" in str(exc),
                str(exc)[:200])
    r.check("job_expire_c",
            scalar("SELECT expire_stale_jobs()", (),
                   settlement="on") == 1)
    r.check("job_c_cancelled",
            scalar("SELECT state FROM job_listings"
                   " WHERE job_id = %s", (job_c,)) == "cancelled")
    r.check("job_c4_refunded",
            scalar("SELECT state FROM job_engagements"
                   " WHERE engagement_id = %s", (eng_c4,)) == "refunded")
    r.check("job_c_balances",
            balance(wallets[job1]) == 135_000
            and balance(wallets[job4]) == 0,
            f"{balance(wallets[job1])} / {balance(wallets[job4])}")

    # The listing_expired refusal needs an UNTAKEN stale listing: an
    # open job nobody accepted, aged past its needed-by.
    rows = q("SELECT outcome, job_id FROM create_job"
             " ('Document Run', 'errand', 5000,"
             "  now() + interval '1 day')", (), user=job5)
    r.check("job_created_f", rows[0][0] == "created", str(rows))
    job_f = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE job_listings"
                 " SET needed_by = now() - interval '1 hour'"
                 " WHERE job_id = %s", (job_f,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM accept_job(%s)", (job_f,),
             user=job2, settlement="on")
    r.check("job_accept_f_expired",
            rows[0][0] == "listing_expired", str(rows))
    rows = q("SELECT cancel_job(%s)", (job_f,),
             user=job5, settlement="on")
    r.check("job_cancelled_f", rows[0][0] == "cancelled", str(rows))

    # AMD-JOB-01/03/06: append-only log, immutable terms, the one-time
    # stamp, the DSAR surface, reconciliation and the default-on
    # vertical.
    try:
        q("DELETE FROM job_log WHERE job_id = %s", (job_a,))
        r.check("job_log_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("job_log_guard", "AMD-JOB-06" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE job_listings SET title = 'x' WHERE job_id = %s",
          (job_a,))
        r.check("job_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("job_terms_immutable", "AMD-JOB-01" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE job_engagements SET done_at = now()"
          " WHERE engagement_id = %s", (eng_b3,))
        r.check("job_stamp_once", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("job_stamp_once", "AMD-JOB-03" in str(exc),
                str(exc)[:200])
    exp_job = scalar("SELECT dsar_export(%s)", (job1,), user=job1)
    r.check("job_dsar_export",
            exp_job is not None and "jobs" in exp_job
            and any(j["role"] == "poster"
                    and j["payMinor"] == 25000
                    and j["title"] == "Market Run"
                    and len(j["engagements"]) == 1
                    for j in exp_job["jobs"])
            and all(k in exp_job for k in (
                "estates", "savings", "lending", "insurance", "events",
                "onboardingApplications", "whatsapp")),
            str(exp_job)[:200])
    rec_job = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("job_reconciliation_keys",
            rec_job is not None
            and all(k in rec_job for k in (
                "openJobDisputes", "oldestJobDisputeSeconds",
                "stuckJobEngagements"))
            and rec_job["openJobDisputes"] == 0
            and rec_job["stuckJobEngagements"] == 0,
            str(rec_job)[:200])
    r.check("job_vertical_default_on",
            scalar("SELECT vertical_enabled('jobs')", (),
                   user=job5) is True)
    # created, accepted, marked_done, paid, completed.
    r.check("job_log_recorded",
            scalar("SELECT count(*) FROM job_log"
                   " WHERE job_id = %s", (job_a,)) == 5)
    r.check("job_final_zero_pending_holds",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)


    # ------------------------- phase 8p: bills and utilities --------------
    # AMD-BIL-01..06: member -> biller payment over a wallet hold — the
    # platform-managed biller directory with its own settlement wallets
    # (kind 'biller', owner NULL), the hold-at-pay purchase with the
    # machine-checked account reference, the deterministic settlement
    # sweep with its three failure modes and full refunds, the payer
    # cancellation, the moderated reversal, and the 24-hour
    # settlement-timeout clock.
    bill1, bill2, bill3 = mkuser(), mkuser(), mkuser()
    bill4 = mkuser()  # never gets a wallet
    for u in (bill1, bill2, bill3):
        wallets[u] = wallet_of(u)
    wallets[under] = wallet_of(under)
    FUNDED[bill1] = 500_000
    FUNDED[bill3] = 100_000
    FUNDED[under] = 30_000
    fund(wallets[bill1], FUNDED[bill1], "rehearsal-fund-bill1-01")
    fund(wallets[bill3], FUNDED[bill3], "rehearsal-fund-bill3-01")
    fund(wallets[under], FUNDED[under], "rehearsal-fund-under-01")

    # The seeded directory and its settlement accounts (AMD-BIL-01).
    r.check("bill_directory_seeded",
            scalar("SELECT count(*) FROM billers") == 6)
    r.check("bill_wallets_seeded",
            scalar("SELECT count(*) FROM wallets"
                   " WHERE kind = 'biller'") == 6)

    # Refusals the pay definer owns: no caller, no gate, KYC (never
    # adult — bills are all-ages), the directory, the format and the
    # bounds.
    rows = q("SELECT outcome FROM pay_bill('eko-power', '12345678901',"
             " 250000)")
    r.check("bill_pay_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM pay_bill('eko-power', '12345678901',"
             " 250000)", (), user=bill1)
    r.check("bill_pay_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM pay_bill('eko-power', '12345678901',"
             " 250000)", (), user=nk, settlement="on")
    r.check("bill_pay_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM pay_bill('no-such-biller', '123',"
             " 5000)", (), user=bill1, settlement="on")
    r.check("bill_pay_unknown_biller",
            rows[0][0] == "unknown_biller", str(rows))
    rows = q("SELECT outcome FROM pay_bill('eko-power', '123',"
             " 250000)", (), user=bill1, settlement="on")
    r.check("bill_pay_bad_ref",
            rows[0][0] == "invalid_account_ref", str(rows))
    rows = q("SELECT outcome FROM pay_bill('eko-power', '12345678901',"
             " 40000)", (), user=bill1, settlement="on")
    r.check("bill_pay_below_min",
            rows[0][0] == "invalid_amount", str(rows))
    rows = q("SELECT outcome FROM pay_bill('lagos-water', '12345678',"
             " 5000001)", (), user=bill1, settlement="on")
    r.check("bill_pay_above_max",
            rows[0][0] == "invalid_amount", str(rows))
    rows = q("SELECT outcome FROM pay_bill('eko-power', '12345678901',"
             " 250000)", (), user=bill4, settlement="on")
    r.check("bill_pay_wallet_unavailable",
            rows[0][0] == "wallet_unavailable", str(rows))
    rows = q("SELECT outcome FROM pay_bill('eko-power', '12345678901',"
             " 250000)", (), user=bill2, settlement="on")
    r.check("bill_pay_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))
    # Bills are all-ages: a KYC-verified minor pays fine — the
    # catalogue carries no adult gate for this vertical.
    rows = q("SELECT outcome, payment_id FROM pay_bill"
             " ('nairatel-data', '08031234567', 5000)",
             (), user=under, settlement="on")
    r.check("bill_pay_underage_ok", rows[0][0] == "pending", str(rows))
    under_pay = str(rows[0][1])
    rows = q("SELECT cancel_bill_payment(%s)", (under_pay,),
             user=under, settlement="on")
    r.check("bill_under_cancelled", rows[0][0] == "cancelled", str(rows))

    # Flow A: pay -> settle -> reverse. The hold parks on the PAYER's
    # wallet at pay time; the sweep settles with a receipt and a power
    # token; moderation reverses the exact amount back.
    rows = q("SELECT outcome, payment_id FROM pay_bill"
             " ('eko-power', '12345678901', 250000)",
             (), user=bill1, settlement="on")
    r.check("bill_created_a", rows[0][0] == "pending", str(rows))
    pay_a = str(rows[0][1])
    r.check("bill_hold_pending",
            scalar("SELECT h.state FROM wallet_holds h"
                   " JOIN bill_payments bp ON bp.hold_id = h.hold_id"
                   " WHERE bp.payment_id = %s", (pay_a,)) == "pending")
    r.check("bill_balance_parked",
            balance(wallets[bill1]) == 500_000,
            str(balance(wallets[bill1])))
    r.check("bill_log_created",
            scalar("SELECT count(*) FROM bill_log"
                   " WHERE payment_id = %s AND to_state = 'pending'",
                   (pay_a,)) == 1)
    try:
        q("SELECT settle_bill_payments()")
        r.check("bill_settle_raise", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the definer MUST raise
        r.check("bill_settle_raise", "AMD-BIL-03" in str(exc),
                str(exc)[:200])
    r.check("bill_settle_moved",
            scalar("SELECT settle_bill_payments()", (),
                   settlement="on") == 1)
    row_a = q("SELECT state, receipt_ref, receipt_token"
              " FROM bill_payments WHERE payment_id = %s", (pay_a,))[0]
    r.check("bill_a_settled", row_a[0] == "settled", str(row_a))
    r.check("bill_a_receipt",
            row_a[1] is not None and re.fullmatch(r"BIL-[0-9A-F]{12}",
                                                  row_a[1]) is not None,
            str(row_a[1]))
    r.check("bill_a_token",
            row_a[2] is not None
            and re.fullmatch(r"[0-9]{4}( [0-9]{4}){4}",
                             row_a[2]) is not None,
            str(row_a[2]))
    r.check("bill_a_balances",
            balance(wallets[bill1]) == 250_000
            and balance("00000000-0000-0000-0000-00000000b101")
                == 250_000,
            f"{balance(wallets[bill1])}")
    r.check("bill_settle_idempotent",
            scalar("SELECT settle_bill_payments()", (),
                   settlement="on") == 0)
    rows = q("SELECT reverse_bill_payment(%s)", (pay_a,),
             user=bill1, settlement="on")
    r.check("bill_reverse_not_mod", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT reverse_bill_payment(%s)", (pay_a,), user=mod1,
             moderator="on")
    r.check("bill_reverse_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT reverse_bill_payment(%s)", (pay_a,), user=mod1,
             moderator="on", settlement="on")
    r.check("bill_reversed", rows[0][0] == "reversed", str(rows))
    r.check("bill_a_balances_back",
            balance(wallets[bill1]) == 500_000
            and balance("00000000-0000-0000-0000-00000000b101") == 0,
            str(balance(wallets[bill1])))
    rows = q("SELECT reverse_bill_payment(%s)", (pay_a,), user=mod1,
             moderator="on", settlement="on")
    r.check("bill_reverse_twice", rows[0][0] == "illegal_state", str(rows))
    # pending, settled, reversed.
    r.check("bill_a_log",
            scalar("SELECT count(*) FROM bill_log"
                   " WHERE payment_id = %s", (pay_a,)) == 3)

    # Flow B: a cancellation voids the hold — nothing ever moved.
    rows = q("SELECT outcome, payment_id FROM pay_bill"
             " ('nairatel-data', '08031234567', 50000)",
             (), user=bill1, settlement="on")
    r.check("bill_created_b", rows[0][0] == "pending", str(rows))
    pay_b = str(rows[0][1])
    rows = q("SELECT cancel_bill_payment(%s)", (pay_b,),
             user=bill3, settlement="on")
    r.check("bill_cancel_not_payer", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_bill_payment(%s)", (pay_b,), user=bill1)
    r.check("bill_cancel_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_bill_payment(%s)", (pay_b,),
             user=bill1, settlement="on")
    r.check("bill_cancelled_b", rows[0][0] == "cancelled", str(rows))
    r.check("bill_b_refunded",
            balance(wallets[bill1]) == 500_000
            and scalar("SELECT h.state FROM wallet_holds h"
                       " JOIN bill_payments bp ON bp.hold_id = h.hold_id"
                       " WHERE bp.payment_id = %s", (pay_b,)) == "voided")
    rows = q("SELECT cancel_bill_payment(%s)", (pay_b,),
             user=bill1, settlement="on")
    r.check("bill_cancel_twice", rows[0][0] == "illegal_state", str(rows))

    # Flow C: the settle-time re-check — the account reference passes at
    # pay time but the biller rejects it at confirmation: a full refund.
    rows = q("SELECT outcome, payment_id FROM pay_bill"
             " ('lagos-water', '12345678', 100000)",
             (), user=bill3, settlement="on")
    r.check("bill_created_c", rows[0][0] == "pending", str(rows))
    pay_c = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE bill_payments SET account_ref = 'not-an-account'"
                 " WHERE payment_id = %s", (pay_c,))
    conn.execute("SET session_replication_role = DEFAULT")
    r.check("bill_sweep_c",
            scalar("SELECT settle_bill_payments()", (),
                   settlement="on") == 1)
    r.check("bill_c_failed",
            scalar("SELECT state || '/' || failure_reason"
                   " FROM bill_payments WHERE payment_id = %s",
                   (pay_c,)) == "failed/account_ref_rejected")
    r.check("bill_c_refunded", balance(wallets[bill3]) == 100_000,
            str(balance(wallets[bill3])))

    # Flow D: the biller goes dark between pay and settle — a full
    # refund, and the pay definer refuses the inactive biller too.
    rows = q("SELECT outcome, payment_id FROM pay_bill"
             " ('cellicom-data', '08031234567', 20000)",
             (), user=bill3, settlement="on")
    r.check("bill_created_d", rows[0][0] == "pending", str(rows))
    pay_d = str(rows[0][1])
    q("UPDATE billers SET active = false WHERE slug = 'cellicom-data'")
    rows = q("SELECT outcome FROM pay_bill"
             " ('cellicom-data', '08031234567', 20000)",
             (), user=bill3, settlement="on")
    r.check("bill_pay_inactive",
            rows[0][0] == "biller_inactive", str(rows))
    r.check("bill_sweep_d",
            scalar("SELECT settle_bill_payments()", (),
                   settlement="on") == 1)
    r.check("bill_d_failed",
            scalar("SELECT state || '/' || failure_reason"
                   " FROM bill_payments WHERE payment_id = %s",
                   (pay_d,)) == "failed/biller_inactive")
    r.check("bill_d_refunded", balance(wallets[bill3]) == 100_000,
            str(balance(wallets[bill3])))

    # Flow E: the 24-hour settlement timeout — a payment the sweep
    # cannot confirm inside a day fails with a full refund.
    rows = q("SELECT outcome, payment_id FROM pay_bill"
             " ('starview-tv', '1234567890', 200000)",
             (), user=bill1, settlement="on")
    r.check("bill_created_e", rows[0][0] == "pending", str(rows))
    pay_e = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE bill_payments"
                 " SET created_at = now() - interval '25 hours'"
                 " WHERE payment_id = %s", (pay_e,))
    conn.execute("SET session_replication_role = DEFAULT")
    rec_bill = scalar("SELECT wallet_reconciliation()", (),
                      user=mod1, moderator="on")
    r.check("bill_recon_stuck",
            rec_bill is not None
            and rec_bill["stuckBillPayments"] == 1
            and rec_bill["pendingBillPayments"] == 1,
            str(rec_bill)[:200])
    r.check("bill_sweep_e",
            scalar("SELECT settle_bill_payments()", (),
                   settlement="on") == 1)
    r.check("bill_e_failed",
            scalar("SELECT state || '/' || failure_reason"
                   " FROM bill_payments WHERE payment_id = %s",
                   (pay_e,)) == "failed/settlement_timeout")
    r.check("bill_e_refunded", balance(wallets[bill1]) == 500_000,
            str(balance(wallets[bill1])))

    # Flow F: a settled payment stays parked on the biller's settlement
    # wallet — the conservation check counts it like any other wallet.
    rows = q("SELECT outcome, payment_id FROM pay_bill"
             " ('ibadan-power', '12345678901', 100000)",
             (), user=bill1, settlement="on")
    r.check("bill_created_f", rows[0][0] == "pending", str(rows))
    pay_f = str(rows[0][1])
    r.check("bill_sweep_f",
            scalar("SELECT settle_bill_payments()", (),
                   settlement="on") == 1)
    r.check("bill_f_settled",
            scalar("SELECT state FROM bill_payments"
                   " WHERE payment_id = %s", (pay_f,)) == "settled")
    r.check("bill_f_parked",
            balance(wallets[bill1]) == 400_000
            and balance("00000000-0000-0000-0000-00000000b102")
                == 100_000,
            f"{balance(wallets[bill1])}")

    # AMD-BIL-01/02/06: append-only log and directory, immutable terms,
    # the transition table, the DSAR surface, reconciliation and the
    # default-on vertical.
    try:
        q("DELETE FROM bill_log WHERE payment_id = %s", (pay_a,))
        r.check("bill_log_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("bill_log_guard", "AMD-BIL-06" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE bill_payments SET account_ref = 'x'"
          " WHERE payment_id = %s", (pay_a,))
        r.check("bill_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("bill_terms_immutable", "AMD-BIL-02" in str(exc),
                str(exc)[:200])
    rows = q("SELECT outcome, payment_id FROM pay_bill"
             " ('eko-power', '12345678901', 50000)",
             (), user=bill1, settlement="on")
    r.check("bill_created_g", rows[0][0] == "pending", str(rows))
    pay_g = str(rows[0][1])
    try:
        q("UPDATE bill_payments SET state = 'reversed'"
          " WHERE payment_id = %s", (pay_g,))
        r.check("bill_transition_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("bill_transition_guard", "AMD-BIL-02" in str(exc),
                str(exc)[:200])
    rows = q("SELECT cancel_bill_payment(%s)", (pay_g,),
             user=bill1, settlement="on")
    r.check("bill_cancelled_g", rows[0][0] == "cancelled", str(rows))
    try:
        q("DELETE FROM billers WHERE slug = 'eko-power'")
        r.check("biller_append_only", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("biller_append_only", "AMD-BIL-01" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE billers SET slug = 'x' WHERE slug = 'eko-power'")
        r.check("biller_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("biller_terms_immutable", "AMD-BIL-01" in str(exc),
                str(exc)[:200])
    exp_bill = scalar("SELECT dsar_export(%s)", (bill1,), user=bill1)
    r.check("bill_dsar_export",
            exp_bill is not None and "utilities" in exp_bill
            and any(pay["billerSlug"] == "eko-power"
                    and pay["accountRef"] == "12345678901"
                    and pay["state"] == "reversed"
                    and pay["receiptRef"] is not None
                    for pay in exp_bill["utilities"])
            and all(k in exp_bill for k in (
                "estates", "savings", "lending", "insurance", "events",
                "jobs", "whatsapp")),
            str(exp_bill)[:200])
    rec_bill2 = scalar("SELECT wallet_reconciliation()", (),
                       user=mod1, moderator="on")
    r.check("bill_reconciliation_keys",
            rec_bill2 is not None
            and all(k in rec_bill2 for k in (
                "pendingBillPayments", "oldestPendingBillSeconds",
                "stuckBillPayments"))
            and rec_bill2["pendingBillPayments"] == 0
            and rec_bill2["stuckBillPayments"] == 0,
            str(rec_bill2)[:200])
    r.check("bill_vertical_default_on",
            scalar("SELECT vertical_enabled('utilities')", (),
                   user=bill3) is True)
    r.check("bill_final_zero_pending_holds",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)

    # ------------------------- phase 8q: investments -------------------
    # AMD-INV-01..06: member -> product subscription over a wallet hold
    # — the first default-OFF vertical: the platform-managed product
    # catalogue with its own settlement wallets (kind 'product', owner
    # NULL), the hold-at-subscribe purchase re-proving KYC, age and the
    # explicit opt-in, the two-queue deterministic settlement sweep
    # (confirmation then maturity) with its two failure modes and full
    # refunds, the pinned payout with no partial payouts, the investor
    # cancellation while held, the moderated paid-position reversal and
    # the 24-hour confirmation-timeout clock.
    inv1, inv2, inv3 = mkuser(), mkuser(), mkuser()
    inv4 = mkuser()  # never gets a wallet
    for u in (inv1, inv2, inv3):
        wallets[u] = wallet_of(u)
    FUNDED[inv1] = 3_000_000
    FUNDED[inv3] = 300_000
    fund(wallets[inv1], FUNDED[inv1], "rehearsal-fund-inv1-01")
    fund(wallets[inv3], FUNDED[inv3], "rehearsal-fund-inv3-01")

    # The seeded catalogue and its settlement accounts (AMD-INV-01).
    r.check("inv_directory_seeded",
            scalar("SELECT count(*) FROM investment_products") == 4)
    r.check("inv_wallets_seeded",
            scalar("SELECT count(*) FROM wallets"
                   " WHERE kind = 'product'") == 4)

    # Refusals the subscribe definer owns: no caller, no gate, KYC,
    # adult, and — the first default-OFF vertical — the explicit
    # opt-in, re-proved at use.
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('mmf-naira', 100000)")
    r.check("inv_sub_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('mmf-naira', 100000)", (), user=inv1)
    r.check("inv_sub_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('mmf-naira', 100000)", (), user=nk, settlement="on")
    r.check("inv_sub_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('mmf-naira', 100000)", (), user=under, settlement="on")
    r.check("inv_sub_adult", rows[0][0] == "adult_required", str(rows))
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('mmf-naira', 100000)", (), user=inv1, settlement="on")
    r.check("inv_sub_opt_in", rows[0][0] == "opt_in_required", str(rows))
    r.check("inv_vertical_default_off",
            scalar("SELECT vertical_enabled('investments')", (),
                   user=inv1) is False)
    # An underage member cannot even switch the vertical on.
    rows = q("SELECT set_user_verticals"
             " ('{\"investments\": true}'::jsonb, 'settings')", (),
             user=under)
    r.check("inv_opt_in_underage", rows[0][0] == "underage", str(rows))
    for u, tag in ((inv1, "inv1"), (inv2, "inv2"), (inv3, "inv3"),
                   (inv4, "inv4")):
        rows = q("SELECT set_user_verticals"
                 " ('{\"investments\": true}'::jsonb, 'settings')", (),
                 user=u)
        r.check(f"inv_opt_in_{tag}", rows[0][0] == "updated", str(rows))
    r.check("inv_vertical_on_after_opt_in",
            scalar("SELECT vertical_enabled('investments')", (),
                   user=inv1) is True)
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('no-such-product', 100000)", (), user=inv1,
             settlement="on")
    r.check("inv_sub_unknown_product",
            rows[0][0] == "unknown_product", str(rows))
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('mmf-naira', 50000)", (), user=inv1, settlement="on")
    r.check("inv_sub_below_min",
            rows[0][0] == "invalid_amount", str(rows))
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('agri-cycle', 5000001)", (), user=inv1, settlement="on")
    r.check("inv_sub_above_max",
            rows[0][0] == "invalid_amount", str(rows))
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('mmf-naira', 100000)", (), user=inv4, settlement="on")
    r.check("inv_sub_wallet_unavailable",
            rows[0][0] == "wallet_unavailable", str(rows))
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('mmf-naira', 100000)", (), user=inv2, settlement="on")
    r.check("inv_sub_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))

    # Flow A: subscribe -> settle -> active -> mature -> top-up -> paid
    # -> reverse. The hold parks on the INVESTOR's wallet at subscribe
    # time; the sweep pins the payout and the maturity date; the payout
    # waits for the product wallet to cover it — no partial payouts.
    rows = q("SELECT outcome, position_id FROM subscribe_investment"
             " ('mmf-naira', 500000)", (), user=inv1, settlement="on")
    r.check("inv_created_a", rows[0][0] == "held", str(rows))
    pos_a = str(rows[0][1])
    r.check("inv_hold_pending",
            scalar("SELECT h.state FROM wallet_holds h"
                   " JOIN investment_positions p ON p.hold_id = h.hold_id"
                   " WHERE p.position_id = %s", (pos_a,)) == "pending")
    r.check("inv_balance_parked",
            balance(wallets[inv1]) == 3_000_000,
            str(balance(wallets[inv1])))
    r.check("inv_log_created",
            scalar("SELECT count(*) FROM investment_log"
                   " WHERE position_id = %s AND to_state = 'held'",
                   (pos_a,)) == 1)
    try:
        q("SELECT settle_investments()")
        r.check("inv_settle_raise", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the definer MUST raise
        r.check("inv_settle_raise", "AMD-INV-04" in str(exc),
                str(exc)[:200])
    r.check("inv_settle_moved",
            scalar("SELECT settle_investments()", (),
                   settlement="on") == 1)
    row_a = q("SELECT state, payout_minor,"
              " maturity_at::date - active_at::date"
              " FROM investment_positions WHERE position_id = %s",
              (pos_a,))[0]
    r.check("inv_a_active", row_a[0] == "active", str(row_a))
    r.check("inv_a_payout_pinned", row_a[1] == 522_500, str(row_a[1]))
    r.check("inv_a_term", row_a[2] == 90, str(row_a[2]))
    r.check("inv_a_balances",
            balance(wallets[inv1]) == 2_500_000
            and balance("00000000-0000-0000-0000-00000000c101")
                == 500_000,
            f"{balance(wallets[inv1])}")
    r.check("inv_settle_idempotent",
            scalar("SELECT settle_investments()", (),
                   settlement="on") == 0)
    # Maturity with a short product wallet: the position STAYS ACTIVE.
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE investment_positions"
                 " SET maturity_at = now() - interval '1 day'"
                 " WHERE position_id = %s", (pos_a,))
    conn.execute("SET session_replication_role = DEFAULT")
    rec_inv = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("inv_recon_matured_unpaid",
            rec_inv is not None
            and rec_inv["maturedUnpaidPositions"] == 1
            and rec_inv["oldestMaturedUnpaidSeconds"] > 0,
            str(rec_inv)[:200])
    r.check("inv_sweep_short_pays_nothing",
            scalar("SELECT settle_investments()", (),
                   settlement="on") == 0)
    r.check("inv_a_still_active",
            scalar("SELECT state FROM investment_positions"
                   " WHERE position_id = %s", (pos_a,)) == "active")
    FUNDED["product-c101"] = 100_000
    fund("00000000-0000-0000-0000-00000000c101", 100_000,
         "rehearsal-topup-c101-01")
    r.check("inv_sweep_pays",
            scalar("SELECT settle_investments()", (),
                   settlement="on") == 1)
    row_a = q("SELECT state, receipt_ref FROM investment_positions"
              " WHERE position_id = %s", (pos_a,))[0]
    r.check("inv_a_paid", row_a[0] == "paid", str(row_a))
    r.check("inv_a_receipt",
            row_a[1] is not None and re.fullmatch(r"INV-[0-9A-F]{12}",
                                                  row_a[1]) is not None,
            str(row_a[1]))
    r.check("inv_a_balances_paid",
            balance(wallets[inv1]) == 3_022_500
            and balance("00000000-0000-0000-0000-00000000c101")
                == 77_500,
            f"{balance(wallets[inv1])}")
    rows = q("SELECT reverse_investment(%s)", (pos_a,),
             user=inv1, settlement="on")
    r.check("inv_reverse_not_mod", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT reverse_investment(%s)", (pos_a,), user=mod1,
             moderator="on")
    r.check("inv_reverse_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT reverse_investment(%s)", (pos_a,), user=mod1,
             moderator="on", settlement="on")
    r.check("inv_reversed", rows[0][0] == "reversed", str(rows))
    r.check("inv_a_balances_back",
            balance(wallets[inv1]) == 2_500_000
            and balance("00000000-0000-0000-0000-00000000c101")
                == 600_000,
            f"{balance(wallets[inv1])}")
    rows = q("SELECT reverse_investment(%s)", (pos_a,), user=mod1,
             moderator="on", settlement="on")
    r.check("inv_reverse_twice", rows[0][0] == "illegal_state", str(rows))
    # held, active, paid, reversed.
    r.check("inv_a_log",
            scalar("SELECT count(*) FROM investment_log"
                   " WHERE position_id = %s", (pos_a,)) == 4)

    # Flow B: a cancellation voids the hold — nothing ever moved.
    rows = q("SELECT outcome, position_id FROM subscribe_investment"
             " ('agri-cycle', 250000)", (), user=inv1, settlement="on")
    r.check("inv_created_b", rows[0][0] == "held", str(rows))
    pos_b = str(rows[0][1])
    rows = q("SELECT cancel_investment(%s)", (pos_b,),
             user=inv3, settlement="on")
    r.check("inv_cancel_not_investor",
            rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_investment(%s)", (pos_b,), user=inv1)
    r.check("inv_cancel_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT cancel_investment(%s)", (pos_b,),
             user=inv1, settlement="on")
    r.check("inv_cancelled_b", rows[0][0] == "cancelled", str(rows))
    r.check("inv_b_refunded",
            balance(wallets[inv1]) == 2_500_000
            and scalar("SELECT h.state FROM wallet_holds h"
                       " JOIN investment_positions p"
                       "   ON p.hold_id = h.hold_id"
                       " WHERE p.position_id = %s", (pos_b,)) == "voided")
    rows = q("SELECT cancel_investment(%s)", (pos_b,),
             user=inv1, settlement="on")
    r.check("inv_cancel_twice", rows[0][0] == "illegal_state", str(rows))
    # No early exit: an active position is locked to maturity.
    r.check("inv_cancel_active_illegal",
            scalar("SELECT cancel_investment(%s)", (pos_a,),
                   user=inv1, settlement="on") == "illegal_state")

    # Flow C: the product goes dark between subscribe and settle — a
    # full refund, and the subscribe definer refuses the inactive
    # product too.
    rows = q("SELECT outcome, position_id FROM subscribe_investment"
             " ('treasury-note', 500000)", (), user=inv1,
             settlement="on")
    r.check("inv_created_c", rows[0][0] == "held", str(rows))
    pos_c = str(rows[0][1])
    q("UPDATE investment_products SET active = false"
      " WHERE slug = 'treasury-note'")
    rows = q("SELECT outcome FROM subscribe_investment"
             " ('treasury-note', 500000)", (), user=inv1,
             settlement="on")
    r.check("inv_sub_inactive",
            rows[0][0] == "product_inactive", str(rows))
    r.check("inv_sweep_c",
            scalar("SELECT settle_investments()", (),
                   settlement="on") == 1)
    r.check("inv_c_failed",
            scalar("SELECT state || '/' || failure_reason"
                   " FROM investment_positions WHERE position_id = %s",
                   (pos_c,)) == "failed/product_inactive")
    r.check("inv_c_refunded", balance(wallets[inv1]) == 2_500_000,
            str(balance(wallets[inv1])))

    # Flow D: the 24-hour confirmation timeout — a position the sweep
    # cannot confirm inside a day fails with a full refund.
    rows = q("SELECT outcome, position_id FROM subscribe_investment"
             " ('mmf-naira', 100000)", (), user=inv3, settlement="on")
    r.check("inv_created_d", rows[0][0] == "held", str(rows))
    pos_d = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE investment_positions"
                 " SET created_at = now() - interval '25 hours'"
                 " WHERE position_id = %s", (pos_d,))
    conn.execute("SET session_replication_role = DEFAULT")
    rec_inv2 = scalar("SELECT wallet_reconciliation()", (),
                      user=mod1, moderator="on")
    r.check("inv_recon_stuck",
            rec_inv2 is not None
            and rec_inv2["stuckInvestments"] == 1
            and rec_inv2["pendingInvestments"] == 1,
            str(rec_inv2)[:200])
    r.check("inv_sweep_d",
            scalar("SELECT settle_investments()", (),
                   settlement="on") == 1)
    r.check("inv_d_failed",
            scalar("SELECT state || '/' || failure_reason"
                   " FROM investment_positions WHERE position_id = %s",
                   (pos_d,)) == "failed/confirmation_timeout")
    r.check("inv_d_refunded", balance(wallets[inv3]) == 300_000,
            str(balance(wallets[inv3])))

    # AMD-INV-01/02/06: append-only log and catalogue, immutable terms,
    # the transition table, the DSAR surface, reconciliation and the
    # default-OFF vertical.
    try:
        q("DELETE FROM investment_log WHERE position_id = %s", (pos_a,))
        r.check("inv_log_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("inv_log_guard", "AMD-INV-06" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE investment_positions SET amount_minor = 1"
          " WHERE position_id = %s", (pos_a,))
        r.check("inv_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("inv_terms_immutable", "AMD-INV-02" in str(exc),
                str(exc)[:200])
    rows = q("SELECT outcome, position_id FROM subscribe_investment"
             " ('mmf-naira', 100000)", (), user=inv1, settlement="on")
    r.check("inv_created_e", rows[0][0] == "held", str(rows))
    pos_e = str(rows[0][1])
    try:
        q("UPDATE investment_positions SET state = 'paid'"
          " WHERE position_id = %s", (pos_e,))
        r.check("inv_transition_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("inv_transition_guard", "AMD-INV-02" in str(exc),
                str(exc)[:200])
    rows = q("SELECT cancel_investment(%s)", (pos_e,),
             user=inv1, settlement="on")
    r.check("inv_cancelled_e", rows[0][0] == "cancelled", str(rows))
    try:
        q("DELETE FROM investment_products WHERE slug = 'mmf-naira'")
        r.check("inv_product_append_only", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("inv_product_append_only", "AMD-INV-01" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE investment_products SET slug = 'x'"
          " WHERE slug = 'mmf-naira'")
        r.check("inv_product_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("inv_product_terms_immutable", "AMD-INV-01" in str(exc),
                str(exc)[:200])
    exp_inv = scalar("SELECT dsar_export(%s)", (inv1,), user=inv1)
    r.check("inv_dsar_export",
            exp_inv is not None and "investments" in exp_inv
            and any(p["productSlug"] == "mmf-naira"
                    and p["state"] == "reversed"
                    and p["payoutMinor"] == 522_500
                    and p["receiptRef"] is not None
                    for p in exp_inv["investments"])
            and all(k in exp_inv for k in (
                "estates", "savings", "lending", "insurance", "events",
                "jobs", "utilities", "whatsapp")),
            str(exp_inv)[:200])
    rec_inv3 = scalar("SELECT wallet_reconciliation()", (),
                      user=mod1, moderator="on")
    r.check("inv_reconciliation_keys",
            rec_inv3 is not None
            and all(k in rec_inv3 for k in (
                "pendingInvestments", "oldestPendingInvestmentSeconds",
                "stuckInvestments", "maturedUnpaidPositions",
                "oldestMaturedUnpaidSeconds"))
            and rec_inv3["pendingInvestments"] == 0
            and rec_inv3["stuckInvestments"] == 0
            and rec_inv3["maturedUnpaidPositions"] == 0,
            str(rec_inv3)[:200])
    r.check("inv_vertical_still_off_for_others",
            scalar("SELECT vertical_enabled('investments')", (),
                   user=bill3) is False)
    r.check("inv_final_zero_pending_holds",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)

    # ------------------------- phase 8r: education ----------------------
    # AMD-EDU-01..06: member-to-member courses paid by milestone — the
    # enrollment IS the escrow (an even split, the last milestone
    # absorbing the remainder), the tutor start stops the 168 h ghosting
    # clock, the learner confirmations delegate to the escrow release,
    # moderation inherits the AMD-ESC-01 four-eyes gate with the
    # enrollment resolved identically on the direct and the approved
    # paths, and the clocks refund a ghosted seat and escalate stalled
    # delivery. All-ages like events: KYC-gated, default-ON.
    edu1 = mkuser()  # the tutor
    edu2, edu3, edu5, edu6 = mkuser(), mkuser(), mkuser(), mkuser()
    edu4 = mkuser()  # never gets a wallet
    for u in (edu1, edu2, edu3, edu5):
        wallets[u] = wallet_of(u)
    # `under` already holds a wallet from the lending phase.
    wallets[under] = str(scalar("SELECT wallet_id FROM wallets"
                                " WHERE owner = %s AND kind = 'user'",
                                (under,)))
    FUNDED[edu2] = 3_000_000
    FUNDED[edu3] = 300_000
    FUNDED[edu5] = 500_000
    fund(wallets[edu2], FUNDED[edu2], "rehearsal-fund-edu2-01")
    fund(wallets[edu3], FUNDED[edu3], "rehearsal-fund-edu3-01")
    fund(wallets[edu5], FUNDED[edu5], "rehearsal-fund-edu5-01")

    # AMD-EDU-01: the create refusal battery — every bound is the
    # definer's, and education is all-ages (no adult gate anywhere).
    rows = q("SELECT outcome FROM create_course"
             " ('WAEC Maths', 'exam_prep', 400000, 3::smallint, 2)")
    r.check("edu_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_course"
             " ('WAEC Maths', 'exam_prep', 400000, 3::smallint, 2)",
             (), user=nk)
    r.check("edu_create_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM create_course"
             " ('', 'exam_prep', 400000, 3::smallint, 2)", (), user=edu1)
    r.check("edu_create_bad_title", rows[0][0] == "invalid_title",
            str(rows))
    rows = q("SELECT outcome FROM create_course"
             " ('X', 'rocket_science', 400000, 3::smallint, 2)",
             (), user=edu1)
    r.check("edu_create_bad_category", rows[0][0] == "invalid_category",
            str(rows))
    rows = q("SELECT outcome FROM create_course"
             " ('X', 'exam_prep', 5000001, 3::smallint, 2)", (), user=edu1)
    r.check("edu_create_bad_price", rows[0][0] == "invalid_price",
            str(rows))
    rows = q("SELECT outcome FROM create_course"
             " ('X', 'exam_prep', 400000, 13::smallint, 2)", (), user=edu1)
    r.check("edu_create_bad_milestones",
            rows[0][0] == "invalid_milestones", str(rows))
    rows = q("SELECT outcome FROM create_course"
             " ('X', 'exam_prep', 400000, 3::smallint, 501)", (), user=edu1)
    r.check("edu_create_bad_capacity", rows[0][0] == "invalid_capacity",
            str(rows))
    # All-ages: an underage verified member lists and gets paid.
    rows = q("SELECT outcome, course_id FROM create_course"
             " ('Chess for beginners', 'other', 50000, 1::smallint, 5)",
             (), user=under)
    r.check("edu_create_underage_ok", rows[0][0] == "created", str(rows))
    crs_u = str(rows[0][1])
    r.check("edu_vertical_default_on",
            scalar("SELECT vertical_enabled('education')", (),
                   user=edu2) is True)
    r.check("edu_vertical_all_ages",
            scalar("SELECT vertical_enabled('education')", (),
                   user=under) is True)
    under_before = balance(wallets[under])
    rows = q("SELECT outcome, enrollment_id FROM enroll_course(%s)",
             (crs_u,), user=edu3, settlement="on")
    r.check("edu_under_course_enrolled", rows[0][0] == "enrolled",
            str(rows))
    enr_u = str(rows[0][1])
    out = scalar("SELECT start_enrollment(%s)", (enr_u,), user=under)
    r.check("edu_under_course_started", out == "started", out)
    out = scalar("SELECT confirm_enrollment_milestone(%s, 1::smallint)",
                 (enr_u,), user=edu3, settlement="on")
    r.check("edu_under_course_completed", out == "completed", out)
    r.check("edu_under_paid_in_full",
            balance(wallets[under]) == under_before + 50_000,
            str(balance(wallets[under])))

    # Course A: 400k over 3 milestones, 2 seats.
    rows = q("SELECT outcome, course_id FROM create_course"
             " ('WAEC Maths — algebra intensive', 'exam_prep', 400000,"
             " 3::smallint, 2)", (), user=edu1)
    r.check("edu_course_a_created", rows[0][0] == "created", str(rows))
    crs_a = str(rows[0][1])

    # The enroll refusal battery (AMD-EDU-02): gate, KYC, the course,
    # self, the tutor's re-proved standing, the block, the duplicate,
    # insufficient funds, the seats.
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu2)
    r.check("edu_enroll_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=nk,
             settlement="on")
    r.check("edu_enroll_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM enroll_course(%s)",
             (str(uuid.uuid4()),), user=edu2, settlement="on")
    r.check("edu_enroll_unknown", rows[0][0] == "unknown_course", str(rows))
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu1,
             settlement="on")
    r.check("edu_enroll_self", rows[0][0] == "self_enrollment", str(rows))
    q("INSERT INTO blocks (blocker, blocked) VALUES (%s, %s)",
      (edu6, edu1))
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu6,
             settlement="on")
    r.check("edu_enroll_blocked", rows[0][0] == "blocked", str(rows))
    q("DELETE FROM blocks WHERE blocker = %s AND blocked = %s",
      (edu6, edu1))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE users SET kyc_state = 'pending'"
                 " WHERE user_id = %s", (edu1,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu2,
             settlement="on")
    r.check("edu_enroll_tutor_kyc_reproved",
            rows[0][0] == "kyc_required", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE users SET kyc_state = 'verified'"
                 " WHERE user_id = %s", (edu1,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome, enrollment_id FROM enroll_course(%s)",
             (crs_a,), user=edu2, settlement="on")
    r.check("edu_enrolled_a", rows[0][0] == "enrolled", str(rows))
    enr_a = str(rows[0][1])
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu2,
             settlement="on")
    r.check("edu_enroll_duplicate", rows[0][0] == "duplicate_enrollment",
            str(rows))
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu3,
             settlement="on")
    r.check("edu_enroll_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu4,
             settlement="on")
    r.check("edu_enroll_wallet_unavailable",
            rows[0][0] == "wallet_unavailable", str(rows))
    rows = q("SELECT outcome, enrollment_id FROM enroll_course(%s)",
             (crs_a,), user=edu5, settlement="on")
    r.check("edu_enrolled_a2", rows[0][0] == "enrolled", str(rows))
    enr_a2 = str(rows[0][1])
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu6,
             settlement="on")
    r.check("edu_enroll_sold_out", rows[0][0] == "sold_out", str(rows))
    # The composition: one escrow, an even split with the last milestone
    # absorbing the remainder, the seat taken atomically.
    r.check("edu_enrollment_is_the_escrow",
            scalar("SELECT n.state FROM edu_enrollments n"
                   " WHERE n.enrollment_id = %s", (enr_a,)) == "accepted"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN edu_enrollments n ON n.escrow_id = e.escrow_id"
                       " WHERE n.enrollment_id = %s", (enr_a,)) == "active")
    r.check("edu_even_split",
            scalar("SELECT array_agg(amount_minor ORDER BY seq)"
                   " FROM escrow_milestones m"
                   " JOIN edu_enrollments n ON n.escrow_id = m.escrow_id"
                   " WHERE n.enrollment_id = %s", (enr_a,))
            == [133_333, 133_333, 133_334])
    r.check("edu_enroll_parked_not_spent",
            balance(wallets[edu2]) == 3_000_000,
            str(balance(wallets[edu2])))

    # Closing a course stops selling seats but never strands a live
    # enrollment (AMD-EDU-01).
    out = scalar("SELECT close_course(%s)", (crs_a,), user=edu2)
    r.check("edu_close_tutor_only", out == "forbidden", out)
    out = scalar("SELECT close_course(%s)", (crs_a,), user=edu1)
    r.check("edu_closed_a", out == "closed", out)
    rows = q("SELECT outcome FROM enroll_course(%s)", (crs_a,), user=edu6,
             settlement="on")
    r.check("edu_enroll_closed", rows[0][0] == "illegal_state", str(rows))
    out = scalar("SELECT close_course(%s)", (crs_a,), user=edu1)
    r.check("edu_close_twice", out == "illegal_state", out)

    # Flow A: the cadence — start (tutor only, stops the ghost clock),
    # confirm one milestone at a time (learner only); the last release
    # completes escrow and enrollment together.
    out = scalar("SELECT confirm_enrollment_milestone(%s, 1::smallint)",
                 (enr_a,), user=edu2, settlement="on")
    r.check("edu_confirm_before_start", out == "illegal_state", out)
    out = scalar("SELECT start_enrollment(%s)", (enr_a,), user=edu2)
    r.check("edu_start_tutor_only", out == "forbidden", out)
    out = scalar("SELECT start_enrollment(%s)", (enr_a,), user=edu1)
    r.check("edu_started_a", out == "started", out)
    out = scalar("SELECT start_enrollment(%s)", (enr_a,), user=edu1)
    r.check("edu_start_twice", out == "illegal_state", out)
    out = scalar("SELECT confirm_enrollment_milestone(%s, 1::smallint)",
                 (enr_a,), user=edu1, settlement="on")
    r.check("edu_confirm_learner_only", out == "forbidden", out)
    out = scalar("SELECT confirm_enrollment_milestone(%s, 1::smallint)",
                 (enr_a,), user=edu2)
    r.check("edu_confirm_no_gate", out == "forbidden", out)
    out = scalar("SELECT confirm_enrollment_milestone(%s, 1::smallint)",
                 (enr_a,), user=edu2, settlement="on")
    r.check("edu_milestone_one", out == "confirmed", out)
    out = scalar("SELECT confirm_enrollment_milestone(%s, 2::smallint)",
                 (enr_a,), user=edu2, settlement="on")
    r.check("edu_milestone_two", out == "confirmed", out)
    out = scalar("SELECT confirm_enrollment_milestone(%s, 3::smallint)",
                 (enr_a,), user=edu2, settlement="on")
    r.check("edu_last_milestone_completes", out == "completed", out)
    r.check("edu_a_completion",
            scalar("SELECT state FROM edu_enrollments"
                   " WHERE enrollment_id = %s", (enr_a,)) == "completed"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN edu_enrollments n ON n.escrow_id = e.escrow_id"
                       " WHERE n.enrollment_id = %s", (enr_a,)) == "completed"
            and scalar("SELECT count(*) FROM edu_log"
                       " WHERE enrollment_id = %s"
                       " AND to_state = 'milestone_confirmed'",
                       (enr_a,)) == 2)
    # The second seat completes too — closing the course stranded nothing.
    out = scalar("SELECT start_enrollment(%s)", (enr_a2,), user=edu1)
    r.check("edu_started_a2", out == "started", out)
    for seq in (1, 2, 3):
        out = scalar("SELECT confirm_enrollment_milestone"
                     "(%s, %s::smallint)", (enr_a2, seq), user=edu5,
                     settlement="on")
    r.check("edu_a2_completed", out == "completed", out)
    r.check("edu_a_balances",
            balance(wallets[edu1]) == 800_000
            and balance(wallets[edu2]) == 2_600_000
            and balance(wallets[edu5]) == 100_000,
            f"{balance(wallets[edu1])}")

    # Flow B: dispute mid-delivery; a moderated refund returns the
    # remaining milestone and cancels the enrollment (below the
    # four-eyes threshold — resolves directly).
    rows = q("SELECT outcome, course_id FROM create_course"
             " ('Portrait photography', 'short_course', 600000,"
             " 2::smallint, 10)", (), user=edu1)
    crs_b = str(rows[0][1])
    rows = q("SELECT outcome, enrollment_id FROM enroll_course(%s)",
             (crs_b,), user=edu2, settlement="on")
    r.check("edu_enrolled_b", rows[0][0] == "enrolled", str(rows))
    enr_b = str(rows[0][1])
    out = scalar("SELECT start_enrollment(%s)", (enr_b,), user=edu1)
    r.check("edu_started_b", out == "started", out)
    out = scalar("SELECT confirm_enrollment_milestone(%s, 1::smallint)",
                 (enr_b,), user=edu2, settlement="on")
    r.check("edu_b_milestone_one", out == "confirmed", out)
    out = scalar("SELECT dispute_enrollment(%s)", (enr_b,), user=edu1)
    r.check("edu_b_disputed_by_tutor", out == "disputed", out)
    out = scalar("SELECT resolve_enrollment(%s, 'refund')", (enr_b,),
                 user=edu1, settlement="on")
    r.check("edu_resolve_moderator_only", out == "forbidden", out)
    out = scalar("SELECT resolve_enrollment(%s, 'refund')", (enr_b,),
                 user=mod1, moderator="on")
    r.check("edu_resolve_no_gate", out == "forbidden", out)
    out = scalar("SELECT resolve_enrollment(%s, 'redo')", (enr_b,),
                 user=mod1, moderator="on", settlement="on")
    r.check("edu_resolve_bad_decision", out == "invalid_decision", out)
    out = scalar("SELECT resolve_enrollment(%s, 'refund')", (enr_b,),
                 user=mod1, moderator="on", settlement="on")
    r.check("edu_b_refund_resolved", out == "resolved", out)
    r.check("edu_b_refund_conservation",
            scalar("SELECT state FROM edu_enrollments"
                   " WHERE enrollment_id = %s", (enr_b,)) == "cancelled"
            and balance(wallets[edu2]) == 2_300_000
            and balance(wallets[edu1]) == 1_100_000,
            f"{balance(wallets[edu2])}")
    out = scalar("SELECT resolve_enrollment(%s, 'refund')", (enr_b,),
                 user=mod1, moderator="on", settlement="on")
    r.check("edu_resolve_twice", out == "illegal_state", out)

    # Flow C: above the four-eyes floor — the release request is
    # recorded, no value moves, the enrollment stays disputed; the
    # second moderator's approval resolves the enrollment identically.
    rows = q("SELECT outcome, course_id FROM create_course"
             " ('PMP certificate prep', 'professional', 1500000,"
             " 1::smallint, 10)", (), user=edu1)
    crs_c = str(rows[0][1])
    rows = q("SELECT outcome, enrollment_id FROM enroll_course(%s)",
             (crs_c,), user=edu2, settlement="on")
    r.check("edu_enrolled_c", rows[0][0] == "enrolled", str(rows))
    enr_c = str(rows[0][1])
    out = scalar("SELECT dispute_enrollment(%s)", (enr_c,), user=edu2)
    r.check("edu_c_disputed", out == "disputed", out)
    edu1_mid = balance(wallets[edu1])
    out = scalar("SELECT resolve_enrollment(%s, 'release')", (enr_c,),
                 user=mod1, moderator="on", settlement="on")
    r.check("edu_c_four_eyes_gate", out == "approval_required", out)
    r.check("edu_c_no_value_on_gate",
            balance(wallets[edu1]) == edu1_mid
            and scalar("SELECT state FROM edu_enrollments"
                       " WHERE enrollment_id = %s", (enr_c,)) == "disputed")
    appr_edu = scalar("SELECT a.approval_id FROM escrow_resolve_approvals a"
                      " JOIN edu_enrollments n ON n.escrow_id = a.escrow_id"
                      " WHERE n.enrollment_id = %s AND a.state = 'pending'",
                      (enr_c,))
    r.check("edu_c_approval_recorded", appr_edu is not None)
    out = scalar("SELECT approve_escrow_resolution(%s)", (appr_edu,),
                 user=mod2, moderator="on", settlement="on")
    r.check("edu_c_second_pair_resolves", out == "resolved", out)
    r.check("edu_c_enrollment_propagated",
            scalar("SELECT state FROM edu_enrollments"
                   " WHERE enrollment_id = %s", (enr_c,)) == "completed"
            and scalar("SELECT completed_at IS NOT NULL"
                       " FROM edu_enrollments"
                       " WHERE enrollment_id = %s", (enr_c,)) is True
            and balance(wallets[edu1]) == edu1_mid + 1_500_000)

    # Flow D: the ghosting clock — an accepted enrollment the tutor
    # never starts auto-refunds at 168 h. Aging bypasses the row
    # guards via the replica role.
    rows = q("SELECT outcome, course_id FROM create_course"
             " ('Yoruba conversation', 'language', 100000, 1::smallint,"
             " 1)", (), user=edu1)
    crs_d = str(rows[0][1])
    rows = q("SELECT outcome, enrollment_id FROM enroll_course(%s)",
             (crs_d,), user=edu2, settlement="on")
    enr_d = str(rows[0][1])
    edu2_before_d = balance(wallets[edu2])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE edu_enrollments"
                 "   SET created_at = now() - interval '169 hours'"
                 " WHERE enrollment_id = %s", (enr_d,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_enrollments()", (), settlement="on")
    r.check("edu_ghost_enrollment_expired", n == 1, str(n))
    r.check("edu_ghost_refund_walks_legal_path",
            scalar("SELECT state FROM edu_enrollments"
                   " WHERE enrollment_id = %s", (enr_d,)) == "cancelled"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN edu_enrollments n ON n.escrow_id = e.escrow_id"
                       " WHERE n.enrollment_id = %s", (enr_d,)) == "refunded"
            and balance(wallets[edu2]) == edu2_before_d)

    # Flow E: stalled delivery escalates — an in_progress enrollment
    # with no completion for 30 days moves to disputed, surfaces in
    # reconciliation, and moderation refunds.
    rows = q("SELECT outcome, course_id FROM create_course"
             " ('French for travellers', 'language', 100000,"
             " 1::smallint, 10)", (), user=edu1)
    crs_e = str(rows[0][1])
    rows = q("SELECT outcome, enrollment_id FROM enroll_course(%s)",
             (crs_e,), user=edu2, settlement="on")
    enr_e = str(rows[0][1])
    out = scalar("SELECT start_enrollment(%s)", (enr_e,), user=edu1)
    r.check("edu_e_started", out == "started", out)
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE edu_enrollments"
                 "   SET started_at = now() - interval '31 days'"
                 " WHERE enrollment_id = %s", (enr_e,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_enrollments()", (), settlement="on")
    r.check("edu_stale_work_escalates", n == 1, str(n))
    r.check("edu_e_disputed_by_clock",
            scalar("SELECT state FROM edu_enrollments"
                   " WHERE enrollment_id = %s", (enr_e,)) == "disputed")
    rec_edu = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("edu_recon_open_dispute",
            rec_edu is not None
            and rec_edu["openEducationDisputes"] == 1
            and rec_edu["oldestEducationDisputeSeconds"] >= 0,
            str(rec_edu)[:200])
    out = scalar("SELECT resolve_enrollment(%s, 'refund')", (enr_e,),
                 user=mod1, moderator="on", settlement="on")
    r.check("edu_e_refunded", out == "resolved", out)
    r.check("edu_final_balances",
            balance(wallets[edu2]) == 800_000
            and balance(wallets[edu1]) == 2_600_000
            and balance(wallets[edu3]) == 250_000,
            f"{balance(wallets[edu2])}")

    # The expirer refuses to run with the settlement rail off (value
    # moves on the refund path); the guards hold.
    try:
        scalar("SELECT expire_stale_enrollments()")
        r.check("edu_expire_requires_settlement", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the expirer MUST raise
        r.check("edu_expire_requires_settlement",
                "AMD-EDU-05" in str(exc), str(exc)[:200])
    try:
        q("DELETE FROM edu_log")
        r.check("edu_log_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("edu_log_guard", "AMD-EDU-06" in str(exc), str(exc)[:200])
    try:
        q("UPDATE edu_courses SET price_minor = 1 WHERE course_id = %s",
          (crs_a,))
        r.check("edu_course_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("edu_course_terms_immutable", "AMD-EDU-01" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE edu_enrollments SET agreed_minor = 1"
          " WHERE enrollment_id = %s", (enr_a,))
        r.check("edu_enrollment_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("edu_enrollment_terms_immutable", "AMD-EDU-02" in str(exc),
                str(exc)[:200])
    rows = q("SELECT outcome, enrollment_id FROM enroll_course(%s)",
             (crs_e,), user=edu5, settlement="on")
    r.check("edu_enrolled_g", rows[0][0] == "enrolled", str(rows))
    enr_g = str(rows[0][1])
    try:
        q("UPDATE edu_enrollments SET state = 'completed'"
          " WHERE enrollment_id = %s", (enr_g,))
        r.check("edu_transition_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("edu_transition_guard", "AMD-EDU-02" in str(exc),
                str(exc)[:200])
    out = scalar("SELECT dispute_enrollment(%s)", (enr_g,), user=edu5)
    r.check("edu_g_disputed", out == "disputed", out)
    out = scalar("SELECT resolve_enrollment(%s, 'refund')", (enr_g,),
                 user=mod1, moderator="on", settlement="on")
    r.check("edu_g_refunded", out == "resolved", out)
    r.check("edu_g_refund_conservation",
            balance(wallets[edu5]) == 100_000,
            str(balance(wallets[edu5])))

    # AMD-EDU-06: the education surface joins the DSAR export — the
    # tutor sees every enrollment on their courses, the learner sees
    # their own — and reconciliation closes clean.
    exp_edu = scalar("SELECT dsar_export(%s)", (edu1,), user=edu1)
    r.check("edu_dsar_tutor",
            exp_edu is not None and "education" in exp_edu
            and any(c["role"] == "tutor"
                    and c["title"] == "WAEC Maths — algebra intensive"
                    and c["state"] == "closed"
                    and len(c["enrollments"]) == 2
                    for c in exp_edu["education"])
            and all(k in exp_edu for k in (
                "estates", "savings", "lending", "insurance", "events",
                "jobs", "utilities", "investments", "whatsapp")),
            str(exp_edu)[:200])
    exp_edu2 = scalar("SELECT dsar_export(%s)", (edu2,), user=edu2)
    r.check("edu_dsar_learner",
            exp_edu2 is not None and "education" in exp_edu2
            and any(c["role"] == "learner"
                    and any(e["state"] == "completed"
                            for e in c["enrollments"])
                    for c in exp_edu2["education"]),
            str(exp_edu2)[:200])
    rec_edu2 = scalar("SELECT wallet_reconciliation()", (),
                      user=mod1, moderator="on")
    r.check("edu_reconciliation_keys",
            rec_edu2 is not None
            and all(k in rec_edu2 for k in (
                "openEducationDisputes", "oldestEducationDisputeSeconds",
                "stuckEducationEnrollments"))
            and rec_edu2["openEducationDisputes"] == 0
            and rec_edu2["stuckEducationEnrollments"] == 0,
            str(rec_edu2)[:200])

    # AMD-VXT-01: `education` holds its catalogue row (sort 180) — an
    # all-ages, default-ON row — and narrows like every default-ON row.
    r.check("edu_vertical_catalogue_row",
            scalar("SELECT sort_order FROM vertical_catalogue"
                   " WHERE vertical = 'education'") == 180
            and scalar("SELECT requires_kyc FROM vertical_catalogue"
                       " WHERE vertical = 'education'") is True
            and scalar("SELECT requires_adult FROM vertical_catalogue"
                       " WHERE vertical = 'education'") is False
            and scalar("SELECT default_enabled FROM vertical_catalogue"
                       " WHERE vertical = 'education'") is True
            and scalar("SELECT count(*) FROM vertical_catalogue") == 22)
    out = scalar("SELECT set_user_verticals('{\"education\": false}'::jsonb,"
                 " 'settings')", (), user=edu6)
    r.check("edu_vertical_narrowed", out == "updated", out)
    r.check("edu_vertical_narrowed_resolves_off",
            scalar("SELECT vertical_enabled('education')", (),
                   user=edu6) is False)
    out = scalar("SELECT set_user_verticals('{\"education\": true}'::jsonb,"
                 " 'settings')", (), user=edu6)
    r.check("edu_vertical_restored", out == "updated", out)
    r.check("edu_final_zero_pending_holds",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)


    # ------------------------- phase 8s: health ---------------------------
    # AMD-HEA-01..06: a privacy-hardened provider directory + appointment
    # scheduling — the appointment IS the escrow (the full fee is the
    # single milestone, composed atomically at booking), the booking
    # carries NO free text (a timestamp only, AMD-VXT-03), KYC AND age
    # are re-proved on BOTH sides at booking, the clinician confirms to
    # stop the ghost clock, declining refunds inside the call,
    # completing delegates to the escrow release, disputes inherit the
    # AMD-ESC-01 four-eyes gate, and the clocks refund ghosted bookings
    # and escalate stalled visits. 18+ AND KYC, default-ON.
    hea1 = mkuser()  # clinician A — general practice, 500k, 30 min
    hea6 = mkuser()  # clinician B — mental health, 1.5M (four-eyes)
    hea7 = mkuser()  # clinician C — dermatology, 300k (deactivate)
    hea2, hea3, hea5 = mkuser(), mkuser(), mkuser()  # patients
    hea4 = mkuser()  # never gets a wallet
    for u in (hea1, hea6, hea7, hea2, hea3, hea5):
        wallets[u] = wallet_of(u)
    FUNDED[hea2] = 3_000_000
    FUNDED[hea3] = 100_000
    FUNDED[hea5] = 2_000_000
    fund(wallets[hea2], FUNDED[hea2], "rehearsal-fund-hea2-01")
    fund(wallets[hea3], FUNDED[hea3], "rehearsal-fund-hea3-01")
    fund(wallets[hea5], FUNDED[hea5], "rehearsal-fund-hea5-01")

    # AMD-HEA-01: the create refusal battery — every bound is the
    # definer's, and health is 18+ AND KYC (the catalogue row gates
    # both, the definers re-prove both).
    rows = q("SELECT outcome FROM create_health_provider"
             " ('GP consultations', 'general_practice', 500000,"
             " 30::smallint)")
    r.check("hea_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_health_provider"
             " ('GP consultations', 'general_practice', 500000,"
             " 30::smallint)", (), user=nk)
    r.check("hea_create_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM create_health_provider"
             " ('GP consultations', 'general_practice', 500000,"
             " 30::smallint)", (), user=under)
    r.check("hea_create_adult", rows[0][0] == "adult_required", str(rows))
    rows = q("SELECT outcome FROM create_health_provider"
             " ('', 'general_practice', 500000, 30::smallint)", (),
             user=hea1)
    r.check("hea_create_bad_headline",
            rows[0][0] == "invalid_headline", str(rows))
    rows = q("SELECT outcome FROM create_health_provider"
             " ('X', 'brain_surgery', 500000, 30::smallint)", (),
             user=hea1)
    r.check("hea_create_bad_specialty",
            rows[0][0] == "invalid_specialty", str(rows))
    rows = q("SELECT outcome FROM create_health_provider"
             " ('X', 'general_practice', 2000001, 30::smallint)", (),
             user=hea1)
    r.check("hea_create_bad_fee", rows[0][0] == "invalid_fee", str(rows))
    rows = q("SELECT outcome FROM create_health_provider"
             " ('X', 'general_practice', 500000, 10::smallint)", (),
             user=hea1)
    r.check("hea_create_bad_slot_minutes",
            rows[0][0] == "invalid_slot_minutes", str(rows))
    rows = q("SELECT outcome, provider_id FROM create_health_provider"
             " ('GP consultations — same-day appointments',"
             " 'general_practice', 500000, 30::smallint)", (), user=hea1)
    r.check("hea_provider_a_created", rows[0][0] == "created", str(rows))
    prv_a = str(rows[0][1])
    rows = q("SELECT outcome FROM create_health_provider"
             " ('Second listing', 'nutrition', 100000, 30::smallint)",
             (), user=hea1)
    r.check("hea_create_duplicate", rows[0][0] == "duplicate_listing",
            str(rows))
    r.check("hea_vertical_default_on",
            scalar("SELECT vertical_enabled('health')", (),
                   user=hea2) is True)

    # The book refusal battery (AMD-HEA-02): the gate, KYC, age, the
    # provider, the self-booking, the clinician's re-proved standing
    # (KYC then age), the block, the slot window, the overlap, the
    # live duplicate, the money, the wallet.
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,), user=hea2)
    r.check("hea_book_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,),
             settlement="on")
    r.check("hea_book_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,), user=nk,
             settlement="on")
    r.check("hea_book_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,), user=under,
             settlement="on")
    r.check("hea_book_adult", rows[0][0] == "adult_required", str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')",
             (str(uuid.uuid4()),), user=hea2, settlement="on")
    r.check("hea_book_unknown", rows[0][0] == "unknown_provider",
            str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,), user=hea1,
             settlement="on")
    r.check("hea_book_self", rows[0][0] == "self_booking", str(rows))
    # The clinician's standing is re-proved at booking time — a
    # clinician whose KYC or age posture moved since listing cannot be
    # booked.
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE users SET kyc_state = 'pending'"
                 " WHERE user_id = %s", (hea1,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_book_clinician_kyc_reproved",
            rows[0][0] == "kyc_required", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE users SET kyc_state = 'verified',"
                 " birth_year = 2015 WHERE user_id = %s", (hea1,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_book_clinician_adult_reproved",
            rows[0][0] == "adult_required", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE users SET birth_year = 1990"
                 " WHERE user_id = %s", (hea1,))
    conn.execute("SET session_replication_role = DEFAULT")
    q("INSERT INTO blocks (blocker, blocked) VALUES (%s, %s)",
      (hea5, hea1))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,), user=hea5,
             settlement="on")
    r.check("hea_book_blocked", rows[0][0] == "blocked", str(rows))
    q("DELETE FROM blocks WHERE blocker = %s AND blocked = %s",
      (hea5, hea1))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() - interval '1 hour')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_book_past_slot", rows[0][0] == "invalid_slot", str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '31 days')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_book_far_slot", rows[0][0] == "invalid_slot", str(rows))
    rows = q("SELECT outcome, appointment_id FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_booked_a", rows[0][0] == "booked", str(rows))
    appt_a = str(rows[0][1])
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '2 hours 15 minutes')", (prv_a,),
             user=hea5, settlement="on")
    r.check("hea_book_slot_overlap",
            rows[0][0] == "slot_unavailable", str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '4 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_book_duplicate", rows[0][0] == "duplicate_booking",
            str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '4 hours')", (prv_a,), user=hea3,
             settlement="on")
    r.check("hea_book_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '4 hours')", (prv_a,), user=hea4,
             settlement="on")
    r.check("hea_book_wallet_unavailable",
            rows[0][0] == "wallet_unavailable", str(rows))
    # The composition: the appointment IS the escrow — one agreement,
    # one milestone at the fee snapshot, parked not spent.
    r.check("hea_appointment_is_the_escrow",
            scalar("SELECT a.state FROM health_appointments a"
                   " WHERE a.appointment_id = %s", (appt_a,))
            == "requested"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN health_appointments a"
                       "   ON a.escrow_id = e.escrow_id"
                       " WHERE a.appointment_id = %s", (appt_a,))
            == "active"
            and scalar("SELECT count(*) FROM escrow_milestones m"
                       " JOIN health_appointments a"
                       "   ON a.escrow_id = m.escrow_id"
                       " WHERE a.appointment_id = %s"
                       "   AND m.amount_minor = 500000", (appt_a,)) == 1)
    r.check("hea_book_parked_not_spent",
            balance(wallets[hea2]) == 3_000_000,
            str(balance(wallets[hea2])))

    # The visit cadence (AMD-HEA-03): confirm (clinician only, no
    # gate), complete (patient only, gated, delegates to the escrow
    # release) — the single release completes both rows together.
    out = scalar("SELECT complete_appointment(%s)", (appt_a,),
                 user=hea2, settlement="on")
    r.check("hea_complete_before_confirm", out == "illegal_state", out)
    out = scalar("SELECT confirm_appointment(%s)", (appt_a,), user=hea2)
    r.check("hea_confirm_clinician_only", out == "forbidden", out)
    out = scalar("SELECT confirm_appointment(%s)", (appt_a,), user=hea1)
    r.check("hea_confirmed_a", out == "confirmed", out)
    out = scalar("SELECT confirm_appointment(%s)", (appt_a,), user=hea1)
    r.check("hea_confirm_twice", out == "illegal_state", out)
    out = scalar("SELECT complete_appointment(%s)", (appt_a,),
                 user=hea1, settlement="on")
    r.check("hea_complete_patient_only", out == "forbidden", out)
    out = scalar("SELECT complete_appointment(%s)", (appt_a,), user=hea2)
    r.check("hea_complete_no_gate", out == "forbidden", out)
    out = scalar("SELECT complete_appointment(%s)", (appt_a,),
                 user=hea2, settlement="on")
    r.check("hea_completed_a", out == "completed", out)
    r.check("hea_a_completion",
            scalar("SELECT state FROM health_appointments"
                   " WHERE appointment_id = %s", (appt_a,)) == "completed"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN health_appointments a"
                       "   ON a.escrow_id = e.escrow_id"
                       " WHERE a.appointment_id = %s", (appt_a,))
            == "completed"
            and scalar("SELECT count(*) FROM health_log"
                       " WHERE appointment_id = %s"
                       " AND to_state IN ('requested', 'confirmed',"
                       " 'completed')", (appt_a,)) == 3)
    r.check("hea_a_balances",
            balance(wallets[hea1]) == 500_000
            and balance(wallets[hea2]) == 2_500_000,
            f"{balance(wallets[hea1])}/{balance(wallets[hea2])}")

    # Declining refunds inside the one call (AMD-HEA-03): the escrow
    # walks active -> disputed -> refunded, the money comes home.
    rows = q("SELECT outcome, appointment_id FROM book_appointment"
             " (%s, now() + interval '6 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_booked_b", rows[0][0] == "booked", str(rows))
    appt_b = str(rows[0][1])
    out = scalar("SELECT decline_appointment(%s)", (appt_b,),
                 user=hea2, settlement="on")
    r.check("hea_decline_clinician_only", out == "forbidden", out)
    out = scalar("SELECT decline_appointment(%s)", (appt_b,), user=hea1)
    r.check("hea_decline_no_gate", out == "forbidden", out)
    out = scalar("SELECT decline_appointment(%s)", (appt_b,),
                 user=hea1, settlement="on")
    r.check("hea_declined_b", out == "declined", out)
    r.check("hea_b_refund_conservation",
            scalar("SELECT state FROM health_appointments"
                   " WHERE appointment_id = %s", (appt_b,)) == "declined"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN health_appointments a"
                       "   ON a.escrow_id = e.escrow_id"
                       " WHERE a.appointment_id = %s", (appt_b,))
            == "refunded"
            and balance(wallets[hea2]) == 2_500_000,
            str(balance(wallets[hea2])))

    # Disputes stay available with the rail down (AMD-HEA-04); a
    # moderated refund below the four-eyes floor resolves directly.
    rows = q("SELECT outcome, appointment_id FROM book_appointment"
             " (%s, now() + interval '8 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_booked_c", rows[0][0] == "booked", str(rows))
    appt_c = str(rows[0][1])
    out = scalar("SELECT dispute_appointment(%s)", (appt_c,), user=hea3)
    r.check("hea_dispute_party_only", out == "forbidden", out)
    out = scalar("SELECT dispute_appointment(%s)", (appt_c,), user=hea2)
    r.check("hea_disputed_c_no_gate", out == "disputed", out)
    out = scalar("SELECT resolve_appointment(%s, 'refund')", (appt_c,),
                 user=hea1, settlement="on")
    r.check("hea_resolve_moderator_only", out == "forbidden", out)
    out = scalar("SELECT resolve_appointment(%s, 'refund')", (appt_c,),
                 user=mod1, moderator="on")
    r.check("hea_resolve_no_gate", out == "forbidden", out)
    out = scalar("SELECT resolve_appointment(%s, 'redo')", (appt_c,),
                 user=mod1, moderator="on", settlement="on")
    r.check("hea_resolve_bad_decision", out == "invalid_decision", out)
    out = scalar("SELECT resolve_appointment(%s, 'refund')", (appt_c,),
                 user=mod1, moderator="on", settlement="on")
    r.check("hea_c_refund_resolved", out == "resolved", out)
    r.check("hea_c_refund_conservation",
            scalar("SELECT state FROM health_appointments"
                   " WHERE appointment_id = %s", (appt_c,)) == "cancelled"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN health_appointments a"
                       "   ON a.escrow_id = e.escrow_id"
                       " WHERE a.appointment_id = %s", (appt_c,))
            == "refunded"
            and balance(wallets[hea2]) == 2_500_000,
            str(balance(wallets[hea2])))

    # Above the four-eyes floor the release request is recorded, no
    # value moves, the appointment stays disputed; the second
    # moderator's approval resolves the appointment identically.
    rows = q("SELECT outcome, provider_id FROM create_health_provider"
             " ('Therapy — CBT and counselling', 'mental_health',"
             " 1500000, 60::smallint)", (), user=hea6)
    r.check("hea_provider_b_created", rows[0][0] == "created", str(rows))
    prv_b = str(rows[0][1])
    rows = q("SELECT outcome, appointment_id FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_b,), user=hea5,
             settlement="on")
    r.check("hea_booked_d", rows[0][0] == "booked", str(rows))
    appt_d = str(rows[0][1])
    out = scalar("SELECT dispute_appointment(%s)", (appt_d,), user=hea6)
    r.check("hea_d_disputed_by_clinician", out == "disputed", out)
    hea6_mid = balance(wallets[hea6])
    out = scalar("SELECT resolve_appointment(%s, 'release')", (appt_d,),
                 user=mod1, moderator="on", settlement="on")
    r.check("hea_d_four_eyes_gate", out == "approval_required", out)
    r.check("hea_d_no_value_on_gate",
            balance(wallets[hea6]) == hea6_mid
            and scalar("SELECT state FROM health_appointments"
                       " WHERE appointment_id = %s", (appt_d,))
            == "disputed")
    appr_hea = scalar("SELECT ap.approval_id"
                      "  FROM escrow_resolve_approvals ap"
                      "  JOIN health_appointments a"
                      "    ON a.escrow_id = ap.escrow_id"
                      " WHERE a.appointment_id = %s"
                      "   AND ap.state = 'pending'", (appt_d,))
    r.check("hea_d_approval_recorded", appr_hea is not None)
    out = scalar("SELECT approve_escrow_resolution(%s)", (appr_hea,),
                 user=mod2, moderator="on", settlement="on")
    r.check("hea_d_second_pair_resolves", out == "resolved", out)
    r.check("hea_d_appointment_propagated",
            scalar("SELECT state FROM health_appointments"
                   " WHERE appointment_id = %s", (appt_d,))
            == "completed"
            and scalar("SELECT completed_at IS NOT NULL"
                       " FROM health_appointments"
                       " WHERE appointment_id = %s", (appt_d,)) is True
            and balance(wallets[hea6]) == hea6_mid + 1_500_000)

    # AMD-HEA-05: the expirer refuses to run with the rail down.
    try:
        scalar("SELECT expire_stale_appointments()")
        r.check("hea_expire_requires_settlement", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the expirer MUST raise
        r.check("hea_expire_requires_settlement",
                "AMD-HEA-05" in str(exc), str(exc)[:200])

    # The ghost clock: a requested booking whose slot passes with no
    # confirmation is declined by the clock and the escrow refunds.
    rows = q("SELECT outcome, appointment_id FROM book_appointment"
             " (%s, now() + interval '10 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_booked_e", rows[0][0] == "booked", str(rows))
    appt_e = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE health_appointments"
                 "   SET slot_start = now() - interval '1 hour'"
                 " WHERE appointment_id = %s", (appt_e,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_appointments()", (), settlement="on")
    r.check("hea_ghost_expired", n == 1, str(n))
    r.check("hea_ghost_refund_walks_legal_path",
            scalar("SELECT state FROM health_appointments"
                   " WHERE appointment_id = %s", (appt_e,)) == "declined"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN health_appointments a"
                       "   ON a.escrow_id = e.escrow_id"
                       " WHERE a.appointment_id = %s", (appt_e,))
            == "refunded"
            and balance(wallets[hea2]) == 2_500_000,
            str(balance(wallets[hea2])))

    # The stalled-visit escalation: a confirmed appointment 72 hours
    # past its slot escalates to disputed — the escrow escalating with
    # it — and surfaces in reconciliation; moderation refunds.
    rows = q("SELECT outcome, appointment_id FROM book_appointment"
             " (%s, now() + interval '12 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_booked_f", rows[0][0] == "booked", str(rows))
    appt_f = str(rows[0][1])
    out = scalar("SELECT confirm_appointment(%s)", (appt_f,), user=hea1)
    r.check("hea_confirmed_f", out == "confirmed", out)
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE health_appointments"
                 "   SET slot_start = now() - interval '73 hours'"
                 " WHERE appointment_id = %s", (appt_f,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_appointments()", (), settlement="on")
    r.check("hea_stale_visit_escalates", n == 1, str(n))
    r.check("hea_f_disputed_by_clock",
            scalar("SELECT state FROM health_appointments"
                   " WHERE appointment_id = %s", (appt_f,)) == "disputed"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN health_appointments a"
                       "   ON a.escrow_id = e.escrow_id"
                       " WHERE a.appointment_id = %s", (appt_f,))
            == "disputed")
    rec_hea = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("hea_recon_open_dispute",
            rec_hea is not None
            and rec_hea["openHealthDisputes"] == 1
            and rec_hea["oldestHealthDisputeSeconds"] >= 0,
            str(rec_hea)[:200])
    out = scalar("SELECT resolve_appointment(%s, 'refund')", (appt_f,),
                 user=mod1, moderator="on", settlement="on")
    r.check("hea_f_refunded", out == "resolved", out)
    r.check("hea_f_refund_conservation",
            scalar("SELECT state FROM health_appointments"
                   " WHERE appointment_id = %s", (appt_f,)) == "cancelled"
            and balance(wallets[hea2]) == 2_500_000,
            str(balance(wallets[hea2])))

    # The guards hold (AMD-HEA-01/02/06); an illegal raw transition is
    # refused even bypassing every definer.
    try:
        q("DELETE FROM health_log")
        r.check("hea_log_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("hea_log_guard", "AMD-HEA-06" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE health_providers SET fee_minor = 1"
          " WHERE provider_id = %s", (prv_a,))
        r.check("hea_provider_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("hea_provider_terms_immutable",
                "AMD-HEA-01" in str(exc), str(exc)[:200])
    try:
        q("UPDATE health_appointments SET agreed_minor = 1"
          " WHERE appointment_id = %s", (appt_a,))
        r.check("hea_appointment_terms_immutable", False,
                "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("hea_appointment_terms_immutable",
                "AMD-HEA-02" in str(exc), str(exc)[:200])
    rows = q("SELECT outcome, appointment_id FROM book_appointment"
             " (%s, now() + interval '14 hours')", (prv_a,), user=hea2,
             settlement="on")
    r.check("hea_booked_h", rows[0][0] == "booked", str(rows))
    appt_h = str(rows[0][1])
    try:
        q("UPDATE health_appointments SET state = 'completed'"
          " WHERE appointment_id = %s", (appt_h,))
        r.check("hea_transition_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("hea_transition_guard", "AMD-HEA-02" in str(exc),
                str(exc)[:200])
    out = scalar("SELECT decline_appointment(%s)", (appt_h,),
                 user=hea1, settlement="on")
    r.check("hea_h_declined", out == "declined", out)

    # Deactivating stops new bookings but never strands a live one
    # (AMD-HEA-01) — every escrowed booking runs on independent of
    # the listing.
    rows = q("SELECT outcome, provider_id FROM create_health_provider"
             " ('Skin consultations', 'dermatology', 300000,"
             " 30::smallint)", (), user=hea7)
    r.check("hea_provider_c_created", rows[0][0] == "created", str(rows))
    prv_c = str(rows[0][1])
    rows = q("SELECT outcome, appointment_id FROM book_appointment"
             " (%s, now() + interval '2 hours')", (prv_c,), user=hea5,
             settlement="on")
    r.check("hea_booked_g", rows[0][0] == "booked", str(rows))
    appt_g = str(rows[0][1])
    out = scalar("SELECT deactivate_health_provider(%s)", (prv_c,),
                 user=hea2)
    r.check("hea_deactivate_clinician_only", out == "forbidden", out)
    out = scalar("SELECT deactivate_health_provider(%s)", (prv_c,),
                 user=hea7)
    r.check("hea_deactivated_c", out == "deactivated", out)
    rows = q("SELECT outcome FROM book_appointment"
             " (%s, now() + interval '5 hours')", (prv_c,), user=hea3,
             settlement="on")
    r.check("hea_book_inactive", rows[0][0] == "provider_inactive",
            str(rows))
    out = scalar("SELECT confirm_appointment(%s)", (appt_g,), user=hea7)
    r.check("hea_g_confirmed_after_deactivate", out == "confirmed", out)
    out = scalar("SELECT complete_appointment(%s)", (appt_g,),
                 user=hea5, settlement="on")
    r.check("hea_g_completed_after_deactivate", out == "completed", out)
    r.check("hea_g_balances",
            balance(wallets[hea7]) == 300_000
            and balance(wallets[hea5]) == 200_000,
            f"{balance(wallets[hea7])}/{balance(wallets[hea5])}")

    # AMD-HEA-06: the health surface joins the DSAR export — booking
    # metadata only; by design there is no health data to export
    # (AMD-VXT-03: no appointment dict carries anything but the pinned
    # metadata keys).
    exp_hea = scalar("SELECT dsar_export(%s)", (hea1,), user=hea1)
    r.check("hea_dsar_clinician",
            exp_hea is not None and "health" in exp_hea
            and any(e["role"] == "clinician"
                    and e["specialty"] == "general_practice"
                    and len(e["appointments"]) == 6
                    for e in exp_hea["health"])
            and all(k in exp_hea for k in (
                "estates", "savings", "lending", "insurance", "events",
                "jobs", "utilities", "investments", "education",
                "whatsapp")),
            str(exp_hea)[:200])
    r.check("hea_dsar_no_free_text",
            exp_hea is not None and all(
                set(a) <= {"appointmentId", "patient", "agreedMinor",
                           "slotStart", "slotMinutes", "state",
                           "createdAt", "confirmedAt", "declinedAt",
                           "disputedAt", "completedAt", "cancelledAt"}
                for e in exp_hea["health"] for a in e["appointments"]),
            str(exp_hea)[:200])
    exp_hea2 = scalar("SELECT dsar_export(%s)", (hea2,), user=hea2)
    r.check("hea_dsar_patient",
            exp_hea2 is not None and "health" in exp_hea2
            and any(e["role"] == "patient"
                    and any(a["state"] == "completed"
                            for a in e["appointments"])
                    for e in exp_hea2["health"]),
            str(exp_hea2)[:200])
    rec_hea2 = scalar("SELECT wallet_reconciliation()", (),
                      user=mod1, moderator="on")
    r.check("hea_reconciliation_keys",
            rec_hea2 is not None
            and all(k in rec_hea2 for k in (
                "openHealthDisputes", "oldestHealthDisputeSeconds",
                "stuckHealthAppointments"))
            and rec_hea2["openHealthDisputes"] == 0
            and rec_hea2["stuckHealthAppointments"] == 0,
            str(rec_hea2)[:200])

    # AMD-VXT-01: `health` holds its catalogue row (sort 190) — an
    # 18+, KYC-gated, default-ON row — and narrows like every
    # default-ON row.
    r.check("hea_vertical_catalogue_row",
            scalar("SELECT sort_order FROM vertical_catalogue"
                   " WHERE vertical = 'health'") == 190
            and scalar("SELECT requires_kyc FROM vertical_catalogue"
                       " WHERE vertical = 'health'") is True
            and scalar("SELECT requires_adult FROM vertical_catalogue"
                       " WHERE vertical = 'health'") is True
            and scalar("SELECT default_enabled FROM vertical_catalogue"
                       " WHERE vertical = 'health'") is True
            and scalar("SELECT count(*) FROM vertical_catalogue") == 22)
    out = scalar("SELECT set_user_verticals('{\"health\": false}'::jsonb,"
                 " 'settings')", (), user=hea5)
    r.check("hea_vertical_narrowed", out == "updated", out)
    r.check("hea_vertical_narrowed_resolves_off",
            scalar("SELECT vertical_enabled('health')", (),
                   user=hea5) is False)
    out = scalar("SELECT set_user_verticals('{\"health\": true}'::jsonb,"
                 " 'settings')", (), user=hea5)
    r.check("hea_vertical_restored", out == "updated", out)
    r.check("hea_final_balances",
            balance(wallets[hea1]) == 500_000
            and balance(wallets[hea2]) == 2_500_000
            and balance(wallets[hea3]) == 100_000
            and balance(wallets[hea5]) == 200_000
            and balance(wallets[hea6]) == 1_500_000
            and balance(wallets[hea7]) == 300_000,
            f"{balance(wallets[hea2])}")
    r.check("hea_final_zero_pending_holds",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)


    # ------------------------- phase 8t: adult ------------------------------
    # AMD-ADT-01..06: the strictest surface — a provider directory +
    # session booking with NO free text anywhere (a listing is
    # vocabulary, a rate and a duration; a booking is a timestamp), the
    # session IS the escrow, KYC, age AND the default-OFF opt-in are
    # re-proved on BOTH sides at booking, the directory is RLS-invisible
    # to non-opted-in members, the provider confirms to stop the ghost
    # clock, declining refunds inside the call, completing delegates to
    # the escrow release, disputes inherit the AMD-ESC-01 four-eyes
    # gate, and the clocks refund ghosted bookings and escalate stalled
    # sessions. 18+ AND KYC AND explicit opt-in, default-OFF.
    adt1 = mkuser()  # provider A — companionship, 500k, 60 min
    adt6 = mkuser()  # provider B — entertainment, 1.5M (four-eyes)
    adt7 = mkuser()  # provider C — massage_wellness, 300k (deactivate)
    adt2, adt3, adt5 = mkuser(), mkuser(), mkuser()  # clients
    adt4 = mkuser()  # never gets a wallet
    for u in (adt1, adt6, adt7, adt2, adt3, adt5):
        wallets[u] = wallet_of(u)
    FUNDED[adt2] = 3_000_000
    FUNDED[adt3] = 100_000
    FUNDED[adt5] = 2_000_000
    fund(wallets[adt2], FUNDED[adt2], "rehearsal-fund-adt2-01")
    fund(wallets[adt3], FUNDED[adt3], "rehearsal-fund-adt3-01")
    fund(wallets[adt5], FUNDED[adt5], "rehearsal-fund-adt5-01")

    # AMD-ADT-01: the create refusal battery — every bound is the
    # definer's, and adult is 18+ AND KYC AND an explicit opt-in: the
    # catalogue row is default-OFF, the definer re-proves all three.
    rows = q("SELECT outcome FROM create_adult_provider"
             " ('companionship', 500000, 60::smallint)")
    r.check("adt_create_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM create_adult_provider"
             " ('companionship', 500000, 60::smallint)", (), user=nk)
    r.check("adt_create_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM create_adult_provider"
             " ('companionship', 500000, 60::smallint)", (), user=under)
    r.check("adt_create_adult", rows[0][0] == "adult_required", str(rows))
    rows = q("SELECT outcome FROM create_adult_provider"
             " ('companionship', 500000, 60::smallint)", (), user=adt1)
    r.check("adt_create_opt_in", rows[0][0] == "opt_in_required",
            str(rows))
    # The default-OFF posture: a fresh verified adult does NOT see the
    # vertical until they ask for it.
    r.check("adt_vertical_default_off",
            scalar("SELECT vertical_enabled('adult')", (),
                   user=adt2) is False)
    out = scalar("SELECT set_user_verticals('{\"adult\": true}'::jsonb,"
                 " 'settings')", (), user=adt1)
    r.check("adt_opt_in_provider_a", out == "updated", out)
    rows = q("SELECT outcome FROM create_adult_provider"
             " ('escort', 500000, 60::smallint)", (), user=adt1)
    r.check("adt_create_bad_category",
            rows[0][0] == "invalid_category", str(rows))
    rows = q("SELECT outcome FROM create_adult_provider"
             " ('companionship', 2000001, 60::smallint)", (), user=adt1)
    r.check("adt_create_bad_rate", rows[0][0] == "invalid_rate", str(rows))
    rows = q("SELECT outcome FROM create_adult_provider"
             " ('companionship', 500000, 20::smallint)", (), user=adt1)
    r.check("adt_create_bad_slot_minutes",
            rows[0][0] == "invalid_slot_minutes", str(rows))
    rows = q("SELECT outcome, provider_id FROM create_adult_provider"
             " ('companionship', 500000, 60::smallint)", (), user=adt1)
    r.check("adt_provider_a_created", rows[0][0] == "created", str(rows))
    lst_a = str(rows[0][1])
    rows = q("SELECT outcome FROM create_adult_provider"
             " ('entertainment', 100000, 60::smallint)", (), user=adt1)
    r.check("adt_create_duplicate", rows[0][0] == "duplicate_listing",
            str(rows))
    # The remaining providers and clients opt in; the RLS policy pins
    # the same gate at the row level.
    for u in (adt6, adt7, adt2, adt3, adt5, adt4):
        out = scalar("SELECT set_user_verticals('{\"adult\": true}'::jsonb,"
                     " 'settings')", (), user=u)
        r.check("adt_opt_in", out == "updated", out)
    r.check("adt_rls_directory_opted_only",
            scalar("SELECT count(*) FROM pg_policies"
                   " WHERE tablename = 'adult_providers'"
                   "   AND position('vertical_enabled' in qual) > 0") == 1)

    # The book refusal battery (AMD-ADT-02): the gate, KYC, age, the
    # CALLER's opt-in, the provider, the self-booking, the provider's
    # re-proved standings (KYC, age AND the opt-in), the block, the
    # slot window, the overlap, the live duplicate, the money, the
    # wallet.
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=adt2)
    r.check("adt_book_no_gate", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,),
             settlement="on")
    r.check("adt_book_no_user", rows[0][0] == "forbidden", str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=nk,
             settlement="on")
    r.check("adt_book_kyc", rows[0][0] == "kyc_required", str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=under,
             settlement="on")
    r.check("adt_book_adult", rows[0][0] == "adult_required", str(rows))
    adt8 = mkuser()  # verified adult, never opts in
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=adt8,
             settlement="on")
    r.check("adt_book_opt_in", rows[0][0] == "opt_in_required", str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')",
             (str(uuid.uuid4()),), user=adt2, settlement="on")
    r.check("adt_book_unknown", rows[0][0] == "unknown_provider",
            str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=adt1,
             settlement="on")
    r.check("adt_book_self", rows[0][0] == "self_booking", str(rows))
    # The provider's standings are re-proved at booking time — a
    # provider whose KYC, age or OPT-IN moved since listing cannot be
    # booked.
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE users SET kyc_state = 'pending'"
                 " WHERE user_id = %s", (adt1,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_book_provider_kyc_reproved",
            rows[0][0] == "kyc_required", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE users SET kyc_state = 'verified',"
                 " birth_year = 2015 WHERE user_id = %s", (adt1,))
    conn.execute("SET session_replication_role = DEFAULT")
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_book_provider_adult_reproved",
            rows[0][0] == "adult_required", str(rows))
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE users SET birth_year = 1990"
                 " WHERE user_id = %s", (adt1,))
    conn.execute("SET session_replication_role = DEFAULT")
    out = scalar("SELECT set_user_verticals('{\"adult\": false}'::jsonb,"
                 " 'settings')", (), user=adt1)
    r.check("adt_provider_opted_out", out == "updated", out)
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_book_provider_opt_in_reproved",
            rows[0][0] == "opt_in_required", str(rows))
    out = scalar("SELECT set_user_verticals('{\"adult\": true}'::jsonb,"
                 " 'settings')", (), user=adt1)
    r.check("adt_provider_opted_back_in", out == "updated", out)
    q("INSERT INTO blocks (blocker, blocked) VALUES (%s, %s)",
      (adt5, adt1))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=adt5,
             settlement="on")
    r.check("adt_book_blocked", rows[0][0] == "blocked", str(rows))
    q("DELETE FROM blocks WHERE blocker = %s AND blocked = %s",
      (adt5, adt1))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() - interval '1 hour')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_book_past_slot", rows[0][0] == "invalid_slot", str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '31 days')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_book_far_slot", rows[0][0] == "invalid_slot", str(rows))
    rows = q("SELECT outcome, session_id FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_booked_a", rows[0][0] == "booked", str(rows))
    ses_a = str(rows[0][1])
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '2 hours 15 minutes')", (lst_a,),
             user=adt5, settlement="on")
    r.check("adt_book_slot_overlap",
            rows[0][0] == "slot_unavailable", str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '4 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_book_duplicate", rows[0][0] == "duplicate_booking",
            str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '4 hours')", (lst_a,), user=adt3,
             settlement="on")
    r.check("adt_book_insufficient",
            rows[0][0] == "insufficient_funds", str(rows))
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '4 hours')", (lst_a,), user=adt4,
             settlement="on")
    r.check("adt_book_wallet_unavailable",
            rows[0][0] == "wallet_unavailable", str(rows))
    # The composition: the session IS the escrow — one agreement, one
    # milestone at the rate snapshot, parked not spent.
    r.check("adt_session_is_the_escrow",
            scalar("SELECT s.state FROM adult_sessions s"
                   " WHERE s.session_id = %s", (ses_a,))
            == "requested"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN adult_sessions s"
                       "   ON s.escrow_id = e.escrow_id"
                       " WHERE s.session_id = %s", (ses_a,))
            == "active"
            and scalar("SELECT count(*) FROM escrow_milestones m"
                       " JOIN adult_sessions s"
                       "   ON s.escrow_id = m.escrow_id"
                       " WHERE s.session_id = %s"
                       "   AND m.amount_minor = 500000", (ses_a,)) == 1)
    r.check("adt_book_parked_not_spent",
            balance(wallets[adt2]) == 3_000_000,
            str(balance(wallets[adt2])))

    # The session cadence (AMD-ADT-03): confirm (provider only, no
    # gate), complete (client only, gated, delegates to the escrow
    # release) — the single release completes both rows together.
    out = scalar("SELECT complete_adult_session(%s)", (ses_a,),
                 user=adt2, settlement="on")
    r.check("adt_complete_before_confirm", out == "illegal_state", out)
    out = scalar("SELECT confirm_adult_session(%s)", (ses_a,), user=adt2)
    r.check("adt_confirm_provider_only", out == "forbidden", out)
    out = scalar("SELECT confirm_adult_session(%s)", (ses_a,), user=adt1)
    r.check("adt_confirmed_a", out == "confirmed", out)
    out = scalar("SELECT confirm_adult_session(%s)", (ses_a,), user=adt1)
    r.check("adt_confirm_twice", out == "illegal_state", out)
    out = scalar("SELECT complete_adult_session(%s)", (ses_a,),
                 user=adt1, settlement="on")
    r.check("adt_complete_client_only", out == "forbidden", out)
    out = scalar("SELECT complete_adult_session(%s)", (ses_a,), user=adt2)
    r.check("adt_complete_no_gate", out == "forbidden", out)
    out = scalar("SELECT complete_adult_session(%s)", (ses_a,),
                 user=adt2, settlement="on")
    r.check("adt_completed_a", out == "completed", out)
    r.check("adt_a_completion",
            scalar("SELECT state FROM adult_sessions"
                   " WHERE session_id = %s", (ses_a,)) == "completed"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN adult_sessions s"
                       "   ON s.escrow_id = e.escrow_id"
                       " WHERE s.session_id = %s", (ses_a,))
            == "completed"
            and balance(wallets[adt1]) == 500_000
            and balance(wallets[adt2]) == 2_500_000,
            f"{balance(wallets[adt1])}/{balance(wallets[adt2])}")

    # Declining refunds inside the one call (AMD-ADT-03): the escrow
    # walks active -> disputed -> refunded, the money comes home.
    rows = q("SELECT outcome, session_id FROM book_adult_session"
             " (%s, now() + interval '6 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_booked_b", rows[0][0] == "booked", str(rows))
    ses_b = str(rows[0][1])
    out = scalar("SELECT decline_adult_session(%s)", (ses_b,),
                 user=adt2, settlement="on")
    r.check("adt_decline_provider_only", out == "forbidden", out)
    out = scalar("SELECT decline_adult_session(%s)", (ses_b,), user=adt1)
    r.check("adt_decline_no_gate", out == "forbidden", out)
    out = scalar("SELECT decline_adult_session(%s)", (ses_b,),
                 user=adt1, settlement="on")
    r.check("adt_declined_b", out == "declined", out)
    r.check("adt_b_refund_conservation",
            scalar("SELECT state FROM adult_sessions"
                   " WHERE session_id = %s", (ses_b,)) == "declined"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN adult_sessions s"
                       "   ON s.escrow_id = e.escrow_id"
                       " WHERE s.session_id = %s", (ses_b,))
            == "refunded"
            and balance(wallets[adt2]) == 2_500_000,
            str(balance(wallets[adt2])))

    # Disputes stay available with the rail down (AMD-ADT-04); a
    # moderated refund below the four-eyes floor resolves directly.
    rows = q("SELECT outcome, session_id FROM book_adult_session"
             " (%s, now() + interval '8 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_booked_c", rows[0][0] == "booked", str(rows))
    ses_c = str(rows[0][1])
    out = scalar("SELECT dispute_adult_session(%s)", (ses_c,), user=adt3)
    r.check("adt_dispute_party_only", out == "forbidden", out)
    out = scalar("SELECT dispute_adult_session(%s)", (ses_c,), user=adt2)
    r.check("adt_disputed_c_no_gate", out == "disputed", out)
    out = scalar("SELECT resolve_adult_session(%s, 'refund')", (ses_c,),
                 user=adt1, settlement="on")
    r.check("adt_resolve_moderator_only", out == "forbidden", out)
    out = scalar("SELECT resolve_adult_session(%s, 'refund')", (ses_c,),
                 user=mod1, moderator="on")
    r.check("adt_resolve_no_gate", out == "forbidden", out)
    out = scalar("SELECT resolve_adult_session(%s, 'redo')", (ses_c,),
                 user=mod1, moderator="on", settlement="on")
    r.check("adt_resolve_bad_decision", out == "invalid_decision", out)
    out = scalar("SELECT resolve_adult_session(%s, 'refund')", (ses_c,),
                 user=mod1, moderator="on", settlement="on")
    r.check("adt_c_refund_resolved", out == "resolved", out)
    r.check("adt_c_refund_conservation",
            scalar("SELECT state FROM adult_sessions"
                   " WHERE session_id = %s", (ses_c,)) == "cancelled"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN adult_sessions s"
                       "   ON s.escrow_id = e.escrow_id"
                       " WHERE s.session_id = %s", (ses_c,))
            == "refunded"
            and balance(wallets[adt2]) == 2_500_000,
            str(balance(wallets[adt2])))

    # Above the four-eyes floor the release request is recorded, no
    # value moves, the session stays disputed; the second moderator's
    # approval resolves the session identically.
    rows = q("SELECT outcome, provider_id FROM create_adult_provider"
             " ('entertainment', 1500000, 120::smallint)", (), user=adt6)
    r.check("adt_provider_b_created", rows[0][0] == "created", str(rows))
    lst_b = str(rows[0][1])
    rows = q("SELECT outcome, session_id FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_b,), user=adt5,
             settlement="on")
    r.check("adt_booked_d", rows[0][0] == "booked", str(rows))
    ses_d = str(rows[0][1])
    out = scalar("SELECT dispute_adult_session(%s)", (ses_d,), user=adt6)
    r.check("adt_d_disputed_by_provider", out == "disputed", out)
    adt6_mid = balance(wallets[adt6])
    out = scalar("SELECT resolve_adult_session(%s, 'release')", (ses_d,),
                 user=mod1, moderator="on", settlement="on")
    r.check("adt_d_four_eyes_gate", out == "approval_required", out)
    r.check("adt_d_no_value_on_gate",
            balance(wallets[adt6]) == adt6_mid
            and scalar("SELECT state FROM adult_sessions"
                       " WHERE session_id = %s", (ses_d,))
            == "disputed")
    appr_adt = scalar("SELECT ap.approval_id"
                      "  FROM escrow_resolve_approvals ap"
                      "  JOIN adult_sessions s"
                      "    ON s.escrow_id = ap.escrow_id"
                      " WHERE s.session_id = %s"
                      "   AND ap.state = 'pending'", (ses_d,))
    r.check("adt_d_approval_recorded", appr_adt is not None)
    out = scalar("SELECT approve_escrow_resolution(%s)", (appr_adt,),
                 user=mod2, moderator="on", settlement="on")
    r.check("adt_d_second_pair_resolves", out == "resolved", out)
    r.check("adt_d_session_propagated",
            scalar("SELECT state FROM adult_sessions"
                   " WHERE session_id = %s", (ses_d,))
            == "completed"
            and scalar("SELECT completed_at IS NOT NULL"
                       " FROM adult_sessions"
                       " WHERE session_id = %s", (ses_d,)) is True
            and balance(wallets[adt6]) == adt6_mid + 1_500_000)

    # AMD-ADT-05: the expirer refuses to run with the rail down.
    try:
        scalar("SELECT expire_stale_adult_sessions()")
        r.check("adt_expire_requires_settlement", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the expirer MUST raise
        r.check("adt_expire_requires_settlement",
                "AMD-ADT-05" in str(exc), str(exc)[:200])

    # The ghost clock: a requested booking whose slot passes with no
    # confirmation is declined by the clock and the escrow refunds.
    rows = q("SELECT outcome, session_id FROM book_adult_session"
             " (%s, now() + interval '10 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_booked_e", rows[0][0] == "booked", str(rows))
    ses_e = str(rows[0][1])
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE adult_sessions"
                 "   SET slot_start = now() - interval '1 hour'"
                 " WHERE session_id = %s", (ses_e,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_adult_sessions()", (),
               settlement="on")
    r.check("adt_ghost_expired", n == 1, str(n))
    r.check("adt_ghost_refund_walks_legal_path",
            scalar("SELECT state FROM adult_sessions"
                   " WHERE session_id = %s", (ses_e,)) == "declined"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN adult_sessions s"
                       "   ON s.escrow_id = e.escrow_id"
                       " WHERE s.session_id = %s", (ses_e,))
            == "refunded"
            and balance(wallets[adt2]) == 2_500_000,
            str(balance(wallets[adt2])))

    # The stalled-session escalation: a confirmed session 72 hours
    # past its slot escalates to disputed — the escrow escalating with
    # it — and surfaces in reconciliation; moderation refunds.
    rows = q("SELECT outcome, session_id FROM book_adult_session"
             " (%s, now() + interval '12 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_booked_f", rows[0][0] == "booked", str(rows))
    ses_f = str(rows[0][1])
    out = scalar("SELECT confirm_adult_session(%s)", (ses_f,), user=adt1)
    r.check("adt_confirmed_f", out == "confirmed", out)
    conn.execute("SET session_replication_role = replica")
    conn.execute("UPDATE adult_sessions"
                 "   SET slot_start = now() - interval '73 hours'"
                 " WHERE session_id = %s", (ses_f,))
    conn.execute("SET session_replication_role = DEFAULT")
    n = scalar("SELECT expire_stale_adult_sessions()", (),
               settlement="on")
    r.check("adt_stale_session_escalates", n == 1, str(n))
    r.check("adt_f_disputed_by_clock",
            scalar("SELECT state FROM adult_sessions"
                   " WHERE session_id = %s", (ses_f,)) == "disputed"
            and scalar("SELECT e.state FROM escrow_agreements e"
                       " JOIN adult_sessions s"
                       "   ON s.escrow_id = e.escrow_id"
                       " WHERE s.session_id = %s", (ses_f,))
            == "disputed")
    rec_adt = scalar("SELECT wallet_reconciliation()", (),
                     user=mod1, moderator="on")
    r.check("adt_recon_open_dispute",
            rec_adt is not None
            and rec_adt["openAdultDisputes"] == 1
            and rec_adt["oldestAdultDisputeSeconds"] >= 0,
            str(rec_adt)[:200])
    out = scalar("SELECT resolve_adult_session(%s, 'refund')", (ses_f,),
                 user=mod1, moderator="on", settlement="on")
    r.check("adt_f_refunded", out == "resolved", out)
    r.check("adt_f_refund_conservation",
            scalar("SELECT state FROM adult_sessions"
                   " WHERE session_id = %s", (ses_f,)) == "cancelled"
            and balance(wallets[adt2]) == 2_500_000,
            str(balance(wallets[adt2])))

    # The guards hold (AMD-ADT-01/02/06); an illegal raw transition is
    # refused even bypassing every definer.
    try:
        q("DELETE FROM adult_log")
        r.check("adt_log_append_only", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("adt_log_append_only", "AMD-ADT-06" in str(exc),
                str(exc)[:200])
    try:
        q("UPDATE adult_providers SET rate_minor = 1"
          " WHERE provider_id = %s", (lst_a,))
        r.check("adt_provider_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("adt_provider_terms_immutable",
                "AMD-ADT-01" in str(exc), str(exc)[:200])
    try:
        q("UPDATE adult_sessions SET agreed_minor = 1"
          " WHERE session_id = %s", (ses_a,))
        r.check("adt_session_terms_immutable", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("adt_session_terms_immutable",
                "AMD-ADT-02" in str(exc), str(exc)[:200])
    rows = q("SELECT outcome, session_id FROM book_adult_session"
             " (%s, now() + interval '14 hours')", (lst_a,), user=adt2,
             settlement="on")
    r.check("adt_booked_h", rows[0][0] == "booked", str(rows))
    ses_h = str(rows[0][1])
    try:
        q("UPDATE adult_sessions SET state = 'completed'"
          " WHERE session_id = %s", (ses_h,))
        r.check("adt_transition_guard", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("adt_transition_guard", "AMD-ADT-02" in str(exc),
                str(exc)[:200])
    out = scalar("SELECT decline_adult_session(%s)", (ses_h,),
                 user=adt1, settlement="on")
    r.check("adt_h_declined", out == "declined", out)

    # Deactivating stops new bookings but never strands a live one
    # (AMD-ADT-01) — every escrowed booking runs on independent of
    # the listing.
    rows = q("SELECT outcome, provider_id FROM create_adult_provider"
             " ('massage_wellness', 300000, 30::smallint)", (), user=adt7)
    r.check("adt_provider_c_created", rows[0][0] == "created", str(rows))
    lst_c = str(rows[0][1])
    rows = q("SELECT outcome, session_id FROM book_adult_session"
             " (%s, now() + interval '2 hours')", (lst_c,), user=adt5,
             settlement="on")
    r.check("adt_booked_g", rows[0][0] == "booked", str(rows))
    ses_g = str(rows[0][1])
    out = scalar("SELECT deactivate_adult_provider(%s)", (lst_c,),
                 user=adt2)
    r.check("adt_deactivate_provider_only", out == "forbidden", out)
    out = scalar("SELECT deactivate_adult_provider(%s)", (lst_c,),
                 user=adt7)
    r.check("adt_deactivated_c", out == "deactivated", out)
    rows = q("SELECT outcome FROM book_adult_session"
             " (%s, now() + interval '5 hours')", (lst_c,), user=adt3,
             settlement="on")
    r.check("adt_book_inactive", rows[0][0] == "provider_inactive",
            str(rows))
    out = scalar("SELECT confirm_adult_session(%s)", (ses_g,), user=adt7)
    r.check("adt_g_confirmed_after_deactivate", out == "confirmed", out)
    out = scalar("SELECT complete_adult_session(%s)", (ses_g,),
                 user=adt5, settlement="on")
    r.check("adt_g_completed_after_deactivate", out == "completed", out)
    r.check("adt_g_balances",
            balance(wallets[adt7]) == 300_000
            and balance(wallets[adt5]) == 200_000,
            f"{balance(wallets[adt7])}/{balance(wallets[adt5])}")

    # AMD-ADT-06: the adult surface joins the DSAR export — booking
    # metadata only; by design there is no adult content to export (no
    # session dict carries anything but the pinned metadata keys).
    exp_adt = scalar("SELECT dsar_export(%s)", (adt1,), user=adt1)
    r.check("adt_dsar_provider",
            exp_adt is not None and "adult" in exp_adt
            and any(e["role"] == "provider"
                    and e["category"] == "companionship"
                    and len(e["sessions"]) == 6
                    for e in exp_adt["adult"])
            and all(k in exp_adt for k in (
                "estates", "savings", "lending", "insurance", "events",
                "jobs", "utilities", "investments", "education",
                "health", "whatsapp")),
            str(exp_adt)[:200])
    r.check("adt_dsar_no_free_text",
            exp_adt is not None and all(
                set(s) <= {"sessionId", "client", "agreedMinor",
                           "slotStart", "slotMinutes", "state",
                           "createdAt", "confirmedAt", "declinedAt",
                           "disputedAt", "completedAt", "cancelledAt"}
                for e in exp_adt["adult"] for s in e["sessions"])
            and all(
                set(e) <= {"providerId", "role", "category", "rateMinor",
                           "slotMinutes", "currency", "state",
                           "createdAt", "deactivatedAt", "sessions"}
                for e in exp_adt["adult"]),
            str(exp_adt)[:200])
    exp_adt2 = scalar("SELECT dsar_export(%s)", (adt2,), user=adt2)
    r.check("adt_dsar_client",
            exp_adt2 is not None and "adult" in exp_adt2
            and any(e["role"] == "client"
                    and any(s["state"] == "completed"
                            for s in e["sessions"])
                    for e in exp_adt2["adult"]),
            str(exp_adt2)[:200])
    rec_adt2 = scalar("SELECT wallet_reconciliation()", (),
                      user=mod1, moderator="on")
    r.check("adt_reconciliation_keys",
            rec_adt2 is not None
            and all(k in rec_adt2 for k in (
                "openAdultDisputes", "oldestAdultDisputeSeconds",
                "stuckAdultSessions"))
            and rec_adt2["openAdultDisputes"] == 0
            and rec_adt2["stuckAdultSessions"] == 0,
            str(rec_adt2)[:200])

    # AMD-VXT-01: `adult` holds its catalogue row (sort 200) — an 18+,
    # KYC-gated, DEFAULT-OFF opt-in row, the strictest on the
    # platform — and narrows like every opt-in row.
    r.check("adt_vertical_catalogue_row",
            scalar("SELECT sort_order FROM vertical_catalogue"
                   " WHERE vertical = 'adult'") == 200
            and scalar("SELECT requires_kyc FROM vertical_catalogue"
                       " WHERE vertical = 'adult'") is True
            and scalar("SELECT requires_adult FROM vertical_catalogue"
                       " WHERE vertical = 'adult'") is True
            and scalar("SELECT default_enabled FROM vertical_catalogue"
                       " WHERE vertical = 'adult'") is False
            and scalar("SELECT count(*) FROM vertical_catalogue") == 22)
    out = scalar("SELECT set_user_verticals('{\"adult\": false}'::jsonb,"
                 " 'settings')", (), user=adt5)
    r.check("adt_vertical_narrowed", out == "updated", out)
    r.check("adt_vertical_narrowed_resolves_off",
            scalar("SELECT vertical_enabled('adult')", (),
                   user=adt5) is False)
    out = scalar("SELECT set_user_verticals('{\"adult\": true}'::jsonb,"
                 " 'settings')", (), user=adt5)
    r.check("adt_vertical_restored", out == "updated", out)
    r.check("adt_final_balances",
            balance(wallets[adt1]) == 500_000
            and balance(wallets[adt2]) == 2_500_000
            and balance(wallets[adt3]) == 100_000
            and balance(wallets[adt5]) == 200_000
            and balance(wallets[adt6]) == 1_500_000
            and balance(wallets[adt7]) == 300_000,
            f"{balance(wallets[adt2])}")
    r.check("adt_final_zero_pending_holds",
            scalar("SELECT count(*) FROM wallet_holds"
                   " WHERE state = 'pending'") == 0)


    # ------------------------- phase 9: reconciliation + guards + ledger ---
    rec = scalar("SELECT wallet_reconciliation()", (),
                 user=mod1, moderator="on")
    r.check("reconciliation_keys",
            rec is not None and all(k in rec for k in (
                "walletsChecked", "balanceMismatches", "platformFeeDelta",
                "stuckHolds", "openWithdrawals", "openRiskSignals",
                "pendingCreditApprovals", "openEscrowDisputes",
                "oldestEscrowDisputeSeconds", "pendingEscrowResolveApprovals",
                "stuckEscrows")),
            str(rec))
    rec2 = scalar("SELECT wallet_reconciliation()", (), user=payer)
    r.check("reconciliation_moderator_only",
            rec2 == {"error": "forbidden"}, str(rec2))
    r.check("reconciliation_balances_clean",
            rec["balanceMismatches"] == [] and rec["stuckHolds"] == 0,
            str(rec))
    try:
        q("DELETE FROM escrow_resolve_approvals")
        r.check("approvals_guard_blocks_delete", False, "no exception")
    except Exception as exc:  # noqa: BLE001 — the guard MUST raise
        r.check("approvals_guard_blocks_delete", "AMD-ESC-01" in str(exc),
                str(exc)[:200])

    total_in = sum(FUNDED.values())
    parked = scalar("SELECT COALESCE(sum(balance_after), 0) FROM ("
                    " SELECT DISTINCT ON (wallet_id) balance_after"
                    " FROM wallet_entries ORDER BY wallet_id, entry_id DESC"
                    " ) latest") or 0
    held = scalar("SELECT COALESCE(sum(amount_minor), 0) FROM wallet_holds"
                  " WHERE state = 'pending'") or 0
    r.check("global_conservation", parked + held == total_in,
            f"{parked} + {held} != {total_in}")

    print(f"rehearse_full_chain: {len(r.passed)}/{r.total} checks PASS")
    for name in r.passed:
        print(f"  ok  {name}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        traceback.print_exc()
        sys.exit(1)
