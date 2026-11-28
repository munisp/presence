"""Batch 71 invariants — vertical catalogue expansion (SRS Addendum 001,
AMD-VXT-01..04):

  AMD-VXT-01  twelve new verticals join the catalogue — savings (ajo/
              esusu), estates, lending, insurance, events, jobs,
              utilities, investments, logistics, education, health
              (telemedicine) and adult (dating-adjacent adult services) —
              appended at sort 90..200 by an INSERT-only migration: the
              existing ten rows and every existing account's behaviour
              are untouched.
  AMD-VXT-02  the strictest gate posture the AMD-VERT framework supports:
              all twelve KYC-gated; lending, insurance, investments,
              health and adult additionally 18+; investments and adult
              are default-OFF deliberate opt-ins.
  AMD-VXT-03  health privacy hardening by catalogue rule: directory and
              scheduling only — no medical records, no consultation
              content, no health data in matching inputs.
  AMD-VXT-04  all five parity mirrors grow to the same twenty-two keys,
              and the route-template maps gain one prefix per new
              vertical, so the edge gate is complete before the first
              feature route lands (feature batches b72+ add routes under
              these prefixes and nothing else touches the catalogue).

The cross-language parity pins of batch 59 (tests/test_batch59.py) are
re-bound to the expanded catalogue; this file pins the expansion itself.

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
MIGRATION = (ROOT / "db/migrations/0041_vertical_expansion.sql").read_text()
MIGRATION_34 = (ROOT / "db/migrations/0034_vertical_flags.sql").read_text()
MIGRATION_36 = (ROOT / "db/migrations/0036_service_bookings.sql").read_text()
EDGE_VERTICALS = (EDGE / "src/verticals.ts").read_text()
CLIENT = (ROOT / "client/src/presence/verticalOnboarding.ts").read_text()
COPY = (ROOT / "client/src/presence/copyRegistry.ts").read_text()
GO = (ROOT / "services/presence-go/verticals.go").read_text()
RUST = (ROOT / "services/match-core/src/verticals.rs").read_text()
OPENAPI = (ROOT / "docs/api/openapi.yaml").read_text()
COMPOSE = (ROOT / "deploy/docker-compose.yml").read_text()
K8S_README = (ROOT / "deploy/k8s/README.md").read_text()
REHEARSAL = (ROOT / "scripts/rehearse_full_chain.py").read_text()
VALIDATE = (ROOT / "scripts/validate_deploy.py").read_text()

from presence.verticals import (  # noqa: E402
    CATALOGUE,
    VERTICALS as PY_VERTICALS,
    vertical_enabled,
    vertical_for_template,
)

# (vertical, label, sort, requires_kyc, requires_adult, default_enabled)
EXPANSION = (
    ("savings", "Savings", 90, True, False, True),
    ("estates", "Estates", 100, True, False, True),
    ("lending", "Lending", 110, True, True, True),
    ("insurance", "Insurance", 120, True, True, True),
    ("events", "Events", 130, True, False, True),
    ("jobs", "Jobs", 140, True, False, True),
    ("utilities", "Utilities", 150, True, False, True),
    ("investments", "Investments", 160, True, True, False),
    ("logistics", "Logistics", 170, True, False, True),
    ("education", "Education", 180, True, False, True),
    ("health", "Health", 190, True, True, True),
    ("adult", "Adult", 200, True, True, False),
)

ADULT_GATED = {"lending", "insurance", "investments", "health", "adult"}
OPT_IN = {"investments", "adult"}

FULL_CATALOGUE = [
    "discovery", "venues", "groups", "dating", "marketplace",
    "services", "payments", "trust", "introductions", "serendipity",
    "savings", "estates", "lending", "insurance", "events", "jobs",
    "utilities", "investments", "logistics", "education", "health",
    "adult",
]


# ----------------------------------------------------------- migration ---

def test_addendum_documents_the_amendment():
    for n in range(1, 5):
        assert f"AMD-VXT-{n:02d}" in ADDENDUM, n
    assert "## Batch 71 — Vertical catalogue expansion" in ADDENDUM
    # The two opt-ins and the health scope rule are stated.
    assert "default-OFF deliberate opt-ins" in ADDENDUM
    assert "scope-hardened" in ADDENDUM


def test_migration_is_insert_only():
    # The catalogue-expansion foundation creates nothing and alters
    # nothing: rows only. Feature tables land with their own batches.
    for banned in ("CREATE TABLE", "ALTER TABLE", "DROP ", "CREATE INDEX",
                   "CREATE OR REPLACE FUNCTION", "GRANT "):
        assert banned not in MIGRATION, banned
    assert "INSERT INTO vertical_catalogue" in MIGRATION
    # The existing rows are never restated — the migration cannot collide
    # with 0034/0036 data on a live database.
    for v in ("discovery", "venues", "groups", "dating", "marketplace",
              "services", "payments", "trust", "introductions",
              "serendipity"):
        assert f"('{v}'," not in MIGRATION, v
    assert MIGRATION.count("\n    ('") == 12


def test_twelve_rows_with_gate_posture():
    for vertical, label, sort, kyc, adult, default in EXPANSION:
        flags = (f"false, {'true' if kyc else 'false'}, "
                 f"{'true' if adult else 'false'}, "
                 f"{'true' if default else 'false'}, {sort})")
        assert re.search(
            rf"\('{vertical}', '{label}',.*?{re.escape(flags)}",
            MIGRATION, re.S), vertical
    # Every new vertical is KYC-gated; exactly five also gate 18+;
    # exactly two are default-off.
    assert all(kyc for _, _, _, kyc, _, _ in EXPANSION)
    assert {v for v, _, _, _, adult, _ in EXPANSION if adult} == ADULT_GATED
    assert {v for v, _, _, _, _, default in EXPANSION if not default} == OPT_IN
    # Sort orders are strictly increasing and never touch the existing
    # 0..80 (45) range.
    sorts = [sort for _, _, sort, _, _, _ in EXPANSION]
    assert sorts == sorted(sorts) and sorts[0] > 80
    # Names satisfy the catalogue CHECK constraint.
    for vertical, *_ in EXPANSION:
        assert re.fullmatch(r"[a-z][a-z_]{1,23}", vertical), vertical
    # The existing seeds are untouched (0034/0036 keep their rows).
    assert "('discovery', 'Discovery'," in MIGRATION_34
    assert "('services', 'Services'," in MIGRATION_36


def test_health_privacy_scope_note():
    health = MIGRATION[MIGRATION.index("('health', 'Health',"):]
    health = health[:health.index("false, true, true, true, 190)")]
    for phrase in ("no medical records", "no consultation content",
                   "no health data in", "never touches"):
        assert phrase in health, phrase


def test_sec17_and_fr17_vocabulary_stays_out():
    banned = re.compile(
        r"\b(passport|id_document|identity_document|document_scan|"
        r"document_image|nin|bvn|driver_licen[cs]e|national_id)\b", re.I)
    assert not banned.search(MIGRATION)
    # FR-17: the word stays out of the migration entirely.
    assert "intent" not in MIGRATION.lower()


# ------------------------------------------------------------- mirrors ---

def test_edge_mirror_carries_22_keys_and_32_rules():
    block = EDGE_VERTICALS[EDGE_VERTICALS.index("export const VERTICALS"):]
    order = [block.index(f'"{v}"') for v in FULL_CATALOGUE]
    assert order == sorted(order)
    assert "twenty-two" in EDGE_VERTICALS
    rules = EDGE_VERTICALS[EDGE_VERTICALS.index("const TEMPLATE_RULES"):]
    for vertical, *_ in EXPANSION:
        assert (f'[/^\\/v1\\/{vertical}(\\/|$)/, "{vertical}"]'
                in rules), vertical
    # Twenty pre-expansion rules + twelve new ones.
    assert rules.count("[/^\\/v1\\/") == 32


def test_client_mirror_carries_22_descriptors():
    order = [CLIENT.index(f'vertical: "{v}"') for v in FULL_CATALOGUE]
    assert order == sorted(order)
    assert CLIENT.count('labelKey: "ui.vertical.') == 22
    assert CLIENT.count('summaryKey: "ui.vertical.') == 22
    for vertical, *_ in EXPANSION:
        assert f'"ui.vertical.{vertical}.label"' in COPY, vertical
        assert f'"ui.vertical.{vertical}.summary"' in COPY, vertical
    # The two opt-ins are the only default-off descriptors.
    investments = CLIENT[CLIENT.index('vertical: "investments"'):]
    assert "defaultEnabled: false" in investments.split("},")[0]
    adult = CLIENT[CLIENT.index('vertical: "adult"'):]
    assert "defaultEnabled: false" in adult.split("},")[0]


def test_go_mirror_carries_the_expansion():
    for vertical, *_ in EXPANSION:
        const = "Vertical" + "".join(
            part.capitalize() for part in vertical.split("_"))
        # gofmt aligns the const block — pin name and value, not spacing.
        assert re.search(rf'{const}\s+Vertical = "{vertical}"', GO), vertical
        assert f'{{"/v1/{vertical}", {const}}}' in GO, vertical


def test_rust_mirror_carries_the_expansion():
    assert "pub const CATALOGUE: [CatalogueEntry; 22]" in RUST
    assert "const TEMPLATE_RULES: [(&str, Vertical); 31]" in RUST
    for vertical, *_ in EXPANSION:
        variant = "".join(part.capitalize() for part in vertical.split("_"))
        assert f"Vertical::{variant}" in RUST, vertical
        assert f'("/v1/{vertical}", Vertical::{variant})' in RUST, vertical


def test_python_reference_carries_the_expansion():
    assert len(PY_VERTICALS) == 22
    assert len(CATALOGUE) == 22
    rows = {row[0]: row for row in CATALOGUE}
    for vertical, _, sort, kyc, adult, default in EXPANSION:
        name, locked, rk, ra, de, so = rows[vertical]
        assert (name, locked, rk, ra, de, so) == (
            vertical, False, kyc, adult, default, sort), vertical
    # Template mapping resolves the expansion prefixes.
    for vertical, *_ in EXPANSION:
        assert vertical_for_template(f"/v1/{vertical}") == vertical
        assert vertical_for_template(f"/v1/{vertical}/x") == vertical
        # Segment-boundary discipline holds on the new prefixes too.
        assert vertical_for_template(f"/v1/{vertical}smith") is None
    # Opt-in defaults resolve off until explicitly enabled.
    for vertical in OPT_IN:
        assert vertical_enabled(vertical) is False
        assert vertical_enabled(vertical, True) is True
        assert vertical_enabled(vertical, False) is False


# ---------------------------------------------------- openapi + deploy ---

def test_openapi_carries_the_expanded_catalogue():
    doc = yaml.safe_load(OPENAPI)
    node = doc["paths"]["/v1/account/verticals"]
    patch_props = node["put"]["requestBody"]["content"]["application/json"][
        "schema"]["properties"]["patch"]["properties"]
    assert set(patch_props.keys()) == set(FULL_CATALOGUE)
    enums = node["get"]["responses"]["200"]["content"]["application/json"][
        "schema"]["properties"]["verticals"]["items"]["properties"][
        "vertical"]["enum"]
    assert enums == FULL_CATALOGUE


def test_migration_rides_both_initdb_mounts():
    assert ("/docker-entrypoint-initdb.d/43_vertical_expansion.sql:ro"
            in COMPOSE)
    assert "../db/migrations/0041_vertical_expansion.sql" in COMPOSE
    assert ("--from-file=43_vertical_expansion.sql="
            "db/migrations/0041_vertical_expansion.sql") in K8S_README


# --------------------------------------------------- rehearsal + gates ---

def test_rehearsal_walks_the_expanded_catalogue():
    for check_name in (
            "verticals_expansion_investments_opt_in",
            "verticals_expansion_adult_opt_in",
            "verticals_expansion_default_on",
            "verticals_expansion_adult_enable",
            "verticals_expansion_adult_enabled",
            "verticals_expansion_underage_refused",
            "verticals_expansion_enable_requires_kyc"):
        assert check_name in REHEARSAL, check_name
    assert "len(rows) == 22" in REHEARSAL


def test_validate_deploy_covers_batch_71():
    assert "0041_vertical_expansion.sql" in VALIDATE
    assert "AMD-VXT-01/02 catalogue expansion" in VALIDATE
    assert "43_vertical_expansion.sql" in VALIDATE
