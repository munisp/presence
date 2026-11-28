-- 0043_estates.sql — SRS Addendum 001, AMD-EST-01..06 (batch 73)
--
-- The estates vertical: estate and compound management — a resident
-- community (an estate, a compound, a gated street) run by a manager.
-- Four surfaces share one roster: dues collection, visitor passes,
-- facility bookings and resident notices. Value moves exclusively
-- through the AMD-PAY-12 hold and the AMD-PAY-11 ledger inside the
-- AMD-PAY-15 settlement gate — no new value machinery.
--
-- AMD-EST-01  the estate and its roster: estates pins the manager, a
--             bounded plain-text name and the state machine open|closed —
--             terms immutable, transitions DB-enforced. estate_memberships
--             pins each resident's unit label and the only membership
--             move (active <-> removed; a removed resident may rejoin
--             while the estate is open). estate_events is append-only.
--             The manager is NOT a platform role: community governance
--             runs in-definer against estates.manager, platform
--             moderation sees everything through RLS and reconciliation.
-- AMD-EST-02  dues: the manager opens a due period (a bounded label and
--             an amount riding the AMD-PAY-05 ceiling); pay_estate_due
--             places the resident's wallet hold (one payment per member
--             per period, UNIQUE(period_id, member)) — the hold IS the
--             payment, exactly like the escrow hold. collect_due_period
--             pays every held payment to the manager's wallet and closes
--             the period. A resident may dispute a held payment at any
--             time — no settlement gate, a dispute is always available;
--             the manager resolves deterministically: 'refund' voids the
--             hold back, 'release' pays it over.
-- AMD-EST-03  visitor passes: a resident mints a one-time pass — a
--             bounded visitor label and a validity window of at most
--             72 hours. Only the SHA-256 digest of the 8-character code
--             is stored (the AMD-WA-01 digest-only discipline); the code
--             crosses the wire exactly once, at creation. The manager
--             validates at the gate: a code admits once, then it is
--             'used'; expiry is janitor-driven, never silent at read.
-- AMD-EST-04  facility bookings: the manager registers bookable
--             facilities with a daily capacity; a resident books a slot
--             date at most 30 days out (UNIQUE(facility_id, slot_date,
--             member) — one booking per member per facility per day).
--             No payment rides bookings in v1.
-- AMD-EST-05  resident notices: the manager posts bounded plain-text
--             notices (1..2000 chars, rendered as text only — never
--             markup) and may withdraw one; notices are append-only.
-- AMD-EST-06  record-keeping and clocks: estate_events is append-only;
--             the estates surface joins the DSAR export ('estates' key)
--             and wallet_reconciliation gains openEstateDueDisputes,
--             oldestEstateDueDisputeSeconds and stuckEstateDuePeriods.
--             expire_stale_estate_rows() expires passes past their
--             window and completes bookings past their slot date; it
--             refuses to run without the settlement gate — housekeeping
--             is operator-gated everywhere.
--
-- v1 scope notes: there is deliberately no staff role (the manager
-- validates passes and books facilities themselves), no reopen definer
-- (open -> closed is one-way; a mistaken close is a new estate), no
-- per-estate platform-moderation queue (reconciliation carries the
-- dispute counters — community disputes are the manager's to resolve),
-- and no facility fees. Blocks do not gate estate membership: an estate
-- is a community record, not a pairwise surface; the manager removes
-- members and every value move still rides the settlement gate.

BEGIN;

-- ------------------------------------------------------------ AMD-EST-01 --

CREATE TABLE estates (
    estate_id    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    manager      uuid NOT NULL REFERENCES users (user_id),
    name         text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 120),
    member_count integer NOT NULL DEFAULT 0 CHECK (member_count >= 0),
    state        text NOT NULL DEFAULT 'open'
                 CHECK (state IN ('open', 'closed')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    closed_at    timestamptz
);
CREATE INDEX estates_state_idx ON estates (state) WHERE state = 'open';

CREATE TABLE estate_memberships (
    estate_id  uuid NOT NULL REFERENCES estates (estate_id),
    member     uuid NOT NULL REFERENCES users (user_id),
    unit_label text CHECK (unit_label IS NULL
                           OR char_length(unit_label) BETWEEN 1 AND 64),
    state      text NOT NULL DEFAULT 'active'
               CHECK (state IN ('active', 'removed')),
    joined_at  timestamptz NOT NULL DEFAULT now(),
    removed_at timestamptz,
    PRIMARY KEY (estate_id, member)
);
CREATE INDEX estate_memberships_member_idx ON estate_memberships (member);

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION estates_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'estates is append-only (AMD-EST-01)';
    END IF;
    IF NEW.manager <> OLD.manager OR NEW.name <> OLD.name
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'estate terms are immutable (AMD-EST-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp; only the roster count moves.
        IF NEW.closed_at IS DISTINCT FROM OLD.closed_at THEN
            RAISE EXCEPTION 'same-state estate update moves no stamps (AMD-EST-01)';
        END IF;
        IF NEW.member_count IS DISTINCT FROM OLD.member_count THEN
            IF OLD.state <> 'open' THEN
                RAISE EXCEPTION 'roster count moves only while open (AMD-EST-01)';
            END IF;
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'open' AND NEW.state = 'closed') THEN
        RAISE EXCEPTION 'illegal estate transition % -> % (AMD-EST-01)',
            OLD.state, NEW.state;
    END IF;
    -- open -> closed: the stamp is mandatory, the roster count freezes.
    IF NEW.closed_at IS NULL THEN
        RAISE EXCEPTION 'closed estate requires closed_at (AMD-EST-01)';
    END IF;
    IF NEW.member_count IS DISTINCT FROM OLD.member_count THEN
        RAISE EXCEPTION 'roster count freezes on close (AMD-EST-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER estates_guard
    BEFORE UPDATE OR DELETE ON estates
    FOR EACH ROW EXECUTE FUNCTION estates_guard();

CREATE OR REPLACE FUNCTION estate_memberships_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'estate_memberships is append-only (AMD-EST-01)';
    END IF;
    IF NEW.estate_id <> OLD.estate_id OR NEW.member <> OLD.member
       OR NEW.unit_label IS DISTINCT FROM OLD.unit_label
       OR NEW.joined_at <> OLD.joined_at THEN
        RAISE EXCEPTION 'membership terms are immutable (AMD-EST-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.removed_at IS DISTINCT FROM OLD.removed_at THEN
            RAISE EXCEPTION 'same-state membership update moves no stamps (AMD-EST-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'active' AND NEW.state = 'removed')
            OR (OLD.state = 'removed' AND NEW.state = 'active')) THEN
        RAISE EXCEPTION 'illegal membership transition % -> % (AMD-EST-01)',
            OLD.state, NEW.state;
    END IF;
    -- removed gains the stamp; rejoined clears it.
    IF NEW.state = 'removed' AND NEW.removed_at IS NULL THEN
        RAISE EXCEPTION 'removed membership requires removed_at (AMD-EST-01)';
    END IF;
    IF NEW.state = 'active' AND NEW.removed_at IS NOT NULL THEN
        RAISE EXCEPTION 'rejoined membership clears removed_at (AMD-EST-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER estate_memberships_guard
    BEFORE UPDATE OR DELETE ON estate_memberships
    FOR EACH ROW EXECUTE FUNCTION estate_memberships_guard();

CREATE TABLE estate_events (
    event_id   bigserial PRIMARY KEY,
    estate_id  uuid NOT NULL REFERENCES estates (estate_id),
    actor      uuid,
    from_state text,
    to_state   text NOT NULL,
    at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX estate_events_estate_idx ON estate_events (estate_id, at);

CREATE OR REPLACE FUNCTION estate_events_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'estate_events is append-only (AMD-EST-06)';
END $$;
CREATE TRIGGER estate_events_guard
    BEFORE UPDATE OR DELETE ON estate_events
    FOR EACH ROW EXECUTE FUNCTION estate_events_guard();

-- ------------------------------------------------------------ AMD-EST-02 --

CREATE TABLE estate_due_periods (
    period_id    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    estate_id    uuid NOT NULL REFERENCES estates (estate_id),
    label        text NOT NULL CHECK (char_length(label) BETWEEN 1 AND 32),
    amount_minor bigint NOT NULL
                 CHECK (amount_minor > 0 AND amount_minor <= 5000000),
    currency     text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state        text NOT NULL DEFAULT 'open'
                 CHECK (state IN ('open', 'closed')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    closed_at    timestamptz,
    UNIQUE (estate_id, label)
);
CREATE INDEX estate_due_periods_estate_idx ON estate_due_periods (estate_id);

CREATE OR REPLACE FUNCTION estate_due_periods_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'estate_due_periods is append-only (AMD-EST-02)';
    END IF;
    IF NEW.estate_id <> OLD.estate_id OR NEW.label <> OLD.label
       OR NEW.amount_minor <> OLD.amount_minor
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'due period terms are immutable (AMD-EST-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.closed_at IS DISTINCT FROM OLD.closed_at THEN
            RAISE EXCEPTION 'same-state period update moves no stamps (AMD-EST-02)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'open' AND NEW.state = 'closed') THEN
        RAISE EXCEPTION 'illegal due period transition % -> % (AMD-EST-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.closed_at IS NULL THEN
        RAISE EXCEPTION 'closed period requires closed_at (AMD-EST-02)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER estate_due_periods_guard
    BEFORE UPDATE OR DELETE ON estate_due_periods
    FOR EACH ROW EXECUTE FUNCTION estate_due_periods_guard();

CREATE TABLE estate_due_payments (
    payment_id   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    period_id    uuid NOT NULL REFERENCES estate_due_periods (period_id),
    member       uuid NOT NULL REFERENCES users (user_id),
    amount_minor bigint NOT NULL
                 CHECK (amount_minor > 0 AND amount_minor <= 5000000),
    hold_id      uuid NOT NULL UNIQUE REFERENCES wallet_holds (hold_id),
    state        text NOT NULL DEFAULT 'held'
                 CHECK (state IN ('held', 'settled', 'refunded', 'disputed')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    settled_at   timestamptz,
    disputed_at  timestamptz,
    UNIQUE (period_id, member)
);
CREATE INDEX estate_due_payments_member_idx ON estate_due_payments (member);

CREATE OR REPLACE FUNCTION estate_due_payments_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'estate_due_payments is append-only (AMD-EST-02)';
    END IF;
    IF NEW.period_id <> OLD.period_id OR NEW.member <> OLD.member
       OR NEW.amount_minor <> OLD.amount_minor
       OR NEW.hold_id <> OLD.hold_id
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'due payment terms are immutable (AMD-EST-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.settled_at IS DISTINCT FROM OLD.settled_at
           OR NEW.disputed_at IS DISTINCT FROM OLD.disputed_at THEN
            RAISE EXCEPTION 'same-state payment update moves no stamps (AMD-EST-02)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'held' AND NEW.state = 'disputed')
            OR (OLD.state = 'disputed' AND NEW.state IN ('settled', 'refunded'))
            OR (OLD.state = 'held' AND NEW.state IN ('settled', 'refunded'))) THEN
        RAISE EXCEPTION 'illegal due payment transition % -> % (AMD-EST-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'disputed' AND NEW.disputed_at IS NULL THEN
        RAISE EXCEPTION 'disputed payment requires disputed_at (AMD-EST-02)';
    END IF;
    IF NEW.state IN ('settled', 'refunded') AND NEW.settled_at IS NULL THEN
        RAISE EXCEPTION 'resolved payment requires settled_at (AMD-EST-02)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER estate_due_payments_guard
    BEFORE UPDATE OR DELETE ON estate_due_payments
    FOR EACH ROW EXECUTE FUNCTION estate_due_payments_guard();

-- ------------------------------------------------------------ AMD-EST-03 --

CREATE TABLE estate_visitor_passes (
    pass_id       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    estate_id     uuid NOT NULL REFERENCES estates (estate_id),
    resident      uuid NOT NULL REFERENCES users (user_id),
    visitor_label text NOT NULL
                  CHECK (char_length(visitor_label) BETWEEN 1 AND 120),
    code_digest   bytea NOT NULL,
    valid_from    timestamptz NOT NULL,
    valid_to      timestamptz NOT NULL
                  CHECK (valid_to > valid_from
                         AND valid_to <= valid_from + interval '72 hours'),
    state         text NOT NULL DEFAULT 'active'
                  CHECK (state IN ('active', 'used', 'revoked', 'expired')),
    created_at    timestamptz NOT NULL DEFAULT now(),
    used_at       timestamptz,
    revoked_at    timestamptz
);
CREATE INDEX estate_visitor_passes_estate_idx
    ON estate_visitor_passes (estate_id, state);
CREATE INDEX estate_visitor_passes_resident_idx
    ON estate_visitor_passes (resident);

CREATE OR REPLACE FUNCTION estate_visitor_passes_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'estate_visitor_passes is append-only (AMD-EST-03)';
    END IF;
    IF NEW.estate_id <> OLD.estate_id OR NEW.resident <> OLD.resident
       OR NEW.visitor_label <> OLD.visitor_label
       OR NEW.code_digest <> OLD.code_digest
       OR NEW.valid_from <> OLD.valid_from OR NEW.valid_to <> OLD.valid_to
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'pass terms are immutable (AMD-EST-03)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.used_at IS DISTINCT FROM OLD.used_at
           OR NEW.revoked_at IS DISTINCT FROM OLD.revoked_at THEN
            RAISE EXCEPTION 'same-state pass update moves no stamps (AMD-EST-03)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'active'
            AND NEW.state IN ('used', 'revoked', 'expired')) THEN
        RAISE EXCEPTION 'illegal pass transition % -> % (AMD-EST-03)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'used' AND NEW.used_at IS NULL THEN
        RAISE EXCEPTION 'used pass requires used_at (AMD-EST-03)';
    END IF;
    IF NEW.state = 'revoked' AND NEW.revoked_at IS NULL THEN
        RAISE EXCEPTION 'revoked pass requires revoked_at (AMD-EST-03)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER estate_visitor_passes_guard
    BEFORE UPDATE OR DELETE ON estate_visitor_passes
    FOR EACH ROW EXECUTE FUNCTION estate_visitor_passes_guard();

-- ------------------------------------------------------------ AMD-EST-04 --

CREATE TABLE estate_facilities (
    facility_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    estate_id   uuid NOT NULL REFERENCES estates (estate_id),
    name        text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 120),
    capacity    smallint NOT NULL CHECK (capacity BETWEEN 1 AND 500),
    state       text NOT NULL DEFAULT 'open'
                CHECK (state IN ('open', 'closed')),
    created_at  timestamptz NOT NULL DEFAULT now(),
    closed_at   timestamptz
);
CREATE INDEX estate_facilities_estate_idx ON estate_facilities (estate_id);

CREATE OR REPLACE FUNCTION estate_facilities_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'estate_facilities is append-only (AMD-EST-04)';
    END IF;
    IF NEW.estate_id <> OLD.estate_id OR NEW.name <> OLD.name
       OR NEW.capacity <> OLD.capacity
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'facility terms are immutable (AMD-EST-04)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.closed_at IS DISTINCT FROM OLD.closed_at THEN
            RAISE EXCEPTION 'same-state facility update moves no stamps (AMD-EST-04)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'open' AND NEW.state = 'closed') THEN
        RAISE EXCEPTION 'illegal facility transition % -> % (AMD-EST-04)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.closed_at IS NULL THEN
        RAISE EXCEPTION 'closed facility requires closed_at (AMD-EST-04)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER estate_facilities_guard
    BEFORE UPDATE OR DELETE ON estate_facilities
    FOR EACH ROW EXECUTE FUNCTION estate_facilities_guard();

CREATE TABLE estate_facility_bookings (
    booking_id  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    facility_id uuid NOT NULL REFERENCES estate_facilities (facility_id),
    member      uuid NOT NULL REFERENCES users (user_id),
    slot_date   date NOT NULL,
    state       text NOT NULL DEFAULT 'booked'
                CHECK (state IN ('booked', 'cancelled', 'completed')),
    created_at  timestamptz NOT NULL DEFAULT now(),
    cancelled_at timestamptz,
    UNIQUE (facility_id, slot_date, member)
);
CREATE INDEX estate_facility_bookings_member_idx
    ON estate_facility_bookings (member);
CREATE INDEX estate_facility_bookings_day_idx
    ON estate_facility_bookings (facility_id, slot_date) WHERE state = 'booked';

CREATE OR REPLACE FUNCTION estate_facility_bookings_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'estate_facility_bookings is append-only (AMD-EST-04)';
    END IF;
    IF NEW.facility_id <> OLD.facility_id OR NEW.member <> OLD.member
       OR NEW.slot_date <> OLD.slot_date
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'booking terms are immutable (AMD-EST-04)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at THEN
            RAISE EXCEPTION 'same-state booking update moves no stamps (AMD-EST-04)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'booked'
            AND NEW.state IN ('cancelled', 'completed')) THEN
        RAISE EXCEPTION 'illegal booking transition % -> % (AMD-EST-04)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'cancelled' AND NEW.cancelled_at IS NULL THEN
        RAISE EXCEPTION 'cancelled booking requires cancelled_at (AMD-EST-04)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER estate_facility_bookings_guard
    BEFORE UPDATE OR DELETE ON estate_facility_bookings
    FOR EACH ROW EXECUTE FUNCTION estate_facility_bookings_guard();

-- ------------------------------------------------------------ AMD-EST-05 --

CREATE TABLE estate_notices (
    notice_id    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    estate_id    uuid NOT NULL REFERENCES estates (estate_id),
    author       uuid NOT NULL REFERENCES users (user_id),
    body         text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 2000),
    state        text NOT NULL DEFAULT 'live'
                 CHECK (state IN ('live', 'withdrawn')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    withdrawn_at timestamptz
);
CREATE INDEX estate_notices_estate_idx ON estate_notices (estate_id, created_at);

CREATE OR REPLACE FUNCTION estate_notices_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'estate_notices is append-only (AMD-EST-05)';
    END IF;
    IF NEW.estate_id <> OLD.estate_id OR NEW.author <> OLD.author
       OR NEW.body <> OLD.body OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'notice terms are immutable (AMD-EST-05)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.withdrawn_at IS DISTINCT FROM OLD.withdrawn_at THEN
            RAISE EXCEPTION 'same-state notice update moves no stamps (AMD-EST-05)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'live' AND NEW.state = 'withdrawn') THEN
        RAISE EXCEPTION 'illegal notice transition % -> % (AMD-EST-05)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.withdrawn_at IS NULL THEN
        RAISE EXCEPTION 'withdrawn notice requires withdrawn_at (AMD-EST-05)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER estate_notices_guard
    BEFORE UPDATE OR DELETE ON estate_notices
    FOR EACH ROW EXECUTE FUNCTION estate_notices_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE estates ENABLE ROW LEVEL SECURITY;
ALTER TABLE estate_memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE estate_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE estate_due_periods ENABLE ROW LEVEL SECURITY;
ALTER TABLE estate_due_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE estate_visitor_passes ENABLE ROW LEVEL SECURITY;
ALTER TABLE estate_facilities ENABLE ROW LEVEL SECURITY;
ALTER TABLE estate_facility_bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE estate_notices ENABLE ROW LEVEL SECURITY;

-- Open estates are discoverable (a resident must be able to find their
-- community before joining); everything inside an estate is member-only,
-- with the manager reading their own estate and platform moderation
-- reading all. No write policies — every write flows through the
-- definers.
CREATE POLICY estates_read ON estates
    FOR SELECT USING (state = 'open' OR app_moderator()
                      OR manager = app_user() OR EXISTS (
        SELECT 1 FROM estate_memberships m
         WHERE m.estate_id = estates.estate_id
           AND m.member = app_user()));
CREATE POLICY estate_memberships_read ON estate_memberships
    FOR SELECT USING (app_moderator() OR member = app_user() OR EXISTS (
        SELECT 1 FROM estates e
         WHERE e.estate_id = estate_memberships.estate_id
           AND e.manager = app_user()) OR EXISTS (
        SELECT 1 FROM estate_memberships m
         WHERE m.estate_id = estate_memberships.estate_id
           AND m.member = app_user()));
CREATE POLICY estate_events_read ON estate_events
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM estates e
         WHERE e.estate_id = estate_events.estate_id
           AND e.manager = app_user()) OR EXISTS (
        SELECT 1 FROM estate_memberships m
         WHERE m.estate_id = estate_events.estate_id
           AND m.member = app_user()));
CREATE POLICY estate_due_periods_read ON estate_due_periods
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM estates e
         WHERE e.estate_id = estate_due_periods.estate_id
           AND e.manager = app_user()) OR EXISTS (
        SELECT 1 FROM estate_memberships m
         WHERE m.estate_id = estate_due_periods.estate_id
           AND m.member = app_user()));
CREATE POLICY estate_due_payments_read ON estate_due_payments
    FOR SELECT USING (app_moderator() OR member = app_user() OR EXISTS (
        SELECT 1 FROM estate_due_periods p
         WHERE p.period_id = estate_due_payments.period_id
           AND EXISTS (SELECT 1 FROM estates e
                        WHERE e.estate_id = p.estate_id
                          AND e.manager = app_user())));
CREATE POLICY estate_visitor_passes_read ON estate_visitor_passes
    FOR SELECT USING (app_moderator() OR resident = app_user() OR EXISTS (
        SELECT 1 FROM estates e
         WHERE e.estate_id = estate_visitor_passes.estate_id
           AND e.manager = app_user()));
CREATE POLICY estate_facilities_read ON estate_facilities
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM estates e
         WHERE e.estate_id = estate_facilities.estate_id
           AND e.manager = app_user()) OR EXISTS (
        SELECT 1 FROM estate_memberships m
         WHERE m.estate_id = estate_facilities.estate_id
           AND m.member = app_user()));
CREATE POLICY estate_facility_bookings_read ON estate_facility_bookings
    FOR SELECT USING (app_moderator() OR member = app_user() OR EXISTS (
        SELECT 1 FROM estate_facilities f
         WHERE f.facility_id = estate_facility_bookings.facility_id
           AND EXISTS (SELECT 1 FROM estates e
                        WHERE e.estate_id = f.estate_id
                          AND (e.manager = app_user()
                               OR EXISTS (SELECT 1 FROM estate_memberships m
                                           WHERE m.estate_id = e.estate_id
                                             AND m.member = app_user())))));
CREATE POLICY estate_notices_read ON estate_notices
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM estates e
         WHERE e.estate_id = estate_notices.estate_id
           AND e.manager = app_user()) OR EXISTS (
        SELECT 1 FROM estate_memberships m
         WHERE m.estate_id = estate_notices.estate_id
           AND m.member = app_user()));

-- --------------------------------------------------------- lifecycle -----

-- Create an estate: the caller becomes its manager. No value moves, so no
-- settlement gate.
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'invalid_name'.
CREATE OR REPLACE FUNCTION create_estate(p_name text)
RETURNS TABLE(outcome text, estate_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_id   uuid;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM users u
                    WHERE u.user_id = v_user AND u.kyc_state = 'verified') THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    IF p_name IS NULL OR char_length(p_name) < 1
       OR char_length(p_name) > 120 THEN
        RETURN QUERY SELECT 'invalid_name', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO estates (manager, name) VALUES (v_user, p_name)
    RETURNING estates.estate_id INTO v_id;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'open');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Join an open estate as a resident. A removed member rejoins through the
-- same definer (their row flips back to active with the stamp cleared).
-- Blocks do not gate membership: an estate is a community record, not a
-- pairwise surface.
-- Outcomes: 'joined' | 'forbidden' | 'kyc_required' | 'unknown_estate'
-- | 'illegal_state' | 'already_member' | 'invalid_unit_label'.
CREATE OR REPLACE FUNCTION join_estate(p_estate uuid, p_unit_label text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    estates%ROWTYPE;
    v_ms   estate_memberships%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM users u
                    WHERE u.user_id = v_user AND u.kyc_state = 'verified') THEN
        RETURN 'kyc_required';
    END IF;
    IF p_unit_label IS NOT NULL
       AND (char_length(p_unit_label) < 1
            OR char_length(p_unit_label) > 64) THEN
        RETURN 'invalid_unit_label';
    END IF;
    SELECT * INTO v_e FROM estates e
     WHERE e.estate_id = p_estate FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_estate';
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    SELECT * INTO v_ms FROM estate_memberships m
     WHERE m.estate_id = p_estate AND m.member = v_user;
    IF FOUND THEN
        IF v_ms.state = 'active' THEN
            RETURN 'already_member';
        END IF;
        -- Rejoin: the row flips back with the removal stamp cleared.
        UPDATE estate_memberships
           SET state = 'active', removed_at = NULL
         WHERE estate_id = p_estate AND member = v_user;
        UPDATE estates
           SET member_count = member_count + 1
         WHERE estate_id = p_estate;
        INSERT INTO estate_events (estate_id, actor, from_state, to_state)
        VALUES (p_estate, v_user, 'removed', 'member_rejoined');
        RETURN 'joined';
    END IF;
    INSERT INTO estate_memberships (estate_id, member, unit_label)
    VALUES (p_estate, v_user, p_unit_label);
    UPDATE estates
       SET member_count = member_count + 1
     WHERE estate_id = p_estate;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'open', 'member_joined');
    RETURN 'joined';
END $$;

-- Leave an estate: a member removes themselves. Held due payments are
-- unaffected — they resolve through collect/dispute independently of
-- membership state.
-- Outcomes: 'left' | 'forbidden' | 'unknown_estate' | 'not_a_member'
-- | 'member_removed'.
CREATE OR REPLACE FUNCTION leave_estate(p_estate uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_ms   estate_memberships%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM estates e WHERE e.estate_id = p_estate) THEN
        RETURN 'unknown_estate';
    END IF;
    SELECT * INTO v_ms FROM estate_memberships m
     WHERE m.estate_id = p_estate AND m.member = v_user FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'not_a_member';
    END IF;
    IF v_ms.state <> 'active' THEN
        RETURN 'member_removed';
    END IF;
    UPDATE estate_memberships
       SET state = 'removed', removed_at = now()
     WHERE estate_id = p_estate AND member = v_user;
    UPDATE estates
       SET member_count = member_count - 1
     WHERE estate_id = p_estate;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'active', 'member_left');
    RETURN 'left';
END $$;

-- The manager removes a member. The manager themselves is never a member
-- row to remove — the role lives on the estate, not the roster.
-- Outcomes: 'removed' | 'forbidden' | 'unknown_estate' | 'not_a_member'
-- | 'member_removed' | 'manager_cannot_be_removed'.
CREATE OR REPLACE FUNCTION remove_estate_member(p_estate uuid, p_member uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    estates%ROWTYPE;
    v_ms   estate_memberships%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_e FROM estates e
     WHERE e.estate_id = p_estate FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_estate';
    END IF;
    IF v_user <> v_e.manager THEN
        RETURN 'forbidden';
    END IF;
    IF p_member = v_e.manager THEN
        RETURN 'manager_cannot_be_removed';
    END IF;
    SELECT * INTO v_ms FROM estate_memberships m
     WHERE m.estate_id = p_estate AND m.member = p_member FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'not_a_member';
    END IF;
    IF v_ms.state <> 'active' THEN
        RETURN 'member_removed';
    END IF;
    UPDATE estate_memberships
       SET state = 'removed', removed_at = now()
     WHERE estate_id = p_estate AND member = p_member;
    UPDATE estates
       SET member_count = member_count - 1
     WHERE estate_id = p_estate;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'active', 'member_removed');
    RETURN 'removed';
END $$;

-- Close an estate: one-way. The roster freezes; held due payments still
-- resolve through collect/dispute; passes, bookings and notices stop.
-- No value moves, so no settlement gate.
-- Outcomes: 'closed' | 'forbidden' | 'unknown_estate' | 'illegal_state'.
CREATE OR REPLACE FUNCTION close_estate(p_estate uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    estates%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_e FROM estates e
     WHERE e.estate_id = p_estate FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_estate';
    END IF;
    IF v_user <> v_e.manager THEN
        RETURN 'forbidden';
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE estates
       SET state = 'closed', closed_at = now()
     WHERE estate_id = p_estate;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'open', 'closed');
    RETURN 'closed';
END $$;

-- ------------------------------------------------------------ AMD-EST-02 --

-- Open a due period: the manager names it (a bounded label like
-- '2026-12') and sets the amount — terms immutable from here. No value
-- moves, so no settlement gate.
-- Outcomes: 'created' | 'forbidden' | 'unknown_estate' | 'illegal_state'
-- | 'invalid_label' | 'invalid_amount'.
CREATE OR REPLACE FUNCTION create_due_period(
    p_estate uuid, p_label text, p_amount_minor bigint)
RETURNS TABLE(outcome text, period_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    estates%ROWTYPE;
    v_id   uuid;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_e FROM estates e
     WHERE e.estate_id = p_estate FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_estate', NULL::uuid;
        RETURN;
    END IF;
    IF v_user <> v_e.manager THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    IF p_label IS NULL OR char_length(p_label) < 1
       OR char_length(p_label) > 32 THEN
        RETURN QUERY SELECT 'invalid_label', NULL::uuid;
        RETURN;
    END IF;
    IF p_amount_minor IS NULL OR p_amount_minor <= 0
       OR p_amount_minor > 5000000 THEN
        RETURN QUERY SELECT 'invalid_amount', NULL::uuid;
        RETURN;
    END IF;
    BEGIN
        INSERT INTO estate_due_periods (estate_id, label, amount_minor)
        VALUES (p_estate, p_label, p_amount_minor)
        RETURNING estate_due_periods.period_id INTO v_id;
    EXCEPTION WHEN unique_violation THEN
        RETURN QUERY SELECT 'duplicate_period', NULL::uuid;
        RETURN;
    END;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'open', 'due_period_opened');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Pay a due: the member's wallet hold IS the payment (the AMD-PAY-12
-- reservation). One payment per member per period — a retry answers
-- 'already_paid', never a second hold.
-- Outcomes: 'paid' | 'forbidden' | 'kyc_required' | 'unknown_period'
-- | 'illegal_state' | 'not_a_member' | 'member_removed' | 'already_paid'
-- | 'wallet_unavailable' | the place_wallet_hold outcome verbatim.
CREATE OR REPLACE FUNCTION pay_estate_due(p_period uuid)
RETURNS TABLE(outcome text, payment_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    estate_due_periods%ROWTYPE;
    v_e    estates%ROWTYPE;
    v_ms   estate_memberships%ROWTYPE;
    v_wallet uuid;
    v_hold_outcome text;
    v_hold uuid;
    v_id   uuid;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM users u
                    WHERE u.user_id = v_user AND u.kyc_state = 'verified') THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_p FROM estate_due_periods p
     WHERE p.period_id = p_period FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_period', NULL::uuid;
        RETURN;
    END IF;
    IF v_p.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_e FROM estates e WHERE e.estate_id = v_p.estate_id;
    IF v_e.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_ms FROM estate_memberships m
     WHERE m.estate_id = v_p.estate_id AND m.member = v_user;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'not_a_member', NULL::uuid;
        RETURN;
    END IF;
    IF v_ms.state <> 'active' THEN
        RETURN QUERY SELECT 'member_removed', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM estate_due_payments d
                WHERE d.period_id = p_period AND d.member = v_user) THEN
        RETURN QUERY SELECT 'already_paid', NULL::uuid;
        RETURN;
    END IF;
    SELECT w.wallet_id INTO v_wallet FROM wallets w
     WHERE w.owner = v_user AND w.kind = 'user' AND w.status = 'active';
    IF v_wallet IS NULL THEN
        RETURN QUERY SELECT 'wallet_unavailable', NULL::uuid;
        RETURN;
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_hold
      FROM place_wallet_hold(v_wallet, v_p.amount_minor, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        RETURN QUERY SELECT v_hold_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO estate_due_payments (period_id, member, amount_minor, hold_id)
    VALUES (p_period, v_user, v_p.amount_minor, v_hold)
    RETURNING estate_due_payments.payment_id INTO v_id;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_p.estate_id, v_user, 'open', 'due_paid');
    RETURN QUERY SELECT 'paid', v_id;
END $$;

-- Internal: pay every held payment of one period to the manager, marking
-- each settled. Runs inside collect_due_period and the moderated release;
-- NOT granted to presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _estate_pay_held(p_period uuid, p_recipient uuid)
RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r record;
    v_member_wallet uuid;
    v_recipient_wallet uuid;
    v_balance bigint;
BEGIN
    SELECT w.wallet_id INTO v_recipient_wallet FROM wallets w
     WHERE w.owner = p_recipient AND w.kind = 'user' AND w.status = 'active';
    IF v_recipient_wallet IS NULL THEN
        RAISE EXCEPTION 'manager wallet unavailable (AMD-EST-02)';
    END IF;
    FOR r IN SELECT d.payment_id, d.member, d.amount_minor, d.hold_id
               FROM estate_due_payments d
              WHERE d.period_id = p_period AND d.state = 'held'
              ORDER BY d.created_at FOR UPDATE LOOP
        PERFORM void_wallet_hold(r.hold_id);
        SELECT w.wallet_id INTO v_member_wallet FROM wallets w
         WHERE w.owner = r.member AND w.kind = 'user' AND w.status = 'active';
        IF v_member_wallet IS NULL THEN
            RAISE EXCEPTION 'member wallet unavailable (AMD-EST-02)';
        END IF;
        SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in', 'fee_revenue')
                                 THEN e.amount_minor ELSE -e.amount_minor END), 0)
          INTO v_balance FROM wallet_entries e
         WHERE e.wallet_id = v_member_wallet;
        INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                    balance_after)
        VALUES (v_member_wallet, 'transfer_out', r.amount_minor,
                v_balance - r.amount_minor);
        SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in', 'fee_revenue')
                                 THEN e.amount_minor ELSE -e.amount_minor END), 0)
          INTO v_balance FROM wallet_entries e
         WHERE e.wallet_id = v_recipient_wallet;
        INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                    balance_after)
        VALUES (v_recipient_wallet, 'transfer_in', r.amount_minor,
                v_balance + r.amount_minor);
        UPDATE estate_due_payments
           SET state = 'settled', settled_at = now()
         WHERE payment_id = r.payment_id;
    END LOOP;
END $$;

-- Internal: pay ONE payment to the manager, marking it settled. Runs
-- inside the moderated release of a disputed payment; NOT granted to
-- presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _estate_pay_held_single(p_payment uuid, p_recipient uuid)
RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_d    estate_due_payments%ROWTYPE;
    v_member_wallet uuid;
    v_recipient_wallet uuid;
    v_balance bigint;
BEGIN
    SELECT w.wallet_id INTO v_recipient_wallet FROM wallets w
     WHERE w.owner = p_recipient AND w.kind = 'user' AND w.status = 'active';
    IF v_recipient_wallet IS NULL THEN
        RAISE EXCEPTION 'manager wallet unavailable (AMD-EST-02)';
    END IF;
    SELECT * INTO v_d FROM estate_due_payments d
     WHERE d.payment_id = p_payment FOR UPDATE;
    PERFORM void_wallet_hold(v_d.hold_id);
    SELECT w.wallet_id INTO v_member_wallet FROM wallets w
     WHERE w.owner = v_d.member AND w.kind = 'user' AND w.status = 'active';
    IF v_member_wallet IS NULL THEN
        RAISE EXCEPTION 'member wallet unavailable (AMD-EST-02)';
    END IF;
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in', 'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_member_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_member_wallet, 'transfer_out', v_d.amount_minor,
            v_balance - v_d.amount_minor);
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in', 'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_recipient_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_recipient_wallet, 'transfer_in', v_d.amount_minor,
            v_balance + v_d.amount_minor);
    UPDATE estate_due_payments
       SET state = 'settled', settled_at = now()
     WHERE payment_id = p_payment;
END $$;

-- Collect a due period: deterministic — every held payment pays to the
-- manager's wallet and the period closes. A period with nothing held
-- refuses rather than closing empty (close it by closing the estate or
-- leaving it to the stuck-period counter).
-- Outcomes: 'collected' | 'forbidden' | 'unknown_period' | 'illegal_state'
-- | 'no_held_payments'.
CREATE OR REPLACE FUNCTION collect_due_period(p_period uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    estate_due_periods%ROWTYPE;
    v_e    estates%ROWTYPE;
    v_held integer;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_p FROM estate_due_periods p
     WHERE p.period_id = p_period FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_period';
    END IF;
    SELECT * INTO v_e FROM estates e WHERE e.estate_id = v_p.estate_id;
    IF v_user <> v_e.manager THEN
        RETURN 'forbidden';
    END IF;
    IF v_p.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    SELECT count(*) INTO v_held FROM estate_due_payments d
     WHERE d.period_id = p_period AND d.state = 'held';
    IF v_held = 0 THEN
        RETURN 'no_held_payments';
    END IF;
    PERFORM _estate_pay_held(p_period, v_e.manager);
    UPDATE estate_due_periods
       SET state = 'closed', closed_at = now()
     WHERE period_id = p_period;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_p.estate_id, v_user, 'open', 'due_period_collected');
    RETURN 'collected';
END $$;

-- A member disputes their own held payment; the hold stays reserved while
-- the manager looks. No value moves here, so no settlement gate — a
-- dispute must always be available.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_payment' | 'illegal_state'.
CREATE OR REPLACE FUNCTION dispute_estate_due(p_payment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_d    estate_due_payments%ROWTYPE;
    v_p    estate_due_periods%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_d FROM estate_due_payments d
     WHERE d.payment_id = p_payment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_payment';
    END IF;
    IF v_user <> v_d.member THEN
        RETURN 'forbidden';
    END IF;
    IF v_d.state <> 'held' THEN
        RETURN 'illegal_state';
    END IF;
    SELECT * INTO v_p FROM estate_due_periods p
     WHERE p.period_id = v_d.period_id;
    UPDATE estate_due_payments
       SET state = 'disputed', disputed_at = now()
     WHERE payment_id = p_payment;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_p.estate_id, v_user, 'held', 'due_disputed');
    RETURN 'disputed';
END $$;

-- The manager resolves a disputed payment deterministically:
--   refund  — the hold is voided back to the member;
--   release — the payment pays over to the manager's wallet.
-- Outcomes: 'resolved' | 'forbidden' | 'invalid_decision'
-- | 'unknown_payment' | 'illegal_state'.
CREATE OR REPLACE FUNCTION resolve_estate_due(p_payment uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_d    estate_due_payments%ROWTYPE;
    v_p    estate_due_periods%ROWTYPE;
    v_e    estates%ROWTYPE;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_d FROM estate_due_payments d
     WHERE d.payment_id = p_payment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_payment';
    END IF;
    SELECT * INTO v_p FROM estate_due_periods p
     WHERE p.period_id = v_d.period_id;
    SELECT * INTO v_e FROM estates e WHERE e.estate_id = v_p.estate_id;
    IF v_user <> v_e.manager THEN
        RETURN 'forbidden';
    END IF;
    IF v_d.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    IF p_decision = 'refund' THEN
        PERFORM void_wallet_hold(v_d.hold_id);
        UPDATE estate_due_payments
           SET state = 'refunded', settled_at = now()
         WHERE payment_id = p_payment;
        INSERT INTO estate_events (estate_id, actor, from_state, to_state)
        VALUES (v_p.estate_id, v_user, 'disputed', 'due_refunded');
    ELSE
        PERFORM _estate_pay_held_single(p_payment, v_e.manager);
        INSERT INTO estate_events (estate_id, actor, from_state, to_state)
        VALUES (v_p.estate_id, v_user, 'disputed', 'due_released');
    END IF;
    RETURN 'resolved';
END $$;

-- ------------------------------------------------------------ AMD-EST-03 --

-- Mint a one-time visitor pass: an active resident names the visitor
-- (bounded label) and a window of at most 72 hours. The code is an
-- 8-character string from an unambiguous alphabet; only its SHA-256
-- digest is stored, so the code crosses the wire exactly once — here.
-- No value moves, so no settlement gate.
-- Outcomes: 'created' | 'forbidden' | 'unknown_estate' | 'illegal_state'
-- | 'not_a_member' | 'member_removed' | 'invalid_label'
-- | 'invalid_window'.
CREATE OR REPLACE FUNCTION create_visitor_pass(
    p_estate uuid, p_visitor_label text,
    p_valid_from timestamptz, p_valid_to timestamptz)
RETURNS TABLE(outcome text, pass_id uuid, code text)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    estates%ROWTYPE;
    v_ms   estate_memberships%ROWTYPE;
    v_id   uuid;
    v_code text;
    v_alpha text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid, NULL::text;
        RETURN;
    END IF;
    SELECT * INTO v_e FROM estates e
     WHERE e.estate_id = p_estate FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_estate', NULL::uuid, NULL::text;
        RETURN;
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid, NULL::text;
        RETURN;
    END IF;
    SELECT * INTO v_ms FROM estate_memberships m
     WHERE m.estate_id = p_estate AND m.member = v_user;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'not_a_member', NULL::uuid, NULL::text;
        RETURN;
    END IF;
    IF v_ms.state <> 'active' THEN
        RETURN QUERY SELECT 'member_removed', NULL::uuid, NULL::text;
        RETURN;
    END IF;
    IF p_visitor_label IS NULL OR char_length(p_visitor_label) < 1
       OR char_length(p_visitor_label) > 120 THEN
        RETURN QUERY SELECT 'invalid_label', NULL::uuid, NULL::text;
        RETURN;
    END IF;
    IF p_valid_from IS NULL OR p_valid_to IS NULL
       OR p_valid_to <= p_valid_from
       OR p_valid_to > p_valid_from + interval '72 hours'
       OR p_valid_to <= now() THEN
        RETURN QUERY SELECT 'invalid_window', NULL::uuid, NULL::text;
        RETURN;
    END IF;
    SELECT string_agg(substr(v_alpha, 1 + floor(random() * 32)::int, 1), '')
      INTO v_code FROM generate_series(1, 8);
    INSERT INTO estate_visitor_passes (
        estate_id, resident, visitor_label, code_digest,
        valid_from, valid_to)
    VALUES (p_estate, v_user, p_visitor_label,
            digest(v_code, 'sha256'), p_valid_from, p_valid_to)
    RETURNING estate_visitor_passes.pass_id INTO v_id;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'open', 'pass_created');
    RETURN QUERY SELECT 'created', v_id, v_code;
END $$;

-- Validate a pass at the gate: the manager checks a code against the
-- estate's active passes by digest. A match inside its window admits
-- exactly once and flips to 'used'; a match past its window flips to
-- 'expired' and refuses. No value moves, so no settlement gate.
-- Outcomes: 'admitted' | 'forbidden' | 'unknown_estate' | 'not_found'
-- | 'not_yet_valid' | 'expired' | 'already_used' | 'revoked'.
CREATE OR REPLACE FUNCTION validate_visitor_pass(p_estate uuid, p_code text)
RETURNS TABLE(outcome text, pass_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    estates%ROWTYPE;
    v_pass estate_visitor_passes%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_e FROM estates e
     WHERE e.estate_id = p_estate FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_estate', NULL::uuid;
        RETURN;
    END IF;
    IF v_user <> v_e.manager THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF p_code IS NULL OR char_length(p_code) <> 8 THEN
        RETURN QUERY SELECT 'not_found', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_pass FROM estate_visitor_passes v
     WHERE v.estate_id = p_estate
       AND v.code_digest = digest(p_code, 'sha256')
       AND v.state IN ('active', 'used', 'revoked')
     ORDER BY v.created_at DESC LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'not_found', NULL::uuid;
        RETURN;
    END IF;
    IF v_pass.state = 'used' THEN
        RETURN QUERY SELECT 'already_used', NULL::uuid;
        RETURN;
    END IF;
    IF v_pass.state = 'revoked' THEN
        RETURN QUERY SELECT 'revoked', NULL::uuid;
        RETURN;
    END IF;
    IF now() < v_pass.valid_from THEN
        -- The window has not opened yet — a distinct refusal, never a
        -- silent admission and never confused with an unknown code.
        RETURN QUERY SELECT 'not_yet_valid', NULL::uuid;
        RETURN;
    END IF;
    IF now() > v_pass.valid_to THEN
        -- Past its window the pass expires on sight — never silently
        -- accepted, never left active.
        UPDATE estate_visitor_passes
           SET state = 'expired'
         WHERE estate_visitor_passes.pass_id = v_pass.pass_id;
        RETURN QUERY SELECT 'expired', NULL::uuid;
        RETURN;
    END IF;
    UPDATE estate_visitor_passes
       SET state = 'used', used_at = now()
     WHERE estate_visitor_passes.pass_id = v_pass.pass_id;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'active', 'pass_used');
    RETURN QUERY SELECT 'admitted', v_pass.pass_id;
END $$;

-- Revoke a pass: the resident who minted it, or the manager. Active
-- passes only. No value moves, so no settlement gate.
-- Outcomes: 'revoked' | 'forbidden' | 'unknown_pass' | 'illegal_state'.
CREATE OR REPLACE FUNCTION revoke_visitor_pass(p_pass uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_pass estate_visitor_passes%ROWTYPE;
    v_e    estates%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_pass FROM estate_visitor_passes v
     WHERE v.pass_id = p_pass FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_pass';
    END IF;
    SELECT * INTO v_e FROM estates e WHERE e.estate_id = v_pass.estate_id;
    IF v_user <> v_pass.resident AND v_user <> v_e.manager THEN
        RETURN 'forbidden';
    END IF;
    IF v_pass.state <> 'active' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE estate_visitor_passes
       SET state = 'revoked', revoked_at = now()
     WHERE pass_id = p_pass;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_pass.estate_id, v_user, 'active', 'pass_revoked');
    RETURN 'revoked';
END $$;

-- ------------------------------------------------------------ AMD-EST-04 --

-- Register a bookable facility: the manager names it and sets the daily
-- capacity. No value moves, so no settlement gate.
-- Outcomes: 'created' | 'forbidden' | 'unknown_estate' | 'illegal_state'
-- | 'invalid_name' | 'invalid_capacity'.
CREATE OR REPLACE FUNCTION create_facility(
    p_estate uuid, p_name text, p_capacity smallint)
RETURNS TABLE(outcome text, facility_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    estates%ROWTYPE;
    v_id   uuid;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_e FROM estates e
     WHERE e.estate_id = p_estate FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_estate', NULL::uuid;
        RETURN;
    END IF;
    IF v_user <> v_e.manager THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    IF p_name IS NULL OR char_length(p_name) < 1
       OR char_length(p_name) > 120 THEN
        RETURN QUERY SELECT 'invalid_name', NULL::uuid;
        RETURN;
    END IF;
    IF p_capacity IS NULL OR p_capacity < 1 OR p_capacity > 500 THEN
        RETURN QUERY SELECT 'invalid_capacity', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO estate_facilities (estate_id, name, capacity)
    VALUES (p_estate, p_name, p_capacity)
    RETURNING estate_facilities.facility_id INTO v_id;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'open', 'facility_registered');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Close a facility: existing bookings are unaffected (they complete or
-- cancel on their own clocks).
-- Outcomes: 'closed' | 'forbidden' | 'unknown_facility' | 'illegal_state'.
CREATE OR REPLACE FUNCTION close_facility(p_facility uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_f    estate_facilities%ROWTYPE;
    v_e    estates%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_f FROM estate_facilities f
     WHERE f.facility_id = p_facility FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_facility';
    END IF;
    SELECT * INTO v_e FROM estates e WHERE e.estate_id = v_f.estate_id;
    IF v_user <> v_e.manager THEN
        RETURN 'forbidden';
    END IF;
    IF v_f.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE estate_facilities
       SET state = 'closed', closed_at = now()
     WHERE facility_id = p_facility;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_f.estate_id, v_user, 'open', 'facility_closed');
    RETURN 'closed';
END $$;

-- Book a facility for a slot date: an active member, at most 30 days out,
-- one booking per member per facility per day, capped by the facility's
-- daily capacity. No payment rides bookings in v1 — no settlement gate.
-- Outcomes: 'booked' | 'forbidden' | 'unknown_facility' | 'illegal_state'
-- | 'not_a_member' | 'member_removed' | 'invalid_date' | 'facility_full'
-- | 'already_booked'.
CREATE OR REPLACE FUNCTION book_facility(p_facility uuid, p_slot_date date)
RETURNS TABLE(outcome text, booking_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_f    estate_facilities%ROWTYPE;
    v_ms   estate_memberships%ROWTYPE;
    v_e    estates%ROWTYPE;
    v_taken integer;
    v_id   uuid;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_f FROM estate_facilities f
     WHERE f.facility_id = p_facility FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_facility', NULL::uuid;
        RETURN;
    END IF;
    IF v_f.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_e FROM estates e WHERE e.estate_id = v_f.estate_id;
    IF v_e.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_ms FROM estate_memberships m
     WHERE m.estate_id = v_f.estate_id AND m.member = v_user;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'not_a_member', NULL::uuid;
        RETURN;
    END IF;
    IF v_ms.state <> 'active' THEN
        RETURN QUERY SELECT 'member_removed', NULL::uuid;
        RETURN;
    END IF;
    IF p_slot_date IS NULL OR p_slot_date < current_date
       OR p_slot_date > current_date + 30 THEN
        RETURN QUERY SELECT 'invalid_date', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM estate_facility_bookings b
                WHERE b.facility_id = p_facility
                  AND b.slot_date = p_slot_date
                  AND b.member = v_user AND b.state = 'booked') THEN
        RETURN QUERY SELECT 'already_booked', NULL::uuid;
        RETURN;
    END IF;
    SELECT count(*) INTO v_taken FROM estate_facility_bookings b
     WHERE b.facility_id = p_facility AND b.slot_date = p_slot_date
       AND b.state = 'booked';
    IF v_taken >= v_f.capacity THEN
        RETURN QUERY SELECT 'facility_full', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO estate_facility_bookings (facility_id, member, slot_date)
    VALUES (p_facility, v_user, p_slot_date)
    RETURNING estate_facility_bookings.booking_id INTO v_id;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_f.estate_id, v_user, 'open', 'facility_booked');
    RETURN QUERY SELECT 'booked', v_id;
END $$;

-- Cancel a booking: the booking member or the manager; future bookings
-- only (past bookings complete on the janitor's clock).
-- Outcomes: 'cancelled' | 'forbidden' | 'unknown_booking'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION cancel_facility_booking(p_booking uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_b    estate_facility_bookings%ROWTYPE;
    v_f    estate_facilities%ROWTYPE;
    v_e    estates%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_b FROM estate_facility_bookings b
     WHERE b.booking_id = p_booking FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_booking';
    END IF;
    SELECT * INTO v_f FROM estate_facilities f
     WHERE f.facility_id = v_b.facility_id;
    SELECT * INTO v_e FROM estates e WHERE e.estate_id = v_f.estate_id;
    IF v_user <> v_b.member AND v_user <> v_e.manager THEN
        RETURN 'forbidden';
    END IF;
    IF v_b.state <> 'booked' OR v_b.slot_date < current_date THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE estate_facility_bookings
       SET state = 'cancelled', cancelled_at = now()
     WHERE booking_id = p_booking;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_f.estate_id, v_user, 'booked', 'booking_cancelled');
    RETURN 'cancelled';
END $$;

-- ------------------------------------------------------------ AMD-EST-05 --

-- Post a notice: the manager speaks to the roster. The body is bounded
-- plain text — rendered as text only, never markup. No value moves, so
-- no settlement gate.
-- Outcomes: 'posted' | 'forbidden' | 'unknown_estate' | 'illegal_state'
-- | 'invalid_body'.
CREATE OR REPLACE FUNCTION post_estate_notice(p_estate uuid, p_body text)
RETURNS TABLE(outcome text, notice_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    estates%ROWTYPE;
    v_id   uuid;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_e FROM estates e
     WHERE e.estate_id = p_estate FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_estate', NULL::uuid;
        RETURN;
    END IF;
    IF v_user <> v_e.manager THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    IF p_body IS NULL OR char_length(p_body) < 1
       OR char_length(p_body) > 2000 THEN
        RETURN QUERY SELECT 'invalid_body', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO estate_notices (estate_id, author, body)
    VALUES (p_estate, v_user, p_body)
    RETURNING estate_notices.notice_id INTO v_id;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (p_estate, v_user, 'open', 'notice_posted');
    RETURN QUERY SELECT 'posted', v_id;
END $$;

-- Withdraw a notice: the manager pulls a live notice; the row stays —
-- notices are append-only.
-- Outcomes: 'withdrawn' | 'forbidden' | 'unknown_notice'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION withdraw_estate_notice(p_notice uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_n    estate_notices%ROWTYPE;
    v_e    estates%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_n FROM estate_notices n
     WHERE n.notice_id = p_notice FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_notice';
    END IF;
    SELECT * INTO v_e FROM estates e WHERE e.estate_id = v_n.estate_id;
    IF v_user <> v_e.manager THEN
        RETURN 'forbidden';
    END IF;
    IF v_n.state <> 'live' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE estate_notices
       SET state = 'withdrawn', withdrawn_at = now()
     WHERE notice_id = p_notice;
    INSERT INTO estate_events (estate_id, actor, from_state, to_state)
    VALUES (v_n.estate_id, v_user, 'live', 'notice_withdrawn');
    RETURN 'withdrawn';
END $$;

-- ------------------------------------------------------------ AMD-EST-06 --

-- The lifecycle clocks: passes past their window expire (a gate tablet
-- never shows a dead code as live — expiry is janitor-driven, and
-- validate expires on sight as well), and bookings past their slot date
-- complete. The expirer refuses to run without the settlement gate —
-- housekeeping is operator-gated everywhere. Returns the number of rows
-- moved.
CREATE OR REPLACE FUNCTION expire_stale_estate_rows()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-EST-06)';
    END IF;
    FOR r IN
        SELECT v.pass_id, v.estate_id FROM estate_visitor_passes v
         WHERE v.state = 'active' AND v.valid_to < now()
    LOOP
        UPDATE estate_visitor_passes
           SET state = 'expired'
         WHERE pass_id = r.pass_id;
        INSERT INTO estate_events (estate_id, actor, from_state, to_state)
        VALUES (r.estate_id, NULL, 'active', 'pass_expired');
        n := n + 1;
    END LOOP;
    FOR r IN
        SELECT b.booking_id, f.estate_id
          FROM estate_facility_bookings b
          JOIN estate_facilities f ON f.facility_id = b.facility_id
         WHERE b.state = 'booked' AND b.slot_date < current_date
    LOOP
        UPDATE estate_facility_bookings
           SET state = 'completed'
         WHERE booking_id = r.booking_id;
        INSERT INTO estate_events (estate_id, actor, from_state, to_state)
        VALUES (r.estate_id, NULL, 'booked', 'booking_completed');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- The estates surface joins the export. Due payments and pass rows are
-- financial/operational records — they survive account deletion tied
-- to the tombstone, exactly like transfers, orders, swaps, bookings
-- and savings (AMD-PAY-09/14).
CREATE OR REPLACE FUNCTION dsar_export(uid uuid) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
    SELECT jsonb_build_object(
        'user', (SELECT jsonb_build_object(
                        'userId', u.user_id, 'createdAt', u.created_at,
                        'birthYear', u.birth_year, 'ageDeclaredAt', u.age_declared_at,
                        'kycReviewRequestedAt', u.kyc_review_requested_at,
                        'invisible', u.invisible)
                   FROM users u WHERE u.user_id = uid),
        'identity', (SELECT jsonb_build_object(
                        'handle', i.handle, 'displayName', COALESCE(i.display_name, i.handle),
                        'bio', i.bio, 'photoUrl', i.photo_url, 'updatedAt', i.updated_at)
                       FROM user_identities i WHERE i.user_id = uid),
        'interests', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'nodeId', p.node_id, 'weight', p.weight) ORDER BY p.node_id)
                       FROM profile_interests p WHERE p.user_id = uid), '[]'::jsonb),
        'pairs', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'pairId', m.pair_id, 'state', m.state,
                        'openedAt', m.opened_at, 'closedAt', m.closed_at,
                        'closeReason', CASE WHEN m.close_reason = 'declined' THEN 'expired'
                                            ELSE m.close_reason END)
                       ORDER BY m.opened_at DESC NULLS LAST)
                       FROM matches m
                       WHERE uid IN (m.user_lo, m.user_hi)
                         AND (m.close_reason IS NULL OR m.close_reason <> 'blocked')),
                       '[]'::jsonb),
        'ledgerActions', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'pairId', l.pair_id, 'from', l.from_state, 'to', l.to_state, 'at', l.at)
                       ORDER BY l.at)
                       FROM consent_ledger l WHERE l.actor = uid), '[]'::jsonb),
        'blocksFiled', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'blocked', b.blocked, 'at', b.created_at) ORDER BY b.created_at)
                       FROM blocks b WHERE b.blocker = uid), '[]'::jsonb),
        'reportsFiled', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'reportId', r.report_id, 'category', r.category,
                        'reason', r.reason, 'details', r.details,
                        'createdAt', r.created_at, 'status', r.status) ORDER BY r.created_at)
                       FROM reports r WHERE r.reporter = uid), '[]'::jsonb),
        'dataProcessingConsents', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'purpose', d.purpose, 'scope', d.scope,
                        'policyVersion', d.policy_version, 'grantedAt', d.granted_at,
                        'withdrawnAt', d.withdrawn_at) ORDER BY d.purpose)
                       FROM data_processing_consents d WHERE d.user_id = uid), '[]'::jsonb),
        'transfers', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'transferId', t.transfer_id,
                        'pairId', t.pair_id,
                        'role', CASE WHEN t.sender = uid THEN 'sender' ELSE 'recipient' END,
                        'counterparty', CASE WHEN t.sender = uid THEN t.recipient ELSE t.sender END,
                        'amountMinor', t.amount_minor,
                        'feeMinor', t.fee_minor,
                        'currency', t.currency,
                        'state', t.state,
                        'proposedAt', t.proposed_at,
                        'expiresAt', t.expires_at,
                        'resolvedOutcome', t.resolved_outcome,
                        'updatedAt', t.updated_at,
                        'events', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'event', e.event, 'actor', e.actor,
                                'detail', e.detail, 'at', e.at) ORDER BY e.at)
                            FROM transfer_events e
                            WHERE e.transfer_id = t.transfer_id), '[]'::jsonb))
                       ORDER BY t.proposed_at DESC)
                       FROM transfers t WHERE uid IN (t.sender, t.recipient)),
                       '[]'::jsonb),
        'wallets', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'walletId', w.wallet_id,
                        'currency', w.currency,
                        'status', w.status,
                        'createdAt', w.created_at,
                        'entries', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'kind', e.kind,
                                'amountMinor', e.amount_minor,
                                'balanceAfter', e.balance_after,
                                'transferId', e.transfer_id,
                                'at', e.at) ORDER BY e.entry_id)
                            FROM wallet_entries e
                            WHERE e.wallet_id = w.wallet_id), '[]'::jsonb),
                        'holds', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'holdId', h.hold_id,
                                'amountMinor', h.amount_minor,
                                'state', h.state,
                                'transferId', h.transfer_id,
                                'createdAt', h.created_at,
                                'resolvedAt', h.resolved_at) ORDER BY h.created_at)
                            FROM wallet_holds h
                            WHERE h.wallet_id = w.wallet_id), '[]'::jsonb),
                        'withdrawals', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'requestId', r.request_id,
                                'amountMinor', r.amount_minor,
                                'state', r.state,
                                'destinationRef', r.destination_ref,
                                'createdAt', r.created_at,
                                'resolvedAt', r.resolved_at) ORDER BY r.created_at)
                            FROM withdrawal_requests r
                            WHERE r.wallet_id = w.wallet_id), '[]'::jsonb))
                       ORDER BY w.created_at)
                       FROM wallets w WHERE w.owner = uid),
                       '[]'::jsonb),
        'swaps', jsonb_build_object(
            'listings', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                            'swapListingId', l.swap_listing_id,
                            'haveCategory', l.have_category,
                            'wantCategories', l.want_categories,
                            'valueEstimateMinor', l.value_estimate_minor,
                            'currency', l.currency,
                            'market', l.market,
                            'state', l.state,
                            'createdAt', l.created_at,
                            'closedAt', l.closed_at) ORDER BY l.created_at)
                           FROM swap_listings l WHERE l.owner = uid), '[]'::jsonb),
            'agreements', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                            'agreementId', a.agreement_id,
                            'role', CASE WHEN a.proposer = uid THEN 'proposer'
                                         ELSE 'counterparty' END,
                            'counterparty', CASE WHEN a.proposer = uid
                                                 THEN a.counterparty
                                                 ELSE a.proposer END,
                            'proposerListing', a.proposer_listing,
                            'counterpartyListing', a.counterparty_listing,
                            'balanceMinor', a.balance_minor,
                            'requiresBond', a.requires_bond,
                            'state', a.state,
                            'createdAt', a.created_at,
                            'decidedAt', a.decided_at,
                            'disputedAt', a.disputed_at,
                            'completedAt', a.completed_at) ORDER BY a.created_at)
                           FROM swap_agreements a
                           WHERE uid IN (a.proposer, a.counterparty)), '[]'::jsonb)),
        'services', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'bookingId', b.booking_id,
                        'listingId', b.listing_id,
                        'role', CASE WHEN b.customer = uid THEN 'customer'
                                     ELSE 'provider' END,
                        'counterparty', CASE WHEN b.customer = uid
                                             THEN b.provider
                                             ELSE b.customer END,
                        'agreedMinor', b.agreed_minor,
                        'currency', b.currency,
                        'milestones', b.milestones,
                        'state', b.state,
                        'createdAt', b.created_at,
                        'startedAt', b.started_at,
                        'disputedAt', b.disputed_at,
                        'completedAt', b.completed_at,
                        'cancelledAt', b.cancelled_at) ORDER BY b.created_at)
                       FROM service_bookings b
                       WHERE uid IN (b.customer, b.provider)), '[]'::jsonb),
        'savings', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'circleId', c.circle_id,
                        'role', CASE WHEN c.creator = uid THEN 'creator'
                                     ELSE 'member' END,
                        'slot', m.slot,
                        'memberState', m.state,
                        'contributionMinor', c.contribution_minor,
                        'currency', c.currency,
                        'cadence', c.cadence,
                        'capacity', c.capacity,
                        'memberCount', c.member_count,
                        'currentRound', c.current_round,
                        'state', c.state,
                        'createdAt', c.created_at,
                        'startedAt', c.started_at,
                        'disputedAt', c.disputed_at,
                        'completedAt', c.completed_at,
                        'cancelledAt', c.cancelled_at,
                        'contributions', COALESCE((
                            SELECT jsonb_agg(jsonb_build_object(
                                'roundNo', ct.round_no,
                                'amountMinor', ct.amount_minor,
                                'state', ct.state,
                                'createdAt', ct.created_at,
                                'settledAt', ct.settled_at) ORDER BY ct.round_no)
                            FROM savings_contributions ct
                            WHERE ct.circle_id = c.circle_id
                              AND ct.member = uid), '[]'::jsonb))
                       ORDER BY c.created_at)
                       FROM savings_circles c
                       JOIN savings_memberships m
                         ON m.circle_id = c.circle_id AND m.member = uid),
                       '[]'::jsonb),
        'estates', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'estateId', e.estate_id,
                        'role', CASE WHEN e.manager = uid THEN 'manager'
                                     ELSE 'resident' END,
                        'unitLabel', m.unit_label,
                        'memberState', m.state,
                        'joinedAt', m.joined_at,
                        'dues', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'periodLabel', p.label,
                                'amountMinor', d.amount_minor,
                                'state', d.state,
                                'createdAt', d.created_at,
                                'settledAt', d.settled_at) ORDER BY d.created_at)
                            FROM estate_due_payments d
                            JOIN estate_due_periods p
                              ON p.period_id = d.period_id
                           WHERE p.estate_id = e.estate_id
                             AND d.member = uid), '[]'::jsonb),
                        'passes', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'visitorLabel', v.visitor_label,
                                'state', v.state,
                                'validFrom', v.valid_from,
                                'validTo', v.valid_to) ORDER BY v.created_at)
                            FROM estate_visitor_passes v
                           WHERE v.estate_id = e.estate_id
                             AND v.resident = uid), '[]'::jsonb))
                    ORDER BY e.created_at)
               FROM estates e
               LEFT JOIN estate_memberships m
                 ON m.estate_id = e.estate_id AND m.member = uid
              WHERE e.manager = uid OR EXISTS (
                    SELECT 1 FROM estate_memberships m2
                     WHERE m2.estate_id = e.estate_id
                       AND m2.member = uid)), '[]'::jsonb),
        'onboardingApplications', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'applicationId', a.application_id,
                        'kind', a.kind,
                        'payload', a.payload,
                        'status', a.status,
                        'requestedAt', a.requested_at,
                        'decidedAt', a.decided_at,
                        'decisionReason', a.decision_reason) ORDER BY a.requested_at)
                       FROM onboarding_applications a
                       WHERE a.applicant = uid), '[]'::jsonb),
        'kycSessions', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'sessionId', s.session_id,
                        'state', s.state,
                        'credentialKind', s.credential_kind,
                        'over18', s.over_18,
                        'credentialValid', s.credential_valid,
                        'authenticityScore', s.authenticity_score,
                        'livenessScore', s.liveness_score,
                        'issuedAt', s.issued_at,
                        'decidedAt', s.decided_at) ORDER BY s.issued_at)
                       FROM kyc_sessions s
                       WHERE s.applicant = uid), '[]'::jsonb),
        -- AMD-WA-05: the WhatsApp channel — the member's own opt-in row
        -- (full phone: this is their export) and the event history.
        -- Inbound receipts are keyword-only by construction and are not
        -- enumerated here; deliveries are operational, not member data.
        'whatsapp', (SELECT jsonb_build_object(
                        'state', w.state,
                        'phone', w.phone_e164,
                        'linkedAt', w.linked_at,
                        'verifiedAt', w.verified_at,
                        'stoppedAt', w.stopped_at,
                        'events', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'event', e.event, 'at', e.at) ORDER BY e.at)
                            FROM whatsapp_opt_in_events e
                            WHERE e.user_id = w.user_id), '[]'::jsonb))
                       FROM whatsapp_opt_ins w WHERE w.user_id = uid)
    )
$$;

-- The estate dues queues join reconciliation — the AMD-ESC-02
-- visibility discipline applied to community money.
CREATE OR REPLACE FUNCTION wallet_reconciliation()
RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    IF NOT app_moderator() THEN
        RETURN jsonb_build_object('error', 'forbidden');
    END IF;
    RETURN jsonb_build_object(
        'walletsChecked', (SELECT count(*) FROM wallets),
        'balanceMismatches', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                'walletId', x.wallet_id, 'derived', x.derived, 'lastBalanceAfter', x.last_after))
            FROM (
                SELECT w.wallet_id,
                       COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in', 'fee_revenue')
                                        THEN e.amount_minor ELSE -e.amount_minor END), 0) AS derived,
                       (SELECT e2.balance_after FROM wallet_entries e2
                         WHERE e2.wallet_id = w.wallet_id
                         ORDER BY e2.entry_id DESC LIMIT 1) AS last_after
                  FROM wallets w
                  LEFT JOIN wallet_entries e ON e.wallet_id = w.wallet_id
                 GROUP BY w.wallet_id
            ) x
            WHERE x.derived <> COALESCE(x.last_after, 0)), '[]'::jsonb),
        'platformFeeDelta', (
            SELECT COALESCE(sum(CASE WHEN e.kind = 'fee_revenue' THEN e.amount_minor
                                     WHEN e.kind = 'fee_charge' THEN -e.amount_minor
                                     ELSE 0 END), 0)
              FROM wallet_entries e),
        'stuckHolds', (SELECT count(*) FROM wallet_holds h
                        WHERE h.state = 'pending'
                          AND h.created_at < now() - interval '24 hours'),
        'openWithdrawals', (SELECT count(*) FROM withdrawal_requests r
                             WHERE r.state IN ('requested', 'processing')),
        'openRiskSignals', (SELECT count(*) FROM rail_risk_signals s
                             WHERE s.state = 'open'),
        'pendingCreditApprovals', (SELECT count(*) FROM wallet_credit_approvals c
                                    WHERE c.state = 'pending'),
        'openEscrowDisputes', (SELECT count(*) FROM escrow_agreements a
                                WHERE a.state = 'disputed'),
        'oldestEscrowDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(a.disputed_at))::bigint
                                  FROM escrow_agreements a
                                 WHERE a.state = 'disputed'), 0),
        'pendingEscrowResolveApprovals', (SELECT count(*) FROM escrow_resolve_approvals ap
                                           WHERE ap.state = 'pending'),
        'stuckEscrows', (SELECT count(*) FROM escrow_agreements a
                          WHERE a.state = 'active'
                            AND a.created_at < now() - interval '30 days'),
        'openSwapDisputes', (SELECT count(*) FROM swap_agreements a
                              WHERE a.state = 'disputed'),
        'oldestSwapDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(a.disputed_at))::bigint
                                  FROM swap_agreements a
                                 WHERE a.state = 'disputed'), 0),
        'stuckSwaps', (SELECT count(*) FROM swap_agreements a
                        WHERE a.state = 'accepted'
                          AND a.decided_at < now() - interval '7 days')
        ,
        'openServiceDisputes', (SELECT count(*) FROM service_bookings b
                                 WHERE b.state = 'disputed'),
        'oldestServiceDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(b.disputed_at))::bigint
                                  FROM service_bookings b
                                 WHERE b.state = 'disputed'), 0),
        'stuckServices', (SELECT count(*) FROM service_bookings b
                           WHERE b.state = 'accepted'
                             AND b.created_at < now() - interval '7 days')
        ,
        'openSavingsDisputes', (SELECT count(*) FROM savings_circles c
                                 WHERE c.state = 'disputed'),
        'oldestSavingsDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(c.disputed_at))::bigint
                                  FROM savings_circles c
                                 WHERE c.state = 'disputed'), 0),
        'stuckSavingsRounds', (SELECT count(*) FROM savings_circles c
                                WHERE c.state = 'active'
                                  AND c.round_opened_at < now() - CASE c.cadence
                                      WHEN 'weekly' THEN interval '7 days'
                                      ELSE interval '31 days' END)
        ,
        'openEstateDueDisputes', (SELECT count(*) FROM estate_due_payments d
                                   WHERE d.state = 'disputed'),
        'oldestEstateDueDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(d.disputed_at))::bigint
                                  FROM estate_due_payments d
                                 WHERE d.state = 'disputed'), 0),
        'stuckEstateDuePeriods', (SELECT count(*) FROM estate_due_periods p
                                   WHERE p.state = 'open'
                                     AND p.created_at < now() - interval '45 days')
    );
END $$;

-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON estates, estate_memberships, estate_events,
                estate_due_periods, estate_due_payments,
                estate_visitor_passes, estate_facilities,
                estate_facility_bookings, estate_notices TO presence_app;
GRANT EXECUTE ON FUNCTION create_estate(text) TO presence_app;
GRANT EXECUTE ON FUNCTION join_estate(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION leave_estate(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION remove_estate_member(uuid, uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION close_estate(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION create_due_period(uuid, text, bigint) TO presence_app;
GRANT EXECUTE ON FUNCTION pay_estate_due(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION collect_due_period(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_estate_due(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_estate_due(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION create_visitor_pass(uuid, text, timestamptz, timestamptz) TO presence_app;
GRANT EXECUTE ON FUNCTION validate_visitor_pass(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION revoke_visitor_pass(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION create_facility(uuid, text, smallint) TO presence_app;
GRANT EXECUTE ON FUNCTION close_facility(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION book_facility(uuid, date) TO presence_app;
GRANT EXECUTE ON FUNCTION cancel_facility_booking(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION post_estate_notice(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION withdraw_estate_notice(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_estate_rows() TO presence_app;

COMMIT;
