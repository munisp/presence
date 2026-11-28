//! AMD-VERT-01..05: vertical feature flags — Rust parity mirror.
//!
//! The SQL catalogue (db/migrations/0034_vertical_flags.sql + the services
//! row in 0036 + the twelve expansion rows in 0041) is the source of truth;
//! services/edge/src/verticals.ts is the edge gate; this module is the
//! match-core mirror so the Rust core reasons about the same twenty-two
//! verticals the edge enforces. The batch-59/61/71 tests pin the SQL seed,
//! the edge mirror, the client mirror, the Go mirror and this module to the
//! same keys, order, locked core and gates.

/// The twenty-two product verticals.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Vertical {
    /// The locked core — never gateable.
    Discovery,
    Venues,
    Groups,
    Dating,
    Marketplace,
    Services,
    Payments,
    Trust,
    Introductions,
    Serendipity,
    // AMD-VXT-01: the twelve expansion verticals (migration 0041).
    Savings,
    Estates,
    Lending,
    Insurance,
    Events,
    Jobs,
    Utilities,
    Investments,
    Logistics,
    Education,
    Health,
    Adult,
}

pub const LOCKED_VERTICAL: Vertical = Vertical::Discovery;

/// Mirror of one vertical_catalogue row.
#[derive(Debug, Clone, Copy)]
pub struct CatalogueEntry {
    pub vertical: Vertical,
    pub locked: bool,
    pub requires_kyc: bool,
    pub requires_adult: bool,
    pub default_enabled: bool,
    pub sort_order: i16,
}

/// Mirror of the seed insert, in sort order.
pub const CATALOGUE: [CatalogueEntry; 22] = [
    CatalogueEntry { vertical: Vertical::Discovery, locked: true, requires_kyc: false, requires_adult: false, default_enabled: true, sort_order: 0 },
    CatalogueEntry { vertical: Vertical::Venues, locked: false, requires_kyc: false, requires_adult: false, default_enabled: true, sort_order: 10 },
    CatalogueEntry { vertical: Vertical::Groups, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 20 },
    CatalogueEntry { vertical: Vertical::Dating, locked: false, requires_kyc: true, requires_adult: true, default_enabled: true, sort_order: 30 },
    CatalogueEntry { vertical: Vertical::Marketplace, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 40 },
    CatalogueEntry { vertical: Vertical::Services, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 45 },
    CatalogueEntry { vertical: Vertical::Payments, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 50 },
    CatalogueEntry { vertical: Vertical::Trust, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 60 },
    CatalogueEntry { vertical: Vertical::Introductions, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 70 },
    CatalogueEntry { vertical: Vertical::Serendipity, locked: false, requires_kyc: false, requires_adult: false, default_enabled: true, sort_order: 80 },
    // AMD-VXT-01/02: all KYC-gated; lending, insurance, investments,
    // health and adult also 18+; investments and adult default-off opt-ins.
    CatalogueEntry { vertical: Vertical::Savings, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 90 },
    CatalogueEntry { vertical: Vertical::Estates, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 100 },
    CatalogueEntry { vertical: Vertical::Lending, locked: false, requires_kyc: true, requires_adult: true, default_enabled: true, sort_order: 110 },
    CatalogueEntry { vertical: Vertical::Insurance, locked: false, requires_kyc: true, requires_adult: true, default_enabled: true, sort_order: 120 },
    CatalogueEntry { vertical: Vertical::Events, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 130 },
    CatalogueEntry { vertical: Vertical::Jobs, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 140 },
    CatalogueEntry { vertical: Vertical::Utilities, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 150 },
    CatalogueEntry { vertical: Vertical::Investments, locked: false, requires_kyc: true, requires_adult: true, default_enabled: false, sort_order: 160 },
    CatalogueEntry { vertical: Vertical::Logistics, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 170 },
    CatalogueEntry { vertical: Vertical::Education, locked: false, requires_kyc: true, requires_adult: false, default_enabled: true, sort_order: 180 },
    CatalogueEntry { vertical: Vertical::Health, locked: false, requires_kyc: true, requires_adult: true, default_enabled: true, sort_order: 190 },
    CatalogueEntry { vertical: Vertical::Adult, locked: false, requires_kyc: true, requires_adult: true, default_enabled: false, sort_order: 200 },
];

pub fn catalogue_entry(v: Vertical) -> &'static CatalogueEntry {
    CATALOGUE
        .iter()
        .find(|e| e.vertical == v)
        .expect("every Vertical variant has a catalogue row")
}

/// Mirror of the vertical_enabled definer: the locked core is always on;
/// an explicit row wins; otherwise the catalogue default. `explicit` is
/// None when the user holds no row for the vertical.
pub fn vertical_enabled(v: Vertical, explicit: Option<bool>) -> bool {
    let e = catalogue_entry(v);
    if e.locked {
        return true;
    }
    explicit.unwrap_or(e.default_enabled)
}

/// One ordered route-template rule: a segment-boundary prefix and its
/// vertical. `/v1/moderation/*` is deliberately absent — moderation
/// surfaces answer to workforce roles, not to consumer flags.
const TEMPLATE_RULES: [(&str, Vertical); 31] = [
    ("/v1/rooms", Vertical::Venues),
    ("/v1/tables", Vertical::Venues),
    ("/v1/slots", Vertical::Venues),
    ("/v1/announcements", Vertical::Venues),
    ("/v1/presence/checkin", Vertical::Venues),
    ("/v1/groups", Vertical::Groups),
    ("/v1/dating", Vertical::Dating),
    ("/v1/marketplace", Vertical::Marketplace),
    ("/v1/swaps", Vertical::Marketplace),
    ("/v1/services", Vertical::Services),
    ("/v1/transfers", Vertical::Payments),
    ("/v1/wallets", Vertical::Payments),
    ("/v1/presence/bond", Vertical::Trust),
    ("/v1/met-receipts", Vertical::Trust),
    ("/v1/escrows", Vertical::Trust),
    ("/v1/disclosure-grants", Vertical::Trust),
    ("/v1/attestation", Vertical::Trust),
    ("/v1/introductions", Vertical::Introductions),
    ("/v1/serendipity", Vertical::Serendipity),
    // AMD-VXT-04: the expansion prefixes (feature routes land in b72+).
    ("/v1/savings", Vertical::Savings),
    ("/v1/estates", Vertical::Estates),
    ("/v1/lending", Vertical::Lending),
    ("/v1/insurance", Vertical::Insurance),
    ("/v1/events", Vertical::Events),
    ("/v1/jobs", Vertical::Jobs),
    ("/v1/utilities", Vertical::Utilities),
    ("/v1/investments", Vertical::Investments),
    ("/v1/logistics", Vertical::Logistics),
    ("/v1/education", Vertical::Education),
    ("/v1/health", Vertical::Health),
    ("/v1/adult", Vertical::Adult),
];

/// Segment-boundary prefix match: exact equality, or the next character is
/// '/'. Keeps "/v1/wallets" from matching "/v1/walletsmith" while matching
/// "/v1/wallets/:walletId/entries".
fn segment_prefix_match(template: &str, prefix: &str) -> bool {
    template == prefix
        || template
            .strip_prefix(prefix)
            .is_some_and(|rest| rest.starts_with('/'))
}

/// Resolve the vertical a route template belongs to, or None when the
/// template is ungated (account, consent, profile, moderation, taxonomy,
/// telemetry and ops surfaces stay open).
pub fn vertical_for_template(template: &str) -> Option<Vertical> {
    // Parameterised venue rooms: "/v1/venues/{anything}/rooms[/...]".
    if let Some(rest) = template.strip_prefix("/v1/venues/") {
        if let Some(i) = rest.find('/') {
            let tail = &rest[i + 1..];
            if tail == "rooms" || tail.starts_with("rooms/") {
                return Some(Vertical::Venues);
            }
        }
        return None;
    }
    TEMPLATE_RULES
        .iter()
        .find(|(prefix, _)| segment_prefix_match(template, prefix))
        .map(|(_, v)| *v)
}
