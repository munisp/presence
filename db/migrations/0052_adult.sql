-- Batch 82 — the adult vertical (SRS Addendum 001, AMD-ADT-01..06).
--
-- The LAST of the twelve expansion verticals (b71): adult services
-- adjacent to dating — the second default-OFF opt-in after
-- investments, and the strictest surface on the platform. A verified
-- adult member who has explicitly enabled the vertical lists as a
-- provider — a governed category, a rate and a slot length, and NO
-- free text of any kind — and another verified, opted-in adult books
-- a slot: the FULL rate moves into an AMD-INN-03 single-milestone
-- escrow inside the booking call (the escrow IS the session), the
-- provider confirms the booking, and the client completes it after
-- the session; the single release completes the escrow and the
-- session together. A dispute freezes the escrow for platform
-- moderation — the AMD-ESC-01 four-eyes gate applies unchanged above
-- the pinned threshold — and the lifecycle clocks decline a ghosted
-- booking whose slot has passed and escalate a confirmed session
-- with no completion 72 hours past its slot.
--
-- The opt-in posture is structural, not cosmetic (AMD-ADT-02): the
-- catalogue row (0041) marks adult requires_kyc AND requires_adult
-- with default_enabled FALSE — and the definers re-prove KYC, age
-- AND the explicit opt-in at use, on BOTH sides at booking; the
-- directory itself is RLS-invisible to any member who has not
-- explicitly opted in. The surface is privacy-hardened by schema
-- (AMD-VXT-03 carried one step further than health): there is no
-- headline, no description, no notes column ANYWHERE — a listing is
-- governed vocabulary, a rate and a duration; a booking is a
-- timestamp. Nothing on the surface feeds matching, discovery or
-- the interest graph.
--
-- Out of scope by design: no explicit content of any kind, no
-- media, no chat, no reviews or ratings, no free-text search, no
-- geo-targeting on the directory, and no platform fee (the provider
-- receives the full rate). Value moves exclusively through the
-- AMD-PAY-12 hold and the AMD-PAY-11 ledger — no new value
-- machinery.
--
-- AMD-ADT-01: the provider directory is append-only and the terms are
--             immutable — a listing is created active and may only
--             deactivate, never delete; deactivating stops new
--             bookings but never strands a live session. One ACTIVE
--             listing per provider (a deactivated listing frees
--             re-listing), DB-enforced. The category vocabulary is
--             governed; there is NO free text on a listing at all.
-- AMD-ADT-02: the session IS the escrow — and it is privacy-hardened
--             by schema: adult_sessions carries the parties, the rate
--             snapshot, the slot and the escrow back-reference — and
--             NO free text of any kind. book_adult_session composes
--             create_escrow with the listing's rate as its single
--             milestone, atomically, settlement-gated, re-proving
--             KYC, age AND the default-OFF opt-in on BOTH sides.
-- AMD-ADT-03: the session cadence. The provider confirms a requested
--             booking (stopping the ghost clock — confirming moves no
--             value and is deliberately NOT settlement-gated); the
--             client completes a confirmed session after it happens
--             (delegating to release_escrow_milestone); the provider
--             declines a requested booking — the escrow walks active
--             -> disputed -> refunded inside the call, so the money
--             always comes home (value moves, so declining IS
--             settlement-gated).
-- AMD-ADT-04: disputes and resolution. Either party disputes a live
--             session (always available — never gated); moderation
--             resolves by delegating to resolve_escrow, so the
--             AMD-ESC-01 four-eyes gate applies unchanged above
--             1,000,000 minor of remaining value; the AMD-ADT
--             propagation block inside resolve_escrow resolves the
--             session identically on the direct and the approved
--             paths — refund cancels, release completes.
-- AMD-ADT-05: the lifecycle clocks. expire_stale_adult_sessions
--             refuses to run without the settlement gate (RAISE —
--             housekeeping is operator-gated); a requested session
--             whose slot has passed walks the escrow active ->
--             disputed -> refunded and is declined by the clock; a
--             confirmed session 72 hours past its slot escalates to
--             disputed, the escrow escalating with it.
-- AMD-ADT-06: auditability. adult_log is append-only; the adult
--             surface joins the DSAR export ('adult' key — booking
--             metadata only: by design there is no adult content to
--             export) and reconciliation gains openAdultDisputes,
--             oldestAdultDisputeSeconds and stuckAdultSessions.
--
-- The catalogue row already exists (0041, sort 200 — KYC, 18+,
-- default-OFF opt-in); this migration lands the surface behind it.

BEGIN;

-- ------------------------------------------------------------ AMD-ADT-01 --

-- Privacy-hardened BY SCHEMA (AMD-VXT-03): the listing carries the
-- provider, a governed category, a rate and a slot length — and NO
-- free text of any kind. There is no headline, no description, no
-- notes column anywhere; a listing is vocabulary, a rate and a
-- duration.
CREATE TABLE adult_providers (
    provider_id  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider     uuid NOT NULL REFERENCES users (user_id),
    category     text NOT NULL CHECK (category IN
                     ('companionship', 'massage_wellness',
                      'entertainment', 'other')),
    rate_minor   bigint NOT NULL CHECK (rate_minor BETWEEN 1 AND 2000000),
    slot_minutes smallint NOT NULL CHECK (slot_minutes BETWEEN 30 AND 240),
    currency     text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state        text NOT NULL DEFAULT 'active'
                 CHECK (state IN ('active', 'inactive')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    deactivated_at timestamptz
);
-- One ACTIVE listing per provider; a deactivated listing frees
-- re-listing.
CREATE UNIQUE INDEX adult_providers_live_idx
    ON adult_providers (provider)
    WHERE state = 'active';
CREATE INDEX adult_providers_provider_idx ON adult_providers (provider);
CREATE INDEX adult_providers_active_idx ON adult_providers (created_at)
    WHERE state = 'active';

-- ------------------------------------------------------------ AMD-ADT-02 --

-- The session carries the parties, the rate snapshot, the slot and
-- the escrow — and NO free text of any kind; the only content of a
-- booking is a timestamp.
CREATE TABLE adult_sessions (
    session_id   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_id  uuid NOT NULL REFERENCES adult_providers (provider_id),
    client       uuid NOT NULL REFERENCES users (user_id),
    agreed_minor bigint NOT NULL CHECK (agreed_minor > 0),
    slot_start   timestamptz NOT NULL,
    slot_minutes smallint NOT NULL CHECK (slot_minutes BETWEEN 30 AND 240),
    escrow_id    uuid NOT NULL UNIQUE REFERENCES escrow_agreements (escrow_id),
    state        text NOT NULL DEFAULT 'requested'
                 CHECK (state IN ('requested', 'confirmed', 'completed',
                                  'declined', 'cancelled', 'disputed')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    confirmed_at timestamptz,
    declined_at  timestamptz,
    disputed_at  timestamptz,
    completed_at timestamptz,
    cancelled_at timestamptz
);
-- One live session per client per provider; a closed-out booking
-- frees re-booking.
CREATE UNIQUE INDEX adult_sessions_live_idx
    ON adult_sessions (provider_id, client)
    WHERE state IN ('requested', 'confirmed', 'disputed');
CREATE INDEX adult_sessions_provider_idx
    ON adult_sessions (provider_id);
CREATE INDEX adult_sessions_client_idx
    ON adult_sessions (client);

-- ------------------------------------------------------------ AMD-ADT-06 --

CREATE TABLE adult_log (
    entry_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    provider_id   uuid NOT NULL REFERENCES adult_providers (provider_id),
    session_id    uuid REFERENCES adult_sessions (session_id),
    actor         uuid REFERENCES users (user_id),
    from_state    text,
    to_state      text NOT NULL,
    at            timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX adult_log_provider_idx ON adult_log (provider_id);
CREATE INDEX adult_log_session_idx ON adult_log (session_id)
    WHERE session_id IS NOT NULL;

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION adult_providers_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'adult_providers is append-only (AMD-ADT-01)';
    END IF;
    IF NEW.provider <> OLD.provider
       OR NEW.category <> OLD.category
       OR NEW.rate_minor <> OLD.rate_minor
       OR NEW.slot_minutes <> OLD.slot_minutes
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'provider terms are immutable (AMD-ADT-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.deactivated_at IS DISTINCT FROM OLD.deactivated_at THEN
            RAISE EXCEPTION 'same-state provider update moves no stamps (AMD-ADT-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'active' AND NEW.state = 'inactive') THEN
        RAISE EXCEPTION 'illegal provider transition % -> % (AMD-ADT-01)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'inactive' AND NEW.deactivated_at IS NULL THEN
        RAISE EXCEPTION 'inactive provider requires deactivated_at (AMD-ADT-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER adult_providers_guard
    BEFORE UPDATE OR DELETE ON adult_providers
    FOR EACH ROW EXECUTE FUNCTION adult_providers_guard();

CREATE OR REPLACE FUNCTION adult_sessions_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'adult_sessions is append-only (AMD-ADT-02)';
    END IF;
    IF NEW.provider_id <> OLD.provider_id
       OR NEW.client <> OLD.client
       OR NEW.agreed_minor <> OLD.agreed_minor
       OR NEW.slot_start <> OLD.slot_start
       OR NEW.slot_minutes <> OLD.slot_minutes
       OR NEW.escrow_id <> OLD.escrow_id
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'session terms are immutable (AMD-ADT-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.confirmed_at IS DISTINCT FROM OLD.confirmed_at
           OR NEW.declined_at IS DISTINCT FROM OLD.declined_at
           OR NEW.disputed_at IS DISTINCT FROM OLD.disputed_at
           OR NEW.completed_at IS DISTINCT FROM OLD.completed_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at THEN
            RAISE EXCEPTION 'same-state session update moves no stamps (AMD-ADT-02)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'requested'
             AND NEW.state IN ('confirmed', 'declined', 'disputed'))
            OR (OLD.state = 'confirmed'
                AND NEW.state IN ('completed', 'disputed'))
            OR (OLD.state = 'disputed'
                AND NEW.state IN ('completed', 'cancelled'))) THEN
        RAISE EXCEPTION 'illegal session transition % -> % (AMD-ADT-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'confirmed' AND NEW.confirmed_at IS NULL THEN
        RAISE EXCEPTION 'confirmed session requires confirmed_at (AMD-ADT-03)';
    END IF;
    IF NEW.state = 'declined' AND NEW.declined_at IS NULL THEN
        RAISE EXCEPTION 'declined session requires declined_at (AMD-ADT-03)';
    END IF;
    IF NEW.state = 'disputed' AND NEW.disputed_at IS NULL THEN
        RAISE EXCEPTION 'disputed session requires disputed_at (AMD-ADT-04)';
    END IF;
    IF NEW.state = 'completed' AND NEW.completed_at IS NULL THEN
        RAISE EXCEPTION 'completed session requires completed_at (AMD-ADT-03)';
    END IF;
    IF NEW.state = 'cancelled' AND NEW.cancelled_at IS NULL THEN
        RAISE EXCEPTION 'cancelled session requires cancelled_at (AMD-ADT-04)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER adult_sessions_guard
    BEFORE UPDATE OR DELETE ON adult_sessions
    FOR EACH ROW EXECUTE FUNCTION adult_sessions_guard();

CREATE OR REPLACE FUNCTION adult_log_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'adult_log is append-only (AMD-ADT-06)';
END $$;
CREATE TRIGGER adult_log_guard
    BEFORE UPDATE OR DELETE ON adult_log
    FOR EACH ROW EXECUTE FUNCTION adult_log_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE adult_providers ENABLE ROW LEVEL SECURITY;
ALTER TABLE adult_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE adult_log ENABLE ROW LEVEL SECURITY;

-- The directory is RLS-INVISIBLE to any member who has not explicitly
-- enabled the vertical — the default-OFF opt-in posture is enforced
-- at the row level, not just at the route (AMD-ADT-02). Active
-- listings are discoverable by opted-in members; everything past
-- active is party-only — the provider and every client with a
-- session on the listing — with platform moderation reading all. No
-- write policies — every write flows through the definers.
CREATE POLICY adult_providers_read ON adult_providers
    FOR SELECT USING ((state = 'active' AND vertical_enabled('adult'))
                      OR app_moderator()
                      OR provider = app_user() OR EXISTS (
        SELECT 1 FROM adult_sessions s
         WHERE s.provider_id = adult_providers.provider_id
           AND s.client = app_user()));
CREATE POLICY adult_sessions_read ON adult_sessions
    FOR SELECT USING (app_moderator() OR client = app_user()
                      OR EXISTS (
        SELECT 1 FROM adult_providers p
         WHERE p.provider_id = adult_sessions.provider_id
           AND p.provider = app_user()));
CREATE POLICY adult_log_read ON adult_log
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM adult_providers p
         WHERE p.provider_id = adult_log.provider_id
           AND (p.provider = app_user() OR EXISTS (
               SELECT 1 FROM adult_sessions s
                WHERE s.provider_id = p.provider_id
                  AND s.client = app_user()))));

-- ------------------------------------------------------------ AMD-ADT-01 --

-- List as a provider. No value moves, so no settlement gate; the
-- catalogue marks adult requires_kyc AND requires_adult with
-- default_enabled FALSE, and the definer re-proves all three
-- standings at use — KYC, age AND the explicit opt-in (the AMD-VERT
-- eligibility discipline, carried by the second default-OFF
-- vertical). One ACTIVE listing per provider.
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'adult_required'
-- | 'opt_in_required' | 'invalid_category' | 'invalid_rate'
-- | 'invalid_slot_minutes' | 'duplicate_listing'.
CREATE OR REPLACE FUNCTION create_adult_provider(
    p_category text, p_rate_minor bigint, p_slot_minutes smallint)
RETURNS TABLE(outcome text, provider_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user  uuid := app_user();
    v_kyc   boolean;
    v_adult boolean;
    v_id    uuid;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT u.kyc_state = 'verified',
           u.birth_year IS NOT NULL
           AND u.birth_year <= extract(year FROM now())::int - 18
      INTO v_kyc, v_adult
      FROM users u WHERE u.user_id = v_user;
    IF v_kyc IS NOT TRUE THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    IF v_adult IS NOT TRUE THEN
        RETURN QUERY SELECT 'adult_required', NULL::uuid;
        RETURN;
    END IF;
    -- The default-OFF opt-in, re-proved at use (AMD-VERT-03/04).
    IF NOT vertical_enabled('adult') THEN
        RETURN QUERY SELECT 'opt_in_required', NULL::uuid;
        RETURN;
    END IF;
    IF p_category IS NULL OR p_category NOT IN
       ('companionship', 'massage_wellness', 'entertainment', 'other') THEN
        RETURN QUERY SELECT 'invalid_category', NULL::uuid;
        RETURN;
    END IF;
    IF p_rate_minor IS NULL
       OR p_rate_minor < 1 OR p_rate_minor > 2000000 THEN
        RETURN QUERY SELECT 'invalid_rate', NULL::uuid;
        RETURN;
    END IF;
    IF p_slot_minutes IS NULL
       OR p_slot_minutes < 30 OR p_slot_minutes > 240 THEN
        RETURN QUERY SELECT 'invalid_slot_minutes', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM adult_providers p
                WHERE p.provider = v_user AND p.state = 'active') THEN
        RETURN QUERY SELECT 'duplicate_listing', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO adult_providers (provider, category, rate_minor,
                                 slot_minutes)
    VALUES (v_user, p_category, p_rate_minor, p_slot_minutes)
    RETURNING adult_providers.provider_id INTO v_id;
    INSERT INTO adult_log (provider_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'active');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Deactivate a listing: stops new bookings, but never strands a live
-- session — every escrowed booking runs on independent of the
-- listing. No value moves, so no settlement gate.
-- Outcomes: 'deactivated' | 'forbidden' | 'unknown_provider'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION deactivate_adult_provider(p_provider uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    adult_providers%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_p FROM adult_providers p
     WHERE p.provider_id = p_provider FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_provider';
    END IF;
    IF v_p.provider <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_p.state <> 'active' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE adult_providers
       SET state = 'inactive', deactivated_at = now()
     WHERE provider_id = p_provider;
    INSERT INTO adult_log (provider_id, actor, from_state, to_state)
    VALUES (p_provider, v_user, 'active', 'inactive');
    RETURN 'deactivated';
END $$;

-- ------------------------------------------------------------ AMD-ADT-02 --

-- Book a slot: the FULL rate moves into an AMD-INN-03
-- single-milestone escrow in the same call — the escrow IS the
-- session (a booking is never half-placed). The booking carries NO
-- free text — the only content is a timestamp (AMD-VXT-03). The slot
-- must be bookable (one hour to thirty days ahead) and never
-- double-booked (no overlap over the provider's live sessions — the
-- provider row lock serialises concurrent bookings); at most one
-- live booking per client per provider; a block in either direction
-- against the provider is an absolute refusal; KYC, age AND the
-- default-OFF opt-in are re-proved on BOTH sides. Booking is value
-- exposure, so it is settlement-gated.
-- Outcome 'booked' carries the session id; other outcomes:
-- 'forbidden' | 'kyc_required' | 'adult_required' | 'opt_in_required'
-- | 'unknown_provider' | 'provider_inactive' | 'self_booking'
-- | 'blocked' | 'invalid_slot' | 'slot_unavailable'
-- | 'duplicate_booking' | the create_escrow outcomes verbatim.
CREATE OR REPLACE FUNCTION book_adult_session(
    p_provider uuid, p_slot_start timestamptz)
RETURNS TABLE(outcome text, session_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user     uuid := app_user();
    v_kyc      boolean;
    v_adult    boolean;
    v_p        adult_providers%ROWTYPE;
    v_escrow   uuid;
    v_escrow_outcome text;
    v_id       uuid;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT u.kyc_state = 'verified',
           u.birth_year IS NOT NULL
           AND u.birth_year <= extract(year FROM now())::int - 18
      INTO v_kyc, v_adult
      FROM users u WHERE u.user_id = v_user;
    IF v_kyc IS NOT TRUE THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    IF v_adult IS NOT TRUE THEN
        RETURN QUERY SELECT 'adult_required', NULL::uuid;
        RETURN;
    END IF;
    -- The default-OFF opt-in, re-proved at use (AMD-VERT-03/04).
    IF NOT vertical_enabled('adult') THEN
        RETURN QUERY SELECT 'opt_in_required', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_p FROM adult_providers p
     WHERE p.provider_id = p_provider FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_provider', NULL::uuid;
        RETURN;
    END IF;
    IF v_p.state <> 'active' THEN
        RETURN QUERY SELECT 'provider_inactive', NULL::uuid;
        RETURN;
    END IF;
    IF v_p.provider = v_user THEN
        RETURN QUERY SELECT 'self_booking', NULL::uuid;
        RETURN;
    END IF;
    -- The provider must still be KYC-verified, 18+ AND opted in —
    -- standings and choices can move after the listing (the
    -- AMD-DATE-05 re-proof shape, extended to the opt-in).
    SELECT u.kyc_state = 'verified',
           u.birth_year IS NOT NULL
           AND u.birth_year <= extract(year FROM now())::int - 18
      INTO v_kyc, v_adult
      FROM users u WHERE u.user_id = v_p.provider;
    IF v_kyc IS NOT TRUE THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    IF v_adult IS NOT TRUE THEN
        RETURN QUERY SELECT 'adult_required', NULL::uuid;
        RETURN;
    END IF;
    IF NOT COALESCE((SELECT f.enabled FROM user_vertical_flags f
                      WHERE f.user_id = v_p.provider
                        AND f.vertical = 'adult'), false) THEN
        RETURN QUERY SELECT 'opt_in_required', NULL::uuid;
        RETURN;
    END IF;
    -- A block in either direction is an absolute refusal.
    IF EXISTS (SELECT 1 FROM blocks b
                WHERE (b.blocker = LEAST(v_user, v_p.provider)
                       AND b.blocked = GREATEST(v_user, v_p.provider))
                   OR (b.blocked = LEAST(v_user, v_p.provider)
                       AND b.blocker = GREATEST(v_user, v_p.provider))) THEN
        RETURN QUERY SELECT 'blocked', NULL::uuid;
        RETURN;
    END IF;
    -- The slot must be bookable: at least one hour ahead, at most
    -- thirty days out.
    IF p_slot_start IS NULL
       OR p_slot_start < now() + interval '1 hour'
       OR p_slot_start > now() + interval '30 days' THEN
        RETURN QUERY SELECT 'invalid_slot', NULL::uuid;
        RETURN;
    END IF;
    -- Never double-booked: no live session of this provider may
    -- overlap the requested slot.
    IF EXISTS (SELECT 1 FROM adult_sessions s
                WHERE s.provider_id = p_provider
                  AND s.state IN ('requested', 'confirmed', 'disputed')
                  AND s.slot_start
                        < p_slot_start
                            + (v_p.slot_minutes || ' minutes')::interval
                  AND p_slot_start
                        < s.slot_start
                            + (s.slot_minutes || ' minutes')::interval) THEN
        RETURN QUERY SELECT 'slot_unavailable', NULL::uuid;
        RETURN;
    END IF;
    -- One live booking per client per provider (a closed-out booking
    -- frees re-booking); the partial unique index backs it.
    IF EXISTS (SELECT 1 FROM adult_sessions s
                WHERE s.provider_id = p_provider AND s.client = v_user
                  AND s.state IN ('requested', 'confirmed', 'disputed')) THEN
        RETURN QUERY SELECT 'duplicate_booking', NULL::uuid;
        RETURN;
    END IF;
    SELECT e.outcome, e.escrow_id INTO v_escrow_outcome, v_escrow
      FROM create_escrow(v_p.provider, ARRAY[v_p.rate_minor]) e;
    IF v_escrow_outcome <> 'created' THEN
        RETURN QUERY SELECT v_escrow_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO adult_sessions (provider_id, client, agreed_minor,
                                slot_start, slot_minutes, escrow_id)
    VALUES (p_provider, v_user, v_p.rate_minor, p_slot_start,
            v_p.slot_minutes, v_escrow)
    RETURNING adult_sessions.session_id INTO v_id;
    INSERT INTO adult_log (provider_id, session_id, actor,
                           from_state, to_state)
    VALUES (p_provider, v_id, v_user, NULL, 'requested');
    RETURN QUERY SELECT 'booked', v_id;
END $$;

-- ------------------------------------------------------------ AMD-ADT-03 --

-- The provider confirms a requested booking. No value moves, so no
-- settlement gate — a provider can always confirm (confirming is
-- what stops the ghost clock).
-- Outcomes: 'confirmed' | 'forbidden' | 'unknown_session'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION confirm_adult_session(p_session uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_s    adult_sessions%ROWTYPE;
    v_p    adult_providers%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_s FROM adult_sessions s
     WHERE s.session_id = p_session FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_session';
    END IF;
    SELECT * INTO v_p FROM adult_providers p
     WHERE p.provider_id = v_s.provider_id;
    IF v_p.provider <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_s.state <> 'requested' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE adult_sessions
       SET state = 'confirmed', confirmed_at = now()
     WHERE session_id = p_session;
    INSERT INTO adult_log (provider_id, session_id, actor,
                           from_state, to_state)
    VALUES (v_s.provider_id, p_session, v_user, 'requested',
            'confirmed');
    RETURN 'confirmed';
END $$;

-- The provider declines a requested booking: the escrow walks the
-- guard's legal path active -> disputed -> refunded inside the one
-- call — the money always comes home. Value moves on the decline
-- path, so declining is settlement-gated.
-- Outcomes: 'declined' | 'forbidden' | 'unknown_session'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION decline_adult_session(p_session uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_s    adult_sessions%ROWTYPE;
    v_p    adult_providers%ROWTYPE;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_s FROM adult_sessions s
     WHERE s.session_id = p_session FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_session';
    END IF;
    SELECT * INTO v_p FROM adult_providers p
     WHERE p.provider_id = v_s.provider_id;
    IF v_p.provider <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_s.state <> 'requested' THEN
        RETURN 'illegal_state';
    END IF;
    -- The escrow never left 'active'; walk it through the guard's
    -- legal path to refund the untouched hold.
    UPDATE escrow_agreements
       SET state = 'disputed', disputed_at = now()
     WHERE escrow_id = v_s.escrow_id;
    PERFORM void_wallet_hold(
        (SELECT e.hold_id FROM escrow_agreements e
          WHERE e.escrow_id = v_s.escrow_id));
    UPDATE escrow_milestones
       SET state = 'refunded', resolved_at = now()
     WHERE escrow_id = v_s.escrow_id AND state = 'pending';
    UPDATE escrow_agreements
       SET state = 'refunded', resolved_at = now(), resolved_by = NULL
     WHERE escrow_id = v_s.escrow_id;
    UPDATE adult_sessions
       SET state = 'declined', declined_at = now()
     WHERE session_id = p_session;
    INSERT INTO adult_log (provider_id, session_id, actor,
                           from_state, to_state)
    VALUES (v_s.provider_id, p_session, v_user, 'requested',
            'declined');
    RETURN 'declined';
END $$;

-- The client completes a confirmed session after it happened.
-- Delegates to release_escrow_milestone (payer-only, settlement-gated
-- there); the single release completes the escrow and the session
-- together.
-- Outcomes: 'completed' | 'forbidden' | 'unknown_session'
-- | 'illegal_state' | the release_escrow_milestone outcome verbatim.
CREATE OR REPLACE FUNCTION complete_adult_session(p_session uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_s    adult_sessions%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_s FROM adult_sessions s
     WHERE s.session_id = p_session FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_session';
    END IF;
    IF v_user <> v_s.client THEN
        RETURN 'forbidden';
    END IF;
    IF v_s.state <> 'confirmed' THEN
        RETURN 'illegal_state';
    END IF;
    v_out := release_escrow_milestone(v_s.escrow_id, 1::smallint);
    IF v_out = 'completed' THEN
        UPDATE adult_sessions
           SET state = 'completed', completed_at = now()
         WHERE session_id = p_session;
        INSERT INTO adult_log (provider_id, session_id, actor,
                               from_state, to_state)
        VALUES (v_s.provider_id, p_session, v_user, 'confirmed',
                'completed');
        RETURN 'completed';
    END IF;
    RETURN v_out;
END $$;

-- ------------------------------------------------------------ AMD-ADT-04 --

-- Either party disputes a live session; the escrow freezes until
-- moderation resolves. No value moves here, so no settlement gate — a
-- dispute must always be available.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_session'
-- | 'illegal_state' | the dispute_escrow outcome verbatim.
CREATE OR REPLACE FUNCTION dispute_adult_session(p_session uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_s    adult_sessions%ROWTYPE;
    v_p    adult_providers%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_s FROM adult_sessions s
     WHERE s.session_id = p_session FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_session';
    END IF;
    SELECT * INTO v_p FROM adult_providers p
     WHERE p.provider_id = v_s.provider_id;
    IF v_user NOT IN (v_s.client, v_p.provider) THEN
        RETURN 'forbidden';
    END IF;
    IF v_s.state NOT IN ('requested', 'confirmed') THEN
        RETURN 'illegal_state';
    END IF;
    v_out := dispute_escrow(v_s.escrow_id);
    IF v_out <> 'disputed' THEN
        RETURN v_out;
    END IF;
    UPDATE adult_sessions
       SET state = 'disputed', disputed_at = now()
     WHERE session_id = p_session;
    INSERT INTO adult_log (provider_id, session_id, actor,
                           from_state, to_state)
    VALUES (v_s.provider_id, p_session, v_user, v_s.state,
            'disputed');
    RETURN 'disputed';
END $$;

-- Moderation resolves a disputed session by delegating to
-- resolve_escrow — the four-eyes gate (AMD-ESC-01) applies unchanged
-- above 1,000,000 minor of remaining value, and 'approval_required'
-- passes through verbatim. The session row itself is updated inside
-- resolve_escrow's adult propagation block, so the direct and the
-- approved paths resolve identically.
-- Outcomes: 'resolved' | 'approval_required' | 'forbidden'
-- | 'invalid_decision' | 'unknown_session' | 'illegal_state'
-- | the resolve_escrow outcome verbatim.
CREATE OR REPLACE FUNCTION resolve_adult_session(
    p_session uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_s    adult_sessions%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_s FROM adult_sessions s
     WHERE s.session_id = p_session FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_session';
    END IF;
    IF v_s.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    v_out := resolve_escrow(v_s.escrow_id, p_decision);
    RETURN v_out;
END $$;

-- ------------------------------------------------------------ AMD-ADT-05 --

-- The lifecycle clocks: a requested session whose slot has passed —
-- the provider never confirmed, a ghosted booking — walks the
-- escrow's legal path (active -> disputed -> refunded) inside the
-- one call and is declined by the clock, so the money always comes
-- home; a confirmed session 72 hours past its slot with no
-- completion escalates to disputed for visibility. Value moves on
-- the refund path, so the expirer refuses to run without the
-- settlement gate. Returns the number of sessions moved.
CREATE OR REPLACE FUNCTION expire_stale_adult_sessions()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-ADT-05)';
    END IF;
    FOR r IN
        SELECT s.session_id, s.provider_id, s.escrow_id
          FROM adult_sessions s
         WHERE s.state = 'requested'
           AND s.slot_start < now()
    LOOP
        -- The escrow never left 'active'; walk it through the guard's
        -- legal path to refund the untouched hold.
        UPDATE escrow_agreements
           SET state = 'disputed', disputed_at = now()
         WHERE escrow_id = r.escrow_id;
        PERFORM void_wallet_hold(
            (SELECT e.hold_id FROM escrow_agreements e
              WHERE e.escrow_id = r.escrow_id));
        UPDATE escrow_milestones
           SET state = 'refunded', resolved_at = now()
         WHERE escrow_id = r.escrow_id AND state = 'pending';
        UPDATE escrow_agreements
           SET state = 'refunded', resolved_at = now(), resolved_by = NULL
         WHERE escrow_id = r.escrow_id;
        UPDATE adult_sessions
           SET state = 'declined', declined_at = now()
         WHERE session_id = r.session_id;
        INSERT INTO adult_log (provider_id, session_id, actor,
                               from_state, to_state)
        VALUES (r.provider_id, r.session_id, NULL, 'requested',
                'declined');
        n := n + 1;
    END LOOP;
    FOR r IN
        SELECT s.session_id, s.provider_id, s.escrow_id
          FROM adult_sessions s
         WHERE s.state = 'confirmed'
           AND s.slot_start < now() - interval '72 hours'
    LOOP
        -- The escrow escalates with the session: a disputed session
        -- whose escrow stayed active could never be resolved (the
        -- resolver selects on state = 'disputed') — the funds would
        -- freeze forever.
        UPDATE escrow_agreements
           SET state = 'disputed', disputed_at = now()
         WHERE escrow_id = r.escrow_id AND state = 'active';
        UPDATE adult_sessions
           SET state = 'disputed', disputed_at = now()
         WHERE session_id = r.session_id;
        INSERT INTO adult_log (provider_id, session_id, actor,
                               from_state, to_state)
        VALUES (r.provider_id, r.session_id, NULL, 'confirmed',
                'disputed');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- --------------------------------------- resolve_escrow composition ----

-- Redefined from 0051 with one addition: the AMD-ADT-04 adult
-- propagation block, so the four-eyes approval path resolves
-- sessions identically to the direct path (the AMD-SVC-03
-- lesson, carried by AMD-HEA-04).
CREATE OR REPLACE FUNCTION resolve_escrow(p_escrow uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user   uuid := app_user();
    v_escrow escrow_agreements%ROWTYPE;
    v_ms     escrow_milestones%ROWTYPE;
    v_order  marketplace_orders%ROWTYPE;
    v_booking service_bookings%ROWTYPE;
    v_enrollment edu_enrollments%ROWTYPE;
    v_appointment health_appointments%ROWTYPE;
    v_session adult_sessions%ROWTYPE;
    v_payer_wallet uuid;
    v_payee_wallet uuid;
    v_balance bigint;
    v_remaining bigint;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_escrow FROM escrow_agreements a
     WHERE a.escrow_id = p_escrow AND a.state = 'disputed' FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_escrow';
    END IF;
    -- AMD-ESC-01: four-eyes above the pinned threshold. The approval row
    -- must match the decision being executed and must come from a
    -- different moderator than the one executing.
    SELECT COALESCE(sum(m.amount_minor), 0) INTO v_remaining
      FROM escrow_milestones m
     WHERE m.escrow_id = p_escrow AND m.state = 'pending';
    IF v_remaining > 1000000
       AND NOT EXISTS (SELECT 1 FROM escrow_resolve_approvals ap
                        WHERE ap.escrow_id = p_escrow
                          AND ap.decision = p_decision
                          AND ap.state = 'approved'
                          AND ap.proposed_by <> v_user) THEN
        INSERT INTO escrow_resolve_approvals (escrow_id, decision, remaining_minor, proposed_by)
        VALUES (p_escrow, p_decision, v_remaining, v_user)
        ON CONFLICT (escrow_id) WHERE state = 'pending' DO NOTHING;
        PERFORM admin_audit_log(
            v_user,
            'escrow.resolve',
            'approval_proposed',
            'escrow', p_escrow::text,
            NULL,
            jsonb_build_object('decision', p_decision, 'remaining_minor', v_remaining)
        );
        RETURN 'approval_required';
    END IF;
    IF p_decision = 'refund' THEN
        PERFORM void_wallet_hold(v_escrow.hold_id);
        UPDATE escrow_milestones
           SET state = 'refunded', resolved_at = now()
         WHERE escrow_id = p_escrow AND state = 'pending';
        UPDATE escrow_agreements
           SET state = 'refunded', resolved_at = now(), resolved_by = v_user
         WHERE escrow_id = p_escrow;
    ELSE
        SELECT w.wallet_id INTO v_payer_wallet FROM wallets w
         WHERE w.owner = v_escrow.payer AND w.status = 'active';
        SELECT w.wallet_id INTO v_payee_wallet FROM wallets w
         WHERE w.owner = v_escrow.payee AND w.status = 'active';
        IF v_payer_wallet IS NULL OR v_payee_wallet IS NULL THEN
            RETURN 'forbidden';
        END IF;
        FOR v_ms IN SELECT * FROM escrow_milestones m
                     WHERE m.escrow_id = p_escrow AND m.state = 'pending'
                     ORDER BY m.seq FOR UPDATE LOOP
            SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in', 'fee_revenue')
                                     THEN e.amount_minor ELSE -e.amount_minor END), 0)
              INTO v_balance FROM wallet_entries e WHERE e.wallet_id = v_payer_wallet;
            INSERT INTO wallet_entries (wallet_id, kind, amount_minor, balance_after)
            VALUES (v_payer_wallet, 'transfer_out', v_ms.amount_minor,
                    v_balance - v_ms.amount_minor);
            SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in', 'fee_revenue')
                                     THEN e.amount_minor ELSE -e.amount_minor END), 0)
              INTO v_balance FROM wallet_entries e WHERE e.wallet_id = v_payee_wallet;
            INSERT INTO wallet_entries (wallet_id, kind, amount_minor, balance_after)
            VALUES (v_payee_wallet, 'transfer_in', v_ms.amount_minor,
                    v_balance + v_ms.amount_minor);
            UPDATE escrow_milestones
               SET state = 'released', resolved_at = now()
             WHERE escrow_id = v_ms.escrow_id AND seq = v_ms.seq;
        END LOOP;
        PERFORM void_wallet_hold(v_escrow.hold_id);
        UPDATE escrow_agreements
           SET state = 'completed', resolved_at = now(), resolved_by = v_user
         WHERE escrow_id = p_escrow;
    END IF;
    -- AMD-ESC-01: marketplace composition. An escrow backing a marketplace
    -- order resolves the order with it on EVERY path that reaches
    -- resolution — the direct moderator path and the four-eyes approval
    -- path both land here. Mirrors 0032's bookkeeping exactly: a refund
    -- relists the listing, a release completes the sale.
    UPDATE marketplace_orders o
       SET state = CASE WHEN p_decision = 'refund' THEN 'refunded'
                        ELSE 'completed' END,
           resolved_at = now()
     WHERE o.escrow_id = p_escrow AND o.state = 'disputed'
    RETURNING * INTO v_order;
    IF FOUND THEN
        IF p_decision = 'refund' THEN
            UPDATE marketplace_listings
               SET state = 'listed', listed_at = now()
             WHERE listing_id = v_order.listing_id;
            INSERT INTO marketplace_events (listing_id, order_id, actor, from_state, to_state)
            VALUES (v_order.listing_id, v_order.order_id, v_user, 'disputed', 'refunded'),
                   (v_order.listing_id, v_order.order_id, NULL, 'held', 'listed');
        ELSE
            UPDATE marketplace_listings
               SET state = 'sold', closed_at = now()
             WHERE listing_id = v_order.listing_id;
            INSERT INTO marketplace_events (listing_id, order_id, actor, from_state, to_state)
            VALUES (v_order.listing_id, v_order.order_id, v_user, 'disputed', 'completed'),
                   (v_order.listing_id, v_order.order_id, NULL, 'held', 'sold');
        END IF;
    END IF;
    -- AMD-SVC-03: service composition. An escrow backing a service booking
    -- resolves the booking with it on EVERY path that reaches resolution —
    -- the direct moderator path and the four-eyes approval path both land
    -- here. A refund cancels the engagement, a release completes it; the
    -- listing stays listed either way (a service offer is repeatable).
    UPDATE service_bookings b
       SET state = CASE WHEN p_decision = 'refund' THEN 'cancelled'
                        ELSE 'completed' END,
           cancelled_at = CASE WHEN p_decision = 'refund' THEN now()
                               ELSE b.cancelled_at END,
           completed_at = CASE WHEN p_decision = 'release' THEN now()
                               ELSE b.completed_at END
     WHERE b.escrow_id = p_escrow AND b.state = 'disputed'
    RETURNING * INTO v_booking;
    IF FOUND THEN
        INSERT INTO service_events (booking_id, actor, from_state, to_state)
        VALUES (v_booking.booking_id, v_user, 'disputed',
                CASE WHEN p_decision = 'refund' THEN 'cancelled'
                     ELSE 'completed' END);
    END IF;
    -- AMD-EDU-04: education composition. An escrow backing an
    -- enrollment resolves the enrollment with it on EVERY path that
    -- reaches resolution — the direct moderator path and the four-eyes
    -- approval path both land here. A refund cancels the enrollment, a
    -- release completes it; the course stays as it was either way (a
    -- course outlives any single seat).
    UPDATE edu_enrollments n
       SET state = CASE WHEN p_decision = 'refund' THEN 'cancelled'
                        ELSE 'completed' END,
           cancelled_at = CASE WHEN p_decision = 'refund' THEN now()
                               ELSE n.cancelled_at END,
           completed_at = CASE WHEN p_decision = 'release' THEN now()
                               ELSE n.completed_at END
     WHERE n.escrow_id = p_escrow AND n.state = 'disputed'
    RETURNING * INTO v_enrollment;
    IF FOUND THEN
        INSERT INTO edu_log (course_id, enrollment_id, actor, from_state,
                             to_state)
        VALUES (v_enrollment.course_id, v_enrollment.enrollment_id,
                v_user, 'disputed',
                CASE WHEN p_decision = 'refund' THEN 'cancelled'
                     ELSE 'completed' END);
    END IF;
    -- AMD-HEA-04: health composition. An escrow backing an
    -- appointment resolves the appointment with it on EVERY path that
    -- reaches resolution — the direct moderator path and the four-eyes
    -- approval path both land here. A refund cancels the appointment,
    -- a release completes it; the listing stays as it was either way
    -- (a listing outlives any single booking).
    UPDATE health_appointments a
       SET state = CASE WHEN p_decision = 'refund' THEN 'cancelled'
                        ELSE 'completed' END,
           cancelled_at = CASE WHEN p_decision = 'refund' THEN now()
                               ELSE a.cancelled_at END,
           completed_at = CASE WHEN p_decision = 'release' THEN now()
                               ELSE a.completed_at END
     WHERE a.escrow_id = p_escrow AND a.state = 'disputed'
    RETURNING * INTO v_appointment;
    IF FOUND THEN
        INSERT INTO health_log (provider_id, appointment_id, actor,
                                from_state, to_state)
        VALUES (v_appointment.provider_id, v_appointment.appointment_id,
                v_user, 'disputed',
                CASE WHEN p_decision = 'refund' THEN 'cancelled'
                     ELSE 'completed' END);
    END IF;
    -- AMD-ADT-04: adult composition. An escrow backing a session
    -- resolves the session with it on EVERY path that reaches
    -- resolution — the direct moderator path and the four-eyes
    -- approval path both land here. A refund cancels the session, a
    -- release completes it; the listing stays as it was either way
    -- (a listing outlives any single booking).
    UPDATE adult_sessions s
       SET state = CASE WHEN p_decision = 'refund' THEN 'cancelled'
                        ELSE 'completed' END,
           cancelled_at = CASE WHEN p_decision = 'refund' THEN now()
                               ELSE s.cancelled_at END,
           completed_at = CASE WHEN p_decision = 'release' THEN now()
                               ELSE s.completed_at END
     WHERE s.escrow_id = p_escrow AND s.state = 'disputed'
    RETURNING * INTO v_session;
    IF FOUND THEN
        INSERT INTO adult_log (provider_id, session_id, actor,
                               from_state, to_state)
        VALUES (v_session.provider_id, v_session.session_id,
                v_user, 'disputed',
                CASE WHEN p_decision = 'refund' THEN 'cancelled'
                     ELSE 'completed' END);
    END IF;
    PERFORM admin_audit_log(
        v_user,
        'escrow.resolve',
        p_decision,
        'escrow', p_escrow::text,
        NULL,
        jsonb_build_object('payer', v_escrow.payer, 'payee', v_escrow.payee,
                           'total_minor', v_escrow.total_minor)
    );
    RETURN 'resolved';
END $$;
-- The adult surface joins the export. Provider and session rows
-- are financial records — they survive account deletion tied to
-- the tombstone, exactly like transfers, orders, swaps,
-- bookings, savings, estate dues, loans, policies, tickets,
-- engagements, bill payments, positions, enrollments and
-- appointments (AMD-PAY-09/14). The surface is
-- privacy-hardened by schema: the export carries booking
-- metadata only — by design there is no adult content to
-- export (AMD-VXT-03).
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
        'lending', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'loanId', l.loan_id,
                        'role', CASE WHEN l.borrower = uid THEN 'borrower'
                                     ELSE 'lender' END,
                        'counterparty', CASE WHEN l.borrower = uid
                                             THEN l.lender
                                             ELSE l.borrower END,
                        'principalMinor', l.principal_minor,
                        'interestBps', l.interest_bps,
                        'termDays', l.term_days,
                        'currency', l.currency,
                        'state', l.state,
                        'createdAt', l.created_at,
                        'fundedAt', l.funded_at,
                        'dueAt', l.due_at,
                        'repaidAt', l.repaid_at,
                        'defaultedAt', l.defaulted_at,
                        'forgivenAt', l.forgiven_at,
                        'repayments', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'repaymentId', r.repayment_id,
                                'amountMinor', r.amount_minor,
                                'state', r.state,
                                'createdAt', r.created_at,
                                'disputedAt', r.disputed_at,
                                'settledAt', r.settled_at) ORDER BY r.created_at)
                            FROM lending_repayments r
                           WHERE r.loan_id = l.loan_id), '[]'::jsonb))
                       ORDER BY l.created_at)
                       FROM lending_loans l
                       WHERE uid IN (l.borrower, l.lender)), '[]'::jsonb),
        'insurance', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'policyId', p.policy_id,
                        'role', CASE WHEN p.covered = uid THEN 'covered'
                                     ELSE 'provider' END,
                        'counterparty', CASE WHEN p.covered = uid
                                             THEN p.provider
                                             ELSE p.covered END,
                        'category', p.category,
                        'coverAmountMinor', p.cover_amount_minor,
                        'premiumMinor', p.premium_minor,
                        'termDays', p.term_days,
                        'currency', p.currency,
                        'state', p.state,
                        'createdAt', p.created_at,
                        'underwrittenAt', p.underwritten_at,
                        'termEndsAt', p.term_ends_at,
                        'settledAt', p.settled_at,
                        'paidOutAt', p.paid_out_at,
                        'claims', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'claimId', c.claim_id,
                                'reasonCode', c.reason_code,
                                'occurredOn', c.occurred_on,
                                'state', c.state,
                                'createdAt', c.created_at,
                                'decidedAt', c.decided_at,
                                'disputedAt', c.disputed_at,
                                'resolvedAt', c.resolved_at) ORDER BY c.created_at)
                            FROM insurance_claims c
                           WHERE c.policy_id = p.policy_id), '[]'::jsonb))
                       ORDER BY p.created_at)
                       FROM insurance_policies p
                       WHERE uid IN (p.covered, p.provider)), '[]'::jsonb),
        'events', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'eventId', l.event_id,
                        'role', CASE WHEN l.organizer = uid THEN 'organizer'
                                     ELSE 'attendee' END,
                        'title', l.title,
                        'category', l.category,
                        'ticketPriceMinor', l.ticket_price_minor,
                        'capacity', l.capacity,
                        'currency', l.currency,
                        'state', l.state,
                        'startsAt', l.starts_at,
                        'createdAt', l.created_at,
                        'completedAt', l.completed_at,
                        'cancelledAt', l.cancelled_at,
                        'tickets', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'ticketId', t.ticket_id,
                                'attendee', t.attendee,
                                'priceMinor', t.price_minor,
                                'state', t.state,
                                'createdAt', t.created_at,
                                'checkedInAt', t.checked_in_at,
                                'disputedAt', t.disputed_at,
                                'resolvedAt', t.resolved_at) ORDER BY t.created_at)
                            FROM event_tickets t
                           WHERE t.event_id = l.event_id
                             AND (l.organizer = uid
                                  OR t.attendee = uid)), '[]'::jsonb))
                       ORDER BY l.created_at)
                       FROM event_listings l
                       WHERE l.organizer = uid OR EXISTS (
                           SELECT 1 FROM event_tickets t2
                            WHERE t2.event_id = l.event_id
                              AND t2.attendee = uid)), '[]'::jsonb),
        'jobs', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'jobId', l.job_id,
                        'role', CASE WHEN l.poster = uid THEN 'poster'
                                     ELSE 'worker' END,
                        'title', l.title,
                        'category', l.category,
                        'payMinor', l.pay_minor,
                        'currency', l.currency,
                        'state', l.state,
                        'neededBy', l.needed_by,
                        'createdAt', l.created_at,
                        'completedAt', l.completed_at,
                        'cancelledAt', l.cancelled_at,
                        'engagements', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'engagementId', g.engagement_id,
                                'worker', g.worker,
                                'payMinor', g.pay_minor,
                                'state', g.state,
                                'createdAt', g.created_at,
                                'doneAt', g.done_at,
                                'disputedAt', g.disputed_at,
                                'resolvedAt', g.resolved_at) ORDER BY g.created_at)
                            FROM job_engagements g
                           WHERE g.job_id = l.job_id
                             AND (l.poster = uid
                                  OR g.worker = uid)), '[]'::jsonb))
                       ORDER BY l.created_at)
                       FROM job_listings l
                       WHERE l.poster = uid OR EXISTS (
                           SELECT 1 FROM job_engagements g2
                            WHERE g2.job_id = l.job_id
                              AND g2.worker = uid)), '[]'::jsonb),
        'utilities', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'paymentId', p.payment_id,
                        'billerSlug', b.slug,
                        'category', b.category,
                        'accountRef', p.account_ref,
                        'amountMinor', p.amount_minor,
                        'currency', p.currency,
                        'state', p.state,
                        'receiptRef', p.receipt_ref,
                        'receiptToken', p.receipt_token,
                        'failureReason', p.failure_reason,
                        'createdAt', p.created_at,
                        'settledAt', p.settled_at,
                        'failedAt', p.failed_at,
                        'cancelledAt', p.cancelled_at,
                        'reversedAt', p.reversed_at) ORDER BY p.created_at)
                       FROM bill_payments p
                       JOIN billers b ON b.biller_id = p.biller_id
                       WHERE p.payer = uid), '[]'::jsonb),
        'investments', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'positionId', p.position_id,
                        'productSlug', pr.slug,
                        'category', pr.category,
                        'risk', pr.risk,
                        'amountMinor', p.amount_minor,
                        'payoutMinor', p.payout_minor,
                        'currency', p.currency,
                        'state', p.state,
                        'receiptRef', p.receipt_ref,
                        'failureReason', p.failure_reason,
                        'createdAt', p.created_at,
                        'activeAt', p.active_at,
                        'maturityAt', p.maturity_at,
                        'paidAt', p.paid_at,
                        'failedAt', p.failed_at,
                        'cancelledAt', p.cancelled_at,
                        'reversedAt', p.reversed_at) ORDER BY p.created_at)
                       FROM investment_positions p
                       JOIN investment_products pr
                         ON pr.product_id = p.product_id
                       WHERE p.investor = uid), '[]'::jsonb),
        'education', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'courseId', c.course_id,
                        'role', CASE WHEN c.tutor = uid THEN 'tutor'
                                     ELSE 'learner' END,
                        'title', c.title,
                        'category', c.category,
                        'priceMinor', c.price_minor,
                        'milestones', c.milestones,
                        'capacity', c.capacity,
                        'currency', c.currency,
                        'state', c.state,
                        'createdAt', c.created_at,
                        'closedAt', c.closed_at,
                        'enrollments', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'enrollmentId', n.enrollment_id,
                                'learner', n.learner,
                                'agreedMinor', n.agreed_minor,
                                'milestones', n.milestones,
                                'state', n.state,
                                'createdAt', n.created_at,
                                'startedAt', n.started_at,
                                'disputedAt', n.disputed_at,
                                'completedAt', n.completed_at,
                                'cancelledAt', n.cancelled_at) ORDER BY n.created_at)
                            FROM edu_enrollments n
                           WHERE n.course_id = c.course_id
                             AND (c.tutor = uid
                                  OR n.learner = uid)), '[]'::jsonb))
                       ORDER BY c.created_at)
                       FROM edu_courses c
                       WHERE c.tutor = uid OR EXISTS (
                           SELECT 1 FROM edu_enrollments n2
                            WHERE n2.course_id = c.course_id
                              AND n2.learner = uid)), '[]'::jsonb),
        'health', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'providerId', p.provider_id,
                        'role', CASE WHEN p.clinician = uid THEN 'clinician'
                                     ELSE 'patient' END,
                        'headline', p.headline,
                        'specialty', p.specialty,
                        'feeMinor', p.fee_minor,
                        'slotMinutes', p.slot_minutes,
                        'currency', p.currency,
                        'state', p.state,
                        'createdAt', p.created_at,
                        'deactivatedAt', p.deactivated_at,
                        'appointments', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'appointmentId', a.appointment_id,
                                'patient', a.patient,
                                'agreedMinor', a.agreed_minor,
                                'slotStart', a.slot_start,
                                'slotMinutes', a.slot_minutes,
                                'state', a.state,
                                'createdAt', a.created_at,
                                'confirmedAt', a.confirmed_at,
                                'declinedAt', a.declined_at,
                                'disputedAt', a.disputed_at,
                                'completedAt', a.completed_at,
                                'cancelledAt', a.cancelled_at) ORDER BY a.created_at)
                            FROM health_appointments a
                           WHERE a.provider_id = p.provider_id
                             AND (p.clinician = uid
                                  OR a.patient = uid)), '[]'::jsonb))
                       ORDER BY p.created_at)
                       FROM health_providers p
                       WHERE p.clinician = uid OR EXISTS (
                           SELECT 1 FROM health_appointments a2
                            WHERE a2.provider_id = p.provider_id
                              AND a2.patient = uid)), '[]'::jsonb),
        'adult', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'providerId', p.provider_id,
                        'role', CASE WHEN p.provider = uid THEN 'provider'
                                     ELSE 'client' END,
                        'category', p.category,
                        'rateMinor', p.rate_minor,
                        'slotMinutes', p.slot_minutes,
                        'currency', p.currency,
                        'state', p.state,
                        'createdAt', p.created_at,
                        'deactivatedAt', p.deactivated_at,
                        'sessions', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                'sessionId', s.session_id,
                                'client', s.client,
                                'agreedMinor', s.agreed_minor,
                                'slotStart', s.slot_start,
                                'slotMinutes', s.slot_minutes,
                                'state', s.state,
                                'createdAt', s.created_at,
                                'confirmedAt', s.confirmed_at,
                                'declinedAt', s.declined_at,
                                'disputedAt', s.disputed_at,
                                'completedAt', s.completed_at,
                                'cancelledAt', s.cancelled_at) ORDER BY s.created_at)
                            FROM adult_sessions s
                           WHERE s.provider_id = p.provider_id
                             AND (p.provider = uid
                                  OR s.client = uid)), '[]'::jsonb))
                       ORDER BY p.created_at)
                       FROM adult_providers p
                       WHERE p.provider = uid OR EXISTS (
                           SELECT 1 FROM adult_sessions s2
                            WHERE s2.provider_id = p.provider_id
                              AND s2.client = uid)), '[]'::jsonb),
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
-- The adult queues join reconciliation — the AMD-ESC-02
-- moderator read model stays the only wallet-adjacent
-- surface.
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
        ,
        'openLendingDisputes', (SELECT count(*) FROM lending_repayments r
                                 WHERE r.state = 'disputed'),
        'oldestLendingDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(r.disputed_at))::bigint
                                  FROM lending_repayments r
                                 WHERE r.state = 'disputed'), 0),
        'stuckLendingLoans', (SELECT count(*) FROM lending_loans l
                               WHERE l.state = 'active'
                                 AND l.due_at < now() - interval '7 days')        ,
        'openInsuranceDisputes', (SELECT count(*) FROM insurance_claims c
                                   WHERE c.state = 'disputed'),
        'oldestInsuranceDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(c.disputed_at))::bigint
                                  FROM insurance_claims c
                                 WHERE c.state = 'disputed'), 0),
        'stuckInsurancePolicies', (SELECT count(*) FROM insurance_policies p
                                    WHERE p.state = 'active'
                                      AND p.term_ends_at < now() - interval '7 days')        ,
        'openEventDisputes', (SELECT count(*) FROM event_tickets t
                               WHERE t.state = 'disputed'),
        'oldestEventDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(t.disputed_at))::bigint
                                  FROM event_tickets t
                                 WHERE t.state = 'disputed'), 0),
        'stuckEventTickets', (SELECT count(*) FROM event_tickets t
                               JOIN event_listings l
                                 ON l.event_id = t.event_id
                              WHERE t.state = 'held'
                                AND l.starts_at < now() - interval '7 days')
        ,
        'openJobDisputes', (SELECT count(*) FROM job_engagements g
                             WHERE g.state = 'disputed'),
        'oldestJobDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(g.disputed_at))::bigint
                                  FROM job_engagements g
                                 WHERE g.state = 'disputed'), 0),
        'stuckJobEngagements', (SELECT count(*) FROM job_engagements g
                                 JOIN job_listings l
                                   ON l.job_id = g.job_id
                                WHERE g.state = 'engaged'
                                  AND l.needed_by < now() - interval '7 days')
        ,
        'pendingBillPayments', (SELECT count(*) FROM bill_payments p
                                 WHERE p.state = 'pending'),
        'oldestPendingBillSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(p.created_at))::bigint
                                  FROM bill_payments p
                                 WHERE p.state = 'pending'), 0),
        'stuckBillPayments', (SELECT count(*) FROM bill_payments p
                               WHERE p.state = 'pending'
                                 AND p.created_at < now() - interval '24 hours')
        ,
        'pendingInvestments', (SELECT count(*) FROM investment_positions p
                                WHERE p.state = 'held'),
        'oldestPendingInvestmentSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(p.created_at))::bigint
                                  FROM investment_positions p
                                 WHERE p.state = 'held'), 0),
        'stuckInvestments', (SELECT count(*) FROM investment_positions p
                              WHERE p.state = 'held'
                                AND p.created_at < now() - interval '24 hours'),
        'maturedUnpaidPositions', (SELECT count(*) FROM investment_positions p
                                    WHERE p.state = 'active'
                                      AND p.maturity_at <= now()),
        'oldestMaturedUnpaidSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(p.maturity_at))::bigint
                                  FROM investment_positions p
                                 WHERE p.state = 'active'
                                   AND p.maturity_at <= now()), 0)
        ,
        'openEducationDisputes', (SELECT count(*) FROM edu_enrollments n
                                   WHERE n.state = 'disputed'),
        'oldestEducationDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(n.disputed_at))::bigint
                                  FROM edu_enrollments n
                                 WHERE n.state = 'disputed'), 0),
        'stuckEducationEnrollments', (SELECT count(*) FROM edu_enrollments n
                                       WHERE n.state = 'accepted'
                                         AND n.created_at < now() - interval '7 days')
        ,
        'openHealthDisputes', (SELECT count(*) FROM health_appointments a
                                WHERE a.state = 'disputed'),
        'oldestHealthDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(a.disputed_at))::bigint
                                  FROM health_appointments a
                                 WHERE a.state = 'disputed'), 0),
        'stuckHealthAppointments', (SELECT count(*) FROM health_appointments a
                                     WHERE a.state = 'requested'
                                       AND a.slot_start < now() - interval '24 hours')
        -- PostgreSQL caps a function call at 100 arguments: with the
        -- health keys the builder sits exactly at the cap, so the
        -- adult queues concatenate a second builder (AMD-ESC-02 — the
        -- read model keeps growing, the call shape must not).
    ) || jsonb_build_object(
        'openAdultDisputes', (SELECT count(*) FROM adult_sessions s
                               WHERE s.state = 'disputed'),
        'oldestAdultDisputeSeconds', COALESCE((SELECT EXTRACT(EPOCH FROM now() - min(s.disputed_at))::bigint
                                  FROM adult_sessions s
                                 WHERE s.state = 'disputed'), 0),
        'stuckAdultSessions', (SELECT count(*) FROM adult_sessions s
                                WHERE s.state = 'requested'
                                  AND s.slot_start < now() - interval '24 hours')
    );
END $$;
-- --------------------------------------------------------------- grants ----

GRANT SELECT ON adult_providers, adult_sessions, adult_log
    TO presence_app;
GRANT EXECUTE ON FUNCTION create_adult_provider(text, bigint, smallint) TO presence_app;
GRANT EXECUTE ON FUNCTION deactivate_adult_provider(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION book_adult_session(uuid, timestamptz) TO presence_app;
GRANT EXECUTE ON FUNCTION confirm_adult_session(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION decline_adult_session(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION complete_adult_session(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_adult_session(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_adult_session(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_adult_sessions() TO presence_app;

COMMIT;
