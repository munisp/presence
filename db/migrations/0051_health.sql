-- 0051_health.sql — SRS Addendum 001, AMD-HEA-01..06 (batch 81)
--
-- The health vertical: telemedicine access as a privacy-hardened
-- provider directory and appointment-scheduling surface — and NOTHING
-- more (AMD-VXT-03). A verified adult member lists as a clinician — a
-- headline, a governed specialty, a consultation fee and a slot
-- length — another verified adult member books a slot: the FULL fee
-- moves into an AMD-INN-03 single-milestone escrow inside the booking
-- call (the escrow IS the appointment), the clinician confirms the
-- booking, and the patient completes it after the visit; the single
-- release completes the escrow and the appointment together. A
-- dispute freezes the escrow for platform moderation; the lifecycle
-- clocks refund a ghosted booking whose slot has passed and escalate
-- a confirmed appointment with no completion 72 hours past its slot.
-- The catalogue row (0041) marks health requires_kyc AND
-- requires_adult — 18+ with a verified identity — and
-- default_enabled: the definers re-prove both standings on BOTH
-- sides at booking, and value moves exclusively through the
-- AMD-PAY-12 hold and the AMD-PAY-11 ledger — no new value
-- machinery.
--
-- AMD-HEA-01: the provider directory is append-only and the terms are
--             immutable: a listing is created active and may only
--             deactivate; deactivating stops new bookings but never
--             strands a live appointment — every appointment already
--             escrowed runs to completion, cancellation or moderation
--             independent of the listing. One ACTIVE listing per
--             clinician (a closed-out listing frees re-listing).
--             Active listings are discoverable; inactive ones are
--             party-only (the clinician and every patient with an
--             appointment), plus moderation.
-- AMD-HEA-02: the appointment IS the escrow — and it is
--             privacy-hardened BY SCHEMA: the row carries the
--             provider, the patient, the agreed fee snapshot, the
--             slot and a UNIQUE escrow_id back-reference, and NO free
--             text of any kind — no reason, no symptoms, no notes;
--             the only content of a booking is a timestamp. Nothing a
--             member tells a clinician ever touches the platform:
--             there is no consultation content, no medical record and
--             no health data anywhere in the schema, and neither the
--             listing nor the appointment feeds matching, discovery
--             or the interest graph (AMD-VXT-03). Booking composes
--             create_escrow with the listing's fee as its single
--             milestone, atomically inside the booking call (a
--             booking is never half-placed); the slot must be
--             bookable (one hour to thirty days ahead), never
--             double-booked (no overlap over the clinician's live
--             appointments), at most one live booking per patient
--             per provider (a closed-out booking frees re-booking);
--             a member never books their own listing; a block in
--             either direction is an absolute refusal; KYC and age
--             are re-proved on BOTH sides at booking (the
--             AMD-DATE-05 re-proof shape). Booking is value
--             exposure, so it is settlement-gated (AMD-PAY-15).
-- AMD-HEA-03: the visit cadence. The clinician confirms a requested
--             booking (confirming is what stops the ghost clock);
--             the patient completes a confirmed appointment after the
--             visit — complete_appointment delegates to
--             release_escrow_milestone (payer-only, settlement-gated
--             there), and the single release completes the escrow
--             and the appointment together. The clinician declines a
--             requested booking — declining walks the escrow's legal
--             path active → disputed → refunded inside the one call
--             so the money always comes home; value moves on the
--             decline path, so declining is settlement-gated.
--             Confirming moves no value, so it is deliberately NOT
--             settlement-gated.
-- AMD-HEA-04: disputes and resolution. Either party disputes a live
--             appointment — always available, never settlement-gated;
--             the escrow freezes until moderation resolves.
--             resolve_appointment delegates to resolve_escrow, so
--             the AMD-ESC-01 four-eyes gate applies unchanged above
--             1,000,000 minor of remaining value; the AMD-HEA
--             propagation block inside resolve_escrow resolves the
--             appointment identically on the direct and the approved
--             paths — refund cancels, release completes.
-- AMD-HEA-05: the lifecycle clocks. expire_stale_appointments walks
--             a requested appointment whose slot has passed — the
--             clinician never confirmed — through the guard's legal
--             path (active → disputed → refunded) so a ghosted
--             booking always comes home, declined by the clock; a
--             confirmed appointment 72 hours past its slot with no
--             completion escalates to disputed for visibility (the
--             escrow escalates with it — a disputed appointment
--             whose escrow stayed active could never be resolved).
--             Value moves on the refund path, so the expirer refuses
--             to run without the settlement gate.
-- AMD-HEA-06: auditability. health_log is append-only; the health
--             surface joins the DSAR export ('health' key — booking
--             metadata only: by design there is no health data to
--             export) and wallet_reconciliation gains
--             openHealthDisputes, oldestHealthDisputeSeconds and
--             stuckHealthAppointments (AMD-ESC-02). Rows are
--             RLS-governed; every write flows through the definers.
--
-- v1 scope notes: health is deliberately member-to-member — the
-- "vetted clinician" of the catalogue row is the AMD-ONB stakeholder
-- pipeline as the upgrade path, exactly like education's vetted
-- tutors and events' professional promoters. There are no free
-- consultations (every booking is escrowed), no medical records, no
-- consultation content or chat, no prescriptions, no referrals, no
-- health data in matching inputs, no geo-targeting on the directory,
-- and no platform fee (the clinician receives the full fee).

BEGIN;

-- ------------------------------------------------------------ AMD-HEA-01 --

CREATE TABLE health_providers (
    provider_id  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    clinician    uuid NOT NULL REFERENCES users (user_id),
    headline     text NOT NULL CHECK (char_length(headline) BETWEEN 1 AND 120),
    specialty    text NOT NULL CHECK (specialty IN
                     ('general_practice', 'mental_health', 'sexual_health',
                      'dermatology', 'nutrition', 'physiotherapy',
                      'other')),
    fee_minor    bigint NOT NULL CHECK (fee_minor BETWEEN 1 AND 2000000),
    slot_minutes smallint NOT NULL CHECK (slot_minutes BETWEEN 15 AND 120),
    currency     text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state        text NOT NULL DEFAULT 'active'
                 CHECK (state IN ('active', 'inactive')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    deactivated_at timestamptz
);
-- One ACTIVE listing per clinician; a deactivated listing frees
-- re-listing.
CREATE UNIQUE INDEX health_providers_live_idx
    ON health_providers (clinician)
    WHERE state = 'active';
CREATE INDEX health_providers_clinician_idx ON health_providers (clinician);
CREATE INDEX health_providers_active_idx ON health_providers (created_at)
    WHERE state = 'active';

-- ------------------------------------------------------------ AMD-HEA-02 --

-- Privacy-hardened BY SCHEMA (AMD-VXT-03): the appointment carries
-- the parties, the fee snapshot, the slot and the escrow — and NO
-- free text of any kind. There is no reason, no symptoms, no notes
-- column anywhere; the only content of a booking is a timestamp.
CREATE TABLE health_appointments (
    appointment_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    provider_id  uuid NOT NULL REFERENCES health_providers (provider_id),
    patient      uuid NOT NULL REFERENCES users (user_id),
    agreed_minor bigint NOT NULL CHECK (agreed_minor > 0),
    slot_start   timestamptz NOT NULL,
    slot_minutes smallint NOT NULL CHECK (slot_minutes BETWEEN 15 AND 120),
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
-- One live appointment per patient per provider; a closed-out booking
-- frees re-booking.
CREATE UNIQUE INDEX health_appointments_live_idx
    ON health_appointments (provider_id, patient)
    WHERE state IN ('requested', 'confirmed', 'disputed');
CREATE INDEX health_appointments_provider_idx
    ON health_appointments (provider_id);
CREATE INDEX health_appointments_patient_idx
    ON health_appointments (patient);

-- ------------------------------------------------------------ AMD-HEA-06 --

CREATE TABLE health_log (
    entry_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    provider_id   uuid NOT NULL REFERENCES health_providers (provider_id),
    appointment_id uuid REFERENCES health_appointments (appointment_id),
    actor         uuid REFERENCES users (user_id),
    from_state    text,
    to_state      text NOT NULL,
    at            timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX health_log_provider_idx ON health_log (provider_id);
CREATE INDEX health_log_appointment_idx ON health_log (appointment_id)
    WHERE appointment_id IS NOT NULL;

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION health_providers_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'health_providers is append-only (AMD-HEA-01)';
    END IF;
    IF NEW.clinician <> OLD.clinician
       OR NEW.headline <> OLD.headline
       OR NEW.specialty <> OLD.specialty
       OR NEW.fee_minor <> OLD.fee_minor
       OR NEW.slot_minutes <> OLD.slot_minutes
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'provider terms are immutable (AMD-HEA-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.deactivated_at IS DISTINCT FROM OLD.deactivated_at THEN
            RAISE EXCEPTION 'same-state provider update moves no stamps (AMD-HEA-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'active' AND NEW.state = 'inactive') THEN
        RAISE EXCEPTION 'illegal provider transition % -> % (AMD-HEA-01)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'inactive' AND NEW.deactivated_at IS NULL THEN
        RAISE EXCEPTION 'inactive provider requires deactivated_at (AMD-HEA-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER health_providers_guard
    BEFORE UPDATE OR DELETE ON health_providers
    FOR EACH ROW EXECUTE FUNCTION health_providers_guard();

CREATE OR REPLACE FUNCTION health_appointments_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'health_appointments is append-only (AMD-HEA-02)';
    END IF;
    IF NEW.provider_id <> OLD.provider_id
       OR NEW.patient <> OLD.patient
       OR NEW.agreed_minor <> OLD.agreed_minor
       OR NEW.slot_start <> OLD.slot_start
       OR NEW.slot_minutes <> OLD.slot_minutes
       OR NEW.escrow_id <> OLD.escrow_id
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'appointment terms are immutable (AMD-HEA-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.confirmed_at IS DISTINCT FROM OLD.confirmed_at
           OR NEW.declined_at IS DISTINCT FROM OLD.declined_at
           OR NEW.disputed_at IS DISTINCT FROM OLD.disputed_at
           OR NEW.completed_at IS DISTINCT FROM OLD.completed_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at THEN
            RAISE EXCEPTION 'same-state appointment update moves no stamps (AMD-HEA-02)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'requested'
             AND NEW.state IN ('confirmed', 'declined', 'disputed'))
            OR (OLD.state = 'confirmed'
                AND NEW.state IN ('completed', 'disputed'))
            OR (OLD.state = 'disputed'
                AND NEW.state IN ('completed', 'cancelled'))) THEN
        RAISE EXCEPTION 'illegal appointment transition % -> % (AMD-HEA-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'confirmed' AND NEW.confirmed_at IS NULL THEN
        RAISE EXCEPTION 'confirmed appointment requires confirmed_at (AMD-HEA-03)';
    END IF;
    IF NEW.state = 'declined' AND NEW.declined_at IS NULL THEN
        RAISE EXCEPTION 'declined appointment requires declined_at (AMD-HEA-03)';
    END IF;
    IF NEW.state = 'disputed' AND NEW.disputed_at IS NULL THEN
        RAISE EXCEPTION 'disputed appointment requires disputed_at (AMD-HEA-04)';
    END IF;
    IF NEW.state = 'completed' AND NEW.completed_at IS NULL THEN
        RAISE EXCEPTION 'completed appointment requires completed_at (AMD-HEA-03)';
    END IF;
    IF NEW.state = 'cancelled' AND NEW.cancelled_at IS NULL THEN
        RAISE EXCEPTION 'cancelled appointment requires cancelled_at (AMD-HEA-04)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER health_appointments_guard
    BEFORE UPDATE OR DELETE ON health_appointments
    FOR EACH ROW EXECUTE FUNCTION health_appointments_guard();

CREATE OR REPLACE FUNCTION health_log_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'health_log is append-only (AMD-HEA-06)';
END $$;
CREATE TRIGGER health_log_guard
    BEFORE UPDATE OR DELETE ON health_log
    FOR EACH ROW EXECUTE FUNCTION health_log_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE health_providers ENABLE ROW LEVEL SECURITY;
ALTER TABLE health_appointments ENABLE ROW LEVEL SECURITY;
ALTER TABLE health_log ENABLE ROW LEVEL SECURITY;

-- Active listings are discoverable (a patient must be able to find a
-- clinician before booking); everything past active is party-only —
-- the clinician and every patient with an appointment on the listing
-- — with platform moderation reading all. No write policies — every
-- write flows through the definers.
CREATE POLICY health_providers_read ON health_providers
    FOR SELECT USING (state = 'active' OR app_moderator()
                      OR clinician = app_user() OR EXISTS (
        SELECT 1 FROM health_appointments a
         WHERE a.provider_id = health_providers.provider_id
           AND a.patient = app_user()));
CREATE POLICY health_appointments_read ON health_appointments
    FOR SELECT USING (app_moderator() OR patient = app_user()
                      OR EXISTS (
        SELECT 1 FROM health_providers p
         WHERE p.provider_id = health_appointments.provider_id
           AND p.clinician = app_user()));
CREATE POLICY health_log_read ON health_log
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM health_providers p
         WHERE p.provider_id = health_log.provider_id
           AND (p.clinician = app_user() OR EXISTS (
               SELECT 1 FROM health_appointments a
                WHERE a.provider_id = p.provider_id
                  AND a.patient = app_user()))));

-- ------------------------------------------------------------ AMD-HEA-01 --

-- List as a clinician. No value moves, so no settlement gate; the
-- catalogue marks health requires_kyc AND requires_adult, and the
-- definer re-proves both standings at use (the AMD-VERT eligibility
-- discipline). One ACTIVE listing per clinician.
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'adult_required'
-- | 'invalid_headline' | 'invalid_specialty' | 'invalid_fee'
-- | 'invalid_slot_minutes' | 'duplicate_listing'.
CREATE OR REPLACE FUNCTION create_health_provider(
    p_headline text, p_specialty text, p_fee_minor bigint,
    p_slot_minutes smallint)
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
    IF p_headline IS NULL
       OR char_length(btrim(p_headline)) NOT BETWEEN 1 AND 120 THEN
        RETURN QUERY SELECT 'invalid_headline', NULL::uuid;
        RETURN;
    END IF;
    IF p_specialty IS NULL OR p_specialty NOT IN
       ('general_practice', 'mental_health', 'sexual_health',
        'dermatology', 'nutrition', 'physiotherapy', 'other') THEN
        RETURN QUERY SELECT 'invalid_specialty', NULL::uuid;
        RETURN;
    END IF;
    IF p_fee_minor IS NULL
       OR p_fee_minor < 1 OR p_fee_minor > 2000000 THEN
        RETURN QUERY SELECT 'invalid_fee', NULL::uuid;
        RETURN;
    END IF;
    IF p_slot_minutes IS NULL
       OR p_slot_minutes < 15 OR p_slot_minutes > 120 THEN
        RETURN QUERY SELECT 'invalid_slot_minutes', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM health_providers p
                WHERE p.clinician = v_user AND p.state = 'active') THEN
        RETURN QUERY SELECT 'duplicate_listing', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO health_providers (clinician, headline, specialty,
                                  fee_minor, slot_minutes)
    VALUES (v_user, btrim(p_headline), p_specialty, p_fee_minor,
            p_slot_minutes)
    RETURNING health_providers.provider_id INTO v_id;
    INSERT INTO health_log (provider_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'active');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Deactivate a listing: stops new bookings, but never strands a live
-- appointment — every escrowed booking runs on independent of the
-- listing. No value moves, so no settlement gate.
-- Outcomes: 'deactivated' | 'forbidden' | 'unknown_provider'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION deactivate_health_provider(p_provider uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    health_providers%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_p FROM health_providers p
     WHERE p.provider_id = p_provider FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_provider';
    END IF;
    IF v_p.clinician <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_p.state <> 'active' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE health_providers
       SET state = 'inactive', deactivated_at = now()
     WHERE provider_id = p_provider;
    INSERT INTO health_log (provider_id, actor, from_state, to_state)
    VALUES (p_provider, v_user, 'active', 'inactive');
    RETURN 'deactivated';
END $$;

-- ------------------------------------------------------------ AMD-HEA-02 --

-- Book a slot: the FULL fee moves into an AMD-INN-03 single-milestone
-- escrow in the same call — the escrow IS the appointment (a booking
-- is never half-placed). The booking carries NO free text — the only
-- content is a timestamp (AMD-VXT-03). The slot must be bookable
-- (one hour to thirty days ahead) and never double-booked (no overlap
-- over the clinician's live appointments — the provider row lock
-- serialises concurrent bookings); at most one live booking per
-- patient per provider; a block in either direction against the
-- clinician is an absolute refusal; KYC and age are re-proved on BOTH
-- sides. Booking is value exposure, so it is settlement-gated.
-- Outcome 'booked' carries the appointment id; other outcomes:
-- 'forbidden' | 'kyc_required' | 'adult_required' | 'unknown_provider'
-- | 'provider_inactive' | 'self_booking' | 'blocked' | 'invalid_slot'
-- | 'slot_unavailable' | 'duplicate_booking'
-- | the create_escrow outcomes verbatim.
CREATE OR REPLACE FUNCTION book_appointment(
    p_provider uuid, p_slot_start timestamptz)
RETURNS TABLE(outcome text, appointment_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user     uuid := app_user();
    v_kyc      boolean;
    v_adult    boolean;
    v_p        health_providers%ROWTYPE;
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
    SELECT * INTO v_p FROM health_providers p
     WHERE p.provider_id = p_provider FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_provider', NULL::uuid;
        RETURN;
    END IF;
    IF v_p.state <> 'active' THEN
        RETURN QUERY SELECT 'provider_inactive', NULL::uuid;
        RETURN;
    END IF;
    IF v_p.clinician = v_user THEN
        RETURN QUERY SELECT 'self_booking', NULL::uuid;
        RETURN;
    END IF;
    -- The clinician must still be KYC-verified and 18+ — standings can
    -- move after the listing (the AMD-DATE-05 re-proof shape).
    SELECT u.kyc_state = 'verified',
           u.birth_year IS NOT NULL
           AND u.birth_year <= extract(year FROM now())::int - 18
      INTO v_kyc, v_adult
      FROM users u WHERE u.user_id = v_p.clinician;
    IF v_kyc IS NOT TRUE THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    IF v_adult IS NOT TRUE THEN
        RETURN QUERY SELECT 'adult_required', NULL::uuid;
        RETURN;
    END IF;
    -- A block in either direction is an absolute refusal.
    IF EXISTS (SELECT 1 FROM blocks b
                WHERE (b.blocker = LEAST(v_user, v_p.clinician)
                       AND b.blocked = GREATEST(v_user, v_p.clinician))
                   OR (b.blocked = LEAST(v_user, v_p.clinician)
                       AND b.blocker = GREATEST(v_user, v_p.clinician))) THEN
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
    -- Never double-booked: no live appointment of this clinician may
    -- overlap the requested slot.
    IF EXISTS (SELECT 1 FROM health_appointments a
                WHERE a.provider_id = p_provider
                  AND a.state IN ('requested', 'confirmed', 'disputed')
                  AND a.slot_start
                        < p_slot_start
                            + (v_p.slot_minutes || ' minutes')::interval
                  AND p_slot_start
                        < a.slot_start
                            + (a.slot_minutes || ' minutes')::interval) THEN
        RETURN QUERY SELECT 'slot_unavailable', NULL::uuid;
        RETURN;
    END IF;
    -- One live booking per patient per provider (a closed-out booking
    -- frees re-booking); the partial unique index backs it.
    IF EXISTS (SELECT 1 FROM health_appointments a
                WHERE a.provider_id = p_provider AND a.patient = v_user
                  AND a.state IN ('requested', 'confirmed', 'disputed')) THEN
        RETURN QUERY SELECT 'duplicate_booking', NULL::uuid;
        RETURN;
    END IF;
    SELECT e.outcome, e.escrow_id INTO v_escrow_outcome, v_escrow
      FROM create_escrow(v_p.clinician, ARRAY[v_p.fee_minor]) e;
    IF v_escrow_outcome <> 'created' THEN
        RETURN QUERY SELECT v_escrow_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO health_appointments (provider_id, patient, agreed_minor,
                                     slot_start, slot_minutes, escrow_id)
    VALUES (p_provider, v_user, v_p.fee_minor, p_slot_start,
            v_p.slot_minutes, v_escrow)
    RETURNING health_appointments.appointment_id INTO v_id;
    INSERT INTO health_log (provider_id, appointment_id, actor,
                            from_state, to_state)
    VALUES (p_provider, v_id, v_user, NULL, 'requested');
    RETURN QUERY SELECT 'booked', v_id;
END $$;

-- ------------------------------------------------------------ AMD-HEA-03 --

-- The clinician confirms a requested booking. No value moves, so no
-- settlement gate — a clinician can always confirm (confirming is
-- what stops the ghost clock).
-- Outcomes: 'confirmed' | 'forbidden' | 'unknown_appointment'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION confirm_appointment(p_appointment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_a    health_appointments%ROWTYPE;
    v_p    health_providers%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_a FROM health_appointments a
     WHERE a.appointment_id = p_appointment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_appointment';
    END IF;
    SELECT * INTO v_p FROM health_providers p
     WHERE p.provider_id = v_a.provider_id;
    IF v_p.clinician <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_a.state <> 'requested' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE health_appointments
       SET state = 'confirmed', confirmed_at = now()
     WHERE appointment_id = p_appointment;
    INSERT INTO health_log (provider_id, appointment_id, actor,
                            from_state, to_state)
    VALUES (v_a.provider_id, p_appointment, v_user, 'requested',
            'confirmed');
    RETURN 'confirmed';
END $$;

-- The clinician declines a requested booking: the escrow walks the
-- guard's legal path active -> disputed -> refunded inside the one
-- call — the money always comes home. Value moves on the decline
-- path, so declining is settlement-gated.
-- Outcomes: 'declined' | 'forbidden' | 'unknown_appointment'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION decline_appointment(p_appointment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_a    health_appointments%ROWTYPE;
    v_p    health_providers%ROWTYPE;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_a FROM health_appointments a
     WHERE a.appointment_id = p_appointment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_appointment';
    END IF;
    SELECT * INTO v_p FROM health_providers p
     WHERE p.provider_id = v_a.provider_id;
    IF v_p.clinician <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_a.state <> 'requested' THEN
        RETURN 'illegal_state';
    END IF;
    -- The escrow never left 'active'; walk it through the guard's
    -- legal path to refund the untouched hold.
    UPDATE escrow_agreements
       SET state = 'disputed', disputed_at = now()
     WHERE escrow_id = v_a.escrow_id;
    PERFORM void_wallet_hold(
        (SELECT e.hold_id FROM escrow_agreements e
          WHERE e.escrow_id = v_a.escrow_id));
    UPDATE escrow_milestones
       SET state = 'refunded', resolved_at = now()
     WHERE escrow_id = v_a.escrow_id AND state = 'pending';
    UPDATE escrow_agreements
       SET state = 'refunded', resolved_at = now(), resolved_by = NULL
     WHERE escrow_id = v_a.escrow_id;
    UPDATE health_appointments
       SET state = 'declined', declined_at = now()
     WHERE appointment_id = p_appointment;
    INSERT INTO health_log (provider_id, appointment_id, actor,
                            from_state, to_state)
    VALUES (v_a.provider_id, p_appointment, v_user, 'requested',
            'declined');
    RETURN 'declined';
END $$;

-- The patient completes a confirmed appointment after the visit.
-- Delegates to release_escrow_milestone (payer-only, settlement-gated
-- there); the single release completes the escrow and the appointment
-- together.
-- Outcomes: 'completed' | 'forbidden' | 'unknown_appointment'
-- | 'illegal_state' | the release_escrow_milestone outcome verbatim.
CREATE OR REPLACE FUNCTION complete_appointment(p_appointment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_a    health_appointments%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_a FROM health_appointments a
     WHERE a.appointment_id = p_appointment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_appointment';
    END IF;
    IF v_user <> v_a.patient THEN
        RETURN 'forbidden';
    END IF;
    IF v_a.state <> 'confirmed' THEN
        RETURN 'illegal_state';
    END IF;
    v_out := release_escrow_milestone(v_a.escrow_id, 1::smallint);
    IF v_out = 'completed' THEN
        UPDATE health_appointments
           SET state = 'completed', completed_at = now()
         WHERE appointment_id = p_appointment;
        INSERT INTO health_log (provider_id, appointment_id, actor,
                                from_state, to_state)
        VALUES (v_a.provider_id, p_appointment, v_user, 'confirmed',
                'completed');
        RETURN 'completed';
    END IF;
    RETURN v_out;
END $$;

-- ------------------------------------------------------------ AMD-HEA-04 --

-- Either party disputes a live appointment; the escrow freezes until
-- moderation resolves. No value moves here, so no settlement gate — a
-- dispute must always be available.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_appointment'
-- | 'illegal_state' | the dispute_escrow outcome verbatim.
CREATE OR REPLACE FUNCTION dispute_appointment(p_appointment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_a    health_appointments%ROWTYPE;
    v_p    health_providers%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_a FROM health_appointments a
     WHERE a.appointment_id = p_appointment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_appointment';
    END IF;
    SELECT * INTO v_p FROM health_providers p
     WHERE p.provider_id = v_a.provider_id;
    IF v_user NOT IN (v_a.patient, v_p.clinician) THEN
        RETURN 'forbidden';
    END IF;
    IF v_a.state NOT IN ('requested', 'confirmed') THEN
        RETURN 'illegal_state';
    END IF;
    v_out := dispute_escrow(v_a.escrow_id);
    IF v_out <> 'disputed' THEN
        RETURN v_out;
    END IF;
    UPDATE health_appointments
       SET state = 'disputed', disputed_at = now()
     WHERE appointment_id = p_appointment;
    INSERT INTO health_log (provider_id, appointment_id, actor,
                            from_state, to_state)
    VALUES (v_a.provider_id, p_appointment, v_user, v_a.state,
            'disputed');
    RETURN 'disputed';
END $$;

-- Moderation resolves a disputed appointment by delegating to
-- resolve_escrow — the four-eyes gate (AMD-ESC-01) applies unchanged
-- above 1,000,000 minor of remaining value, and 'approval_required'
-- passes through verbatim. The appointment row itself is updated
-- inside resolve_escrow's health propagation block, so the direct and
-- the approved paths resolve identically.
-- Outcomes: 'resolved' | 'approval_required' | 'forbidden'
-- | 'invalid_decision' | 'unknown_appointment' | 'illegal_state'
-- | the resolve_escrow outcome verbatim.
CREATE OR REPLACE FUNCTION resolve_appointment(
    p_appointment uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_a    health_appointments%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_a FROM health_appointments a
     WHERE a.appointment_id = p_appointment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_appointment';
    END IF;
    IF v_a.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    v_out := resolve_escrow(v_a.escrow_id, p_decision);
    RETURN v_out;
END $$;

-- ------------------------------------------------------------ AMD-HEA-05 --

-- The lifecycle clocks: a requested appointment whose slot has passed
-- — the clinician never confirmed, a ghosted booking — walks the
-- escrow's legal path (active -> disputed -> refunded) inside the one
-- call and is declined by the clock, so the money always comes home;
-- a confirmed appointment 72 hours past its slot with no completion
-- escalates to disputed for visibility. Value moves on the refund
-- path, so the expirer refuses to run without the settlement gate.
-- Returns the number of appointments moved.
CREATE OR REPLACE FUNCTION expire_stale_appointments()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-HEA-05)';
    END IF;
    FOR r IN
        SELECT a.appointment_id, a.provider_id, a.escrow_id
          FROM health_appointments a
         WHERE a.state = 'requested'
           AND a.slot_start < now()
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
        UPDATE health_appointments
           SET state = 'declined', declined_at = now()
         WHERE appointment_id = r.appointment_id;
        INSERT INTO health_log (provider_id, appointment_id, actor,
                                from_state, to_state)
        VALUES (r.provider_id, r.appointment_id, NULL, 'requested',
                'declined');
        n := n + 1;
    END LOOP;
    FOR r IN
        SELECT a.appointment_id, a.provider_id, a.escrow_id
          FROM health_appointments a
         WHERE a.state = 'confirmed'
           AND a.slot_start < now() - interval '72 hours'
    LOOP
        -- The escrow escalates with the appointment: a disputed
        -- appointment whose escrow stayed active could never be
        -- resolved (the resolver selects on state = 'disputed') — the
        -- funds would freeze forever.
        UPDATE escrow_agreements
           SET state = 'disputed', disputed_at = now()
         WHERE escrow_id = r.escrow_id AND state = 'active';
        UPDATE health_appointments
           SET state = 'disputed', disputed_at = now()
         WHERE appointment_id = r.appointment_id;
        INSERT INTO health_log (provider_id, appointment_id, actor,
                                from_state, to_state)
        VALUES (r.provider_id, r.appointment_id, NULL, 'confirmed',
                'disputed');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- Redefined from 0050 with one addition: the AMD-HEA-04 health
-- propagation block, so the four-eyes approval path resolves
-- appointments identically to the direct path (the AMD-SVC-03
-- lesson, carried by AMD-EDU-04).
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
-- The health surface joins the export. Provider and appointment rows
-- are financial records — they survive account deletion tied to the
-- tombstone, exactly like transfers, orders, swaps, bookings,
-- savings, estate dues, loans, policies, tickets, engagements, bill
-- payments, positions and enrollments (AMD-PAY-09/14). The surface is
-- privacy-hardened by schema: the export carries booking metadata
-- only — by design there is no health data to export (AMD-VXT-03).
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
-- The health queues join reconciliation — the AMD-ESC-02
-- visibility discipline applied to appointments.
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
    );
END $$;
-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON health_providers, health_appointments, health_log
    TO presence_app;
GRANT EXECUTE ON FUNCTION create_health_provider(text, text, bigint, smallint) TO presence_app;
GRANT EXECUTE ON FUNCTION deactivate_health_provider(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION book_appointment(uuid, timestamptz) TO presence_app;
GRANT EXECUTE ON FUNCTION confirm_appointment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION decline_appointment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION complete_appointment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_appointment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_appointment(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_appointments() TO presence_app;

COMMIT;

