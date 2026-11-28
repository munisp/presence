-- presence — migration 0041: vertical catalogue expansion (batch 71, SRS
-- Addendum 001 AMD-VXT-01..04).
--
-- The platform's vertical catalogue grows from ten verticals to
-- twenty-two. The ten existing rows (0034 + the services row from 0036)
-- are untouched — this migration only INSERTs, so every existing account
-- keeps exactly today's behaviour. The twelve new rows are catalogue
-- entries only: each names a vertical whose feature surface lands in its
-- own later batch (the same pattern as services, whose catalogue row
-- rode 0036 alongside its feature tables). Until a vertical's routes
-- exist, its catalogue row governs nothing but the onboarding/settings
-- toggle — and the moment its routes land, the AMD-VERT-03 edge gate
-- already knows their template prefixes, so the user's flag applies from
-- the first request.
--
-- AMD-VXT-01  the twelve new verticals, appended in display order after
--             serendipity (sort 90..200 — the existing sort orders are
--             stable pins and never move): savings (rotating savings
--             circles — ajo/esusu), estates (estate and compound
--             management), lending, insurance, events, jobs (gig work),
--             utilities (bills), investments, logistics (a thin delivery
--             layer over existing escrow), education, health
--             (telemedicine) and adult (dating-adjacent adult services).
-- AMD-VXT-02  the gate posture is the strictest the AMD-VERT framework
--             supports. Every new vertical requires KYC — money, work,
--             housing, care and adult surfaces all demand a verified
--             identity. Lending, insurance, investments, health and adult
--             additionally require 18+. Two verticals are default-OFF
--             deliberate opt-ins: investments (compliance posture — a
--             member must explicitly ask to see investment products) and
--             adult (a member must explicitly ask to see adult services);
--             every other new vertical is default-on like the existing
--             nine. Enabling any gated vertical re-proves eligibility at
--             write time through set_user_verticals, unchanged.
-- AMD-VXT-03  the health vertical is privacy-hardened by scope: it is a
--             provider directory and appointment-scheduling surface ONLY.
--             No medical records, no consultation content, no health data
--             in matching inputs — nothing a member tells a clinician ever
--             touches the platform's matching, discovery or export
--             pipelines. The catalogue row carries this scope note so the
--             constraint is visible wherever the catalogue is read.
-- AMD-VXT-04  the five parity mirrors (edge, client, Go, Rust, Python)
--             grow to the same twenty-two keys in the same order, and the
--             route-template maps gain one prefix per new vertical
--             (/v1/savings, /v1/estates, /v1/lending, /v1/insurance,
--             /v1/events, /v1/jobs, /v1/utilities, /v1/investments,
--             /v1/logistics, /v1/education, /v1/health, /v1/adult) so the
--             preHandler gate is complete before the first feature route
--             lands. Feature batches b72+ add routes under these prefixes
--             and nothing else touches the catalogue.

BEGIN;

-- ------------------------------------------------------------ AMD-VXT-01/02/03 --

INSERT INTO vertical_catalogue
    (vertical, label, summary, locked, requires_kyc, requires_adult,
     default_enabled, sort_order)
VALUES
    ('savings', 'Savings',
     'Rotating savings circles (ajo/esusu): contribute on a schedule with '
     || 'people you trust, take the pot when your turn comes — every '
     || 'contribution ledgered against your verified identity.',
     false, true, false, true, 90),
    ('estates', 'Estates',
     'Estate and compound management: service-charge dues, visitor passes, '
     || 'facility bookings and resident notices for the place you live.',
     false, true, false, true, 100),
    ('lending', 'Lending',
     'Credit offers from licensed lenders: request an amount, see the '
     || 'terms before you accept, repay on schedule — 18+ with verified '
     || 'identity.',
     false, true, true, true, 110),
    ('insurance', 'Insurance',
     'Micro-insurance covers: health, device, travel and asset protection '
     || 'from licensed underwriters, with escrowed premiums — 18+ with '
     || 'verified identity.',
     false, true, true, true, 120),
    ('events', 'Events',
     'Ticketed gatherings: discover events near you, buy a verified '
     || 'ticket with escrow-backed refund protection, check in at the '
     || 'door.',
     false, true, false, true, 130),
    ('jobs', 'Jobs',
     'Gig and shift work: find verified work nearby, agree terms '
     || 'up-front, get paid through milestone escrow when the work '
     || 'completes.',
     false, true, false, true, 140),
    ('utilities', 'Utilities',
     'Bills and utilities: pay power, water, data and TV subscriptions '
     || 'from your wallet with receipted confirmation.',
     false, true, false, true, 150),
    ('investments', 'Investments',
     'Investment products from licensed providers — off by default: '
     || 'enable it explicitly to see offers. 18+ with verified identity.',
     false, true, true, false, 160),
    ('logistics', 'Logistics',
     'Send and receive goods: a thin delivery layer over marketplace '
     || 'escrow — the courier is paid when delivery confirms.',
     false, true, false, true, 170),
    ('education', 'Education',
     'Learning: vetted tutors, short courses and exam prep, booked and '
     || 'paid by milestone.',
     false, true, false, true, 180),
    ('health', 'Health',
     'Telemedicine access: a directory of vetted clinicians with '
     || 'appointment scheduling. Scope-hardened — the platform holds '
     || 'no medical records, no consultation content and '
     || 'no health data in matching inputs; what you tell a clinician '
     || 'never touches discovery or matching. 18+ with verified '
     || 'identity.',
     false, true, true, true, 190),
    ('adult', 'Adult',
     'Adult services adjacent to dating — off by default: enable it '
     || 'explicitly to see verified-adult providers. Strictly 18+ with '
     || 'verified identity, and every provider is individually verified.',
     false, true, true, false, 200);

COMMIT;
