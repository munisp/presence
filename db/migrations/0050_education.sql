-- 0050_education.sql — SRS Addendum 001, AMD-EDU-01..06 (batch 80)
--
-- The education vertical: member-to-member courses, booked and paid by
-- milestone. A verified member lists a course — a title, a category, a
-- total price, a milestone count and a seat capacity — another verified
-- member enrolls: the FULL course price moves into an AMD-INN-03
-- milestone escrow inside the enrolling call (the escrow IS the
-- enrollment), the tutor starts delivery, and the learner releases one
-- milestone per confirmation; the last release completes the escrow and
-- the enrollment together. A dispute freezes the escrow for platform
-- moderation; the lifecycle clocks refund a ghosted enrollment at
-- 168 hours and escalate stalled delivery at 30 days. The catalogue
-- row (0041) marks education requires_kyc but NOT requires_adult — an
-- all-ages vertical like events — and default_enabled: the definers
-- re-prove KYC standing at use, and value moves exclusively through
-- the AMD-PAY-12 hold and the AMD-PAY-11 ledger — no new value
-- machinery.
--
-- AMD-EDU-01: the course catalogue is append-only and the terms are
--             immutable: a course is created open and may only close;
--             a closed course stops selling seats but never strands a
--             live enrollment — every enrollment already escrowed runs
--             to completion, cancellation or moderation independent of
--             the listing. Open courses are discoverable; closed ones
--             are party-only (the tutor and every enrolled learner).
-- AMD-EDU-02: the enrollment IS the escrow. Enrolling composes
--             create_escrow (AMD-INN-03) with the course's own price
--             split into the course's own milestone count — an even
--             split, the final milestone absorbing the remainder so the
--             parts always sum to the agreed total — placed atomically
--             inside the enrolling call (a seat is never half-bought).
--             At most one live enrollment per learner per course (a
--             closed-out seat frees re-enrollment); the seat capacity
--             is enforced inside the same definer; a member never
--             enrolls in their own course; a block in either direction
--             is an absolute refusal; KYC is re-proved on BOTH sides
--             at enrollment (the AMD-DATE-05 re-proof shape).
--             Enrolling is value exposure, so it is settlement-gated
--             (AMD-PAY-15).
-- AMD-EDU-03: the delivery cadence. The tutor starts an accepted
--             enrollment (starting is what stops the 168 h ghosting
--             clock); the learner confirms one milestone at a time —
--             confirm_enrollment_milestone delegates to
--             release_escrow_milestone (payer-only, settlement-gated
--             there), and the last release completes the escrow and
--             the enrollment together. Starting moves no value, so it
--             is deliberately NOT settlement-gated.
-- AMD-EDU-04: disputes and resolution. Either party disputes a live
--             enrollment — always available, never settlement-gated;
--             the escrow freezes until moderation resolves.
--             resolve_enrollment delegates to resolve_escrow, so the
--             AMD-ESC-01 four-eyes gate applies unchanged above
--             1,000,000 minor of remaining value; the AMD-EDU
--             propagation block inside resolve_escrow resolves the
--             enrollment identically on the direct and the approved
--             paths — refund cancels, release completes.
-- AMD-EDU-05: the lifecycle clocks. expire_stale_enrollments walks an
--             accepted enrollment older than 168 hours through the
--             guard's legal path (active → disputed → refunded) so a
--             ghosted seat always comes home; an in-progress enrollment
--             with no completion for 30 days escalates to disputed for
--             visibility. Value moves on the refund path, so the
--             expirer refuses to run without the settlement gate.
-- AMD-EDU-06: auditability. edu_log is append-only; the education
--             surface joins the DSAR export ('education' key) and
--             wallet_reconciliation gains openEducationDisputes,
--             oldestEducationDisputeSeconds and
--             stuckEducationEnrollments (AMD-ESC-02). Rows are
--             RLS-governed; every write flows through the definers.
--
-- v1 scope notes: education is deliberately member-to-member — the
-- "vetted tutor" of the catalogue row is the AMD-ONB stakeholder
-- pipeline as the upgrade path, exactly like events' professional
-- promoters. There are no free courses (every seat is escrowed), no
-- per-lesson scheduling (the milestone cadence IS the schedule), no
-- content hosting, no geo-targeting on the catalogue, and no platform
-- fee (the tutor receives the full price).

BEGIN;

-- ------------------------------------------------------------ AMD-EDU-01 --

CREATE TABLE edu_courses (
    course_id    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tutor        uuid NOT NULL REFERENCES users (user_id),
    title        text NOT NULL CHECK (char_length(title) BETWEEN 1 AND 120),
    category     text NOT NULL CHECK (category IN
                     ('tutoring', 'short_course', 'exam_prep',
                      'language', 'professional', 'other')),
    price_minor  bigint NOT NULL CHECK (price_minor BETWEEN 1 AND 5000000),
    milestones   smallint NOT NULL CHECK (milestones BETWEEN 1 AND 12),
    capacity     integer NOT NULL CHECK (capacity BETWEEN 1 AND 500),
    currency     text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state        text NOT NULL DEFAULT 'open'
                 CHECK (state IN ('open', 'closed')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    closed_at    timestamptz
);
CREATE INDEX edu_courses_tutor_idx ON edu_courses (tutor);
CREATE INDEX edu_courses_open_idx ON edu_courses (created_at)
    WHERE state = 'open';

-- ------------------------------------------------------------ AMD-EDU-02 --

CREATE TABLE edu_enrollments (
    enrollment_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    course_id    uuid NOT NULL REFERENCES edu_courses (course_id),
    learner      uuid NOT NULL REFERENCES users (user_id),
    agreed_minor bigint NOT NULL CHECK (agreed_minor > 0),
    milestones   smallint NOT NULL CHECK (milestones BETWEEN 1 AND 12),
    escrow_id    uuid NOT NULL UNIQUE REFERENCES escrow_agreements (escrow_id),
    state        text NOT NULL DEFAULT 'accepted'
                 CHECK (state IN ('accepted', 'in_progress', 'completed',
                                  'cancelled', 'disputed')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    started_at   timestamptz,
    disputed_at  timestamptz,
    completed_at timestamptz,
    cancelled_at timestamptz
);
-- One live enrollment per learner per course; a closed-out seat frees
-- re-enrollment.
CREATE UNIQUE INDEX edu_enrollments_live_idx
    ON edu_enrollments (course_id, learner)
    WHERE state IN ('accepted', 'in_progress', 'disputed');
CREATE INDEX edu_enrollments_course_idx ON edu_enrollments (course_id);
CREATE INDEX edu_enrollments_learner_idx ON edu_enrollments (learner);

-- ------------------------------------------------------------ AMD-EDU-06 --

CREATE TABLE edu_log (
    entry_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    course_id     uuid NOT NULL REFERENCES edu_courses (course_id),
    enrollment_id uuid REFERENCES edu_enrollments (enrollment_id),
    actor         uuid REFERENCES users (user_id),
    from_state    text,
    to_state      text NOT NULL,
    at            timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX edu_log_course_idx ON edu_log (course_id);
CREATE INDEX edu_log_enrollment_idx ON edu_log (enrollment_id)
    WHERE enrollment_id IS NOT NULL;

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION edu_courses_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'edu_courses is append-only (AMD-EDU-01)';
    END IF;
    IF NEW.tutor <> OLD.tutor
       OR NEW.title <> OLD.title
       OR NEW.category <> OLD.category
       OR NEW.price_minor <> OLD.price_minor
       OR NEW.milestones <> OLD.milestones
       OR NEW.capacity <> OLD.capacity
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'course terms are immutable (AMD-EDU-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.closed_at IS DISTINCT FROM OLD.closed_at THEN
            RAISE EXCEPTION 'same-state course update moves no stamps (AMD-EDU-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'open' AND NEW.state = 'closed') THEN
        RAISE EXCEPTION 'illegal course transition % -> % (AMD-EDU-01)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'closed' AND NEW.closed_at IS NULL THEN
        RAISE EXCEPTION 'closed course requires closed_at (AMD-EDU-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER edu_courses_guard
    BEFORE UPDATE OR DELETE ON edu_courses
    FOR EACH ROW EXECUTE FUNCTION edu_courses_guard();

CREATE OR REPLACE FUNCTION edu_enrollments_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'edu_enrollments is append-only (AMD-EDU-02)';
    END IF;
    IF NEW.course_id <> OLD.course_id
       OR NEW.learner <> OLD.learner
       OR NEW.agreed_minor <> OLD.agreed_minor
       OR NEW.milestones <> OLD.milestones
       OR NEW.escrow_id <> OLD.escrow_id
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'enrollment terms are immutable (AMD-EDU-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.started_at IS DISTINCT FROM OLD.started_at
           OR NEW.disputed_at IS DISTINCT FROM OLD.disputed_at
           OR NEW.completed_at IS DISTINCT FROM OLD.completed_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at THEN
            RAISE EXCEPTION 'same-state enrollment update moves no stamps (AMD-EDU-02)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'accepted'
             AND NEW.state IN ('in_progress', 'cancelled', 'disputed'))
            OR (OLD.state = 'in_progress'
                AND NEW.state IN ('completed', 'disputed'))
            OR (OLD.state = 'disputed'
                AND NEW.state IN ('completed', 'cancelled'))) THEN
        RAISE EXCEPTION 'illegal enrollment transition % -> % (AMD-EDU-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'in_progress' AND NEW.started_at IS NULL THEN
        RAISE EXCEPTION 'started enrollment requires started_at (AMD-EDU-03)';
    END IF;
    IF NEW.state = 'disputed' AND NEW.disputed_at IS NULL THEN
        RAISE EXCEPTION 'disputed enrollment requires disputed_at (AMD-EDU-04)';
    END IF;
    IF NEW.state = 'completed' AND NEW.completed_at IS NULL THEN
        RAISE EXCEPTION 'completed enrollment requires completed_at (AMD-EDU-03)';
    END IF;
    IF NEW.state = 'cancelled' AND NEW.cancelled_at IS NULL THEN
        RAISE EXCEPTION 'cancelled enrollment requires cancelled_at (AMD-EDU-04)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER edu_enrollments_guard
    BEFORE UPDATE OR DELETE ON edu_enrollments
    FOR EACH ROW EXECUTE FUNCTION edu_enrollments_guard();

CREATE OR REPLACE FUNCTION edu_log_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'edu_log is append-only (AMD-EDU-06)';
END $$;
CREATE TRIGGER edu_log_guard
    BEFORE UPDATE OR DELETE ON edu_log
    FOR EACH ROW EXECUTE FUNCTION edu_log_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE edu_courses ENABLE ROW LEVEL SECURITY;
ALTER TABLE edu_enrollments ENABLE ROW LEVEL SECURITY;
ALTER TABLE edu_log ENABLE ROW LEVEL SECURITY;

-- Open courses are discoverable (a learner must be able to find a
-- course before enrolling); everything past open is party-only — the
-- tutor and every enrolled learner — with platform moderation reading
-- all. No write policies — every write flows through the definers.
CREATE POLICY edu_courses_read ON edu_courses
    FOR SELECT USING (state = 'open' OR app_moderator()
                      OR tutor = app_user() OR EXISTS (
        SELECT 1 FROM edu_enrollments n
         WHERE n.course_id = edu_courses.course_id
           AND n.learner = app_user()));
CREATE POLICY edu_enrollments_read ON edu_enrollments
    FOR SELECT USING (app_moderator() OR learner = app_user()
                      OR EXISTS (
        SELECT 1 FROM edu_courses c
         WHERE c.course_id = edu_enrollments.course_id
           AND c.tutor = app_user()));
CREATE POLICY edu_log_read ON edu_log
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM edu_courses c
         WHERE c.course_id = edu_log.course_id
           AND (c.tutor = app_user() OR EXISTS (
               SELECT 1 FROM edu_enrollments n
                WHERE n.course_id = c.course_id
                  AND n.learner = app_user()))));

-- ------------------------------------------------------------ AMD-EDU-01 --

-- List a course. No value moves, so no settlement gate; the catalogue
-- marks education requires_kyc (NOT requires_adult), and the definer
-- re-proves the standing at use (the AMD-VERT eligibility discipline).
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'invalid_title'
-- | 'invalid_category' | 'invalid_price' | 'invalid_milestones'
-- | 'invalid_capacity'.
CREATE OR REPLACE FUNCTION create_course(
    p_title text, p_category text, p_price_minor bigint,
    p_milestones smallint, p_capacity integer)
RETURNS TABLE(outcome text, course_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_kyc  boolean;
    v_id   uuid;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT u.kyc_state = 'verified' INTO v_kyc
      FROM users u WHERE u.user_id = v_user;
    IF v_kyc IS NOT TRUE THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    IF p_title IS NULL
       OR char_length(btrim(p_title)) NOT BETWEEN 1 AND 120 THEN
        RETURN QUERY SELECT 'invalid_title', NULL::uuid;
        RETURN;
    END IF;
    IF p_category IS NULL OR p_category NOT IN
       ('tutoring', 'short_course', 'exam_prep', 'language',
        'professional', 'other') THEN
        RETURN QUERY SELECT 'invalid_category', NULL::uuid;
        RETURN;
    END IF;
    IF p_price_minor IS NULL
       OR p_price_minor < 1 OR p_price_minor > 5000000 THEN
        RETURN QUERY SELECT 'invalid_price', NULL::uuid;
        RETURN;
    END IF;
    IF p_milestones IS NULL OR p_milestones < 1 OR p_milestones > 12 THEN
        RETURN QUERY SELECT 'invalid_milestones', NULL::uuid;
        RETURN;
    END IF;
    IF p_capacity IS NULL OR p_capacity < 1 OR p_capacity > 500 THEN
        RETURN QUERY SELECT 'invalid_capacity', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO edu_courses (tutor, title, category, price_minor,
                             milestones, capacity)
    VALUES (v_user, btrim(p_title), p_category, p_price_minor,
            p_milestones, p_capacity)
    RETURNING edu_courses.course_id INTO v_id;
    INSERT INTO edu_log (course_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'open');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Close an open course: stops selling seats, but never strands a live
-- enrollment — every escrowed seat runs on independent of the listing.
-- No value moves, so no settlement gate.
-- Outcomes: 'closed' | 'forbidden' | 'unknown_course' | 'illegal_state'.
CREATE OR REPLACE FUNCTION close_course(p_course uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    edu_courses%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_c FROM edu_courses c
     WHERE c.course_id = p_course FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_course';
    END IF;
    IF v_c.tutor <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_c.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE edu_courses
       SET state = 'closed', closed_at = now()
     WHERE course_id = p_course;
    INSERT INTO edu_log (course_id, actor, from_state, to_state)
    VALUES (p_course, v_user, 'open', 'closed');
    RETURN 'closed';
END $$;

-- ------------------------------------------------------------ AMD-EDU-02 --

-- Enroll in a course: the FULL price moves into an AMD-INN-03 milestone
-- escrow in the same call — the escrow IS the enrollment (a seat is
-- never half-bought). The milestone split is the course's own: an even
-- split, the final milestone absorbing the remainder so the parts
-- always sum to the agreed total (the AMD-SVC-02 discipline). Capacity
-- and the one-live-enrollment discipline are enforced here; a block in
-- either direction against the tutor is an absolute refusal; KYC is
-- re-proved on BOTH sides. Enrolling is value exposure, so it is
-- settlement-gated.
-- Outcome 'enrolled' carries the enrollment id; other outcomes:
-- 'forbidden' | 'kyc_required' | 'unknown_course' | 'illegal_state'
-- | 'self_enrollment' | 'blocked' | 'sold_out' | 'duplicate_enrollment'
-- | the create_escrow outcomes verbatim.
CREATE OR REPLACE FUNCTION enroll_course(p_course uuid)
RETURNS TABLE(outcome text, enrollment_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user     uuid := app_user();
    v_kyc      boolean;
    v_c        edu_courses%ROWTYPE;
    v_seats    bigint;
    v_amounts  bigint[] := ARRAY[]::bigint[];
    v_base     bigint;
    v_i        integer;
    v_escrow   uuid;
    v_escrow_outcome text;
    v_id       uuid;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT u.kyc_state = 'verified' INTO v_kyc
      FROM users u WHERE u.user_id = v_user;
    IF v_kyc IS NOT TRUE THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_c FROM edu_courses c
     WHERE c.course_id = p_course FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_course', NULL::uuid;
        RETURN;
    END IF;
    IF v_c.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    IF v_c.tutor = v_user THEN
        RETURN QUERY SELECT 'self_enrollment', NULL::uuid;
        RETURN;
    END IF;
    -- The tutor must still be KYC-verified — states can move after the
    -- course was listed (the AMD-DATE-05 re-proof shape).
    SELECT u.kyc_state = 'verified' INTO v_kyc
      FROM users u WHERE u.user_id = v_c.tutor;
    IF v_kyc IS NOT TRUE THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    -- A block in either direction is an absolute refusal.
    IF EXISTS (SELECT 1 FROM blocks b
                WHERE (b.blocker = LEAST(v_user, v_c.tutor)
                       AND b.blocked = GREATEST(v_user, v_c.tutor))
                   OR (b.blocked = LEAST(v_user, v_c.tutor)
                       AND b.blocker = GREATEST(v_user, v_c.tutor))) THEN
        RETURN QUERY SELECT 'blocked', NULL::uuid;
        RETURN;
    END IF;
    SELECT count(*) INTO v_seats FROM edu_enrollments n
     WHERE n.course_id = p_course
       AND n.state IN ('accepted', 'in_progress', 'disputed');
    IF v_seats >= v_c.capacity THEN
        RETURN QUERY SELECT 'sold_out', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM edu_enrollments n
                WHERE n.course_id = p_course AND n.learner = v_user
                  AND n.state IN ('accepted', 'in_progress', 'disputed')) THEN
        RETURN QUERY SELECT 'duplicate_enrollment', NULL::uuid;
        RETURN;
    END IF;
    -- Even split; the final milestone absorbs the remainder so the parts
    -- always sum to the agreed total.
    v_base := v_c.price_minor / v_c.milestones;
    FOR v_i IN 1..v_c.milestones LOOP
        v_amounts := v_amounts
            || (v_base + CASE WHEN v_i = v_c.milestones
                              THEN v_c.price_minor - v_base * v_c.milestones
                              ELSE 0 END);
    END LOOP;
    SELECT e.outcome, e.escrow_id INTO v_escrow_outcome, v_escrow
      FROM create_escrow(v_c.tutor, v_amounts) e;
    IF v_escrow_outcome <> 'created' THEN
        RETURN QUERY SELECT v_escrow_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO edu_enrollments (course_id, learner, agreed_minor,
                                 milestones, escrow_id)
    VALUES (p_course, v_user, v_c.price_minor, v_c.milestones, v_escrow)
    RETURNING edu_enrollments.enrollment_id INTO v_id;
    INSERT INTO edu_log (course_id, enrollment_id, actor, from_state,
                         to_state)
    VALUES (p_course, v_id, v_user, NULL, 'accepted');
    RETURN QUERY SELECT 'enrolled', v_id;
END $$;

-- ------------------------------------------------------------ AMD-EDU-03 --

-- The tutor marks delivery begun. No value moves, so no settlement
-- gate — a tutor can always start (starting is what stops the 168 h
-- ghosting clock).
-- Outcomes: 'started' | 'forbidden' | 'unknown_enrollment'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION start_enrollment(p_enrollment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_n    edu_enrollments%ROWTYPE;
    v_c    edu_courses%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_n FROM edu_enrollments n
     WHERE n.enrollment_id = p_enrollment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_enrollment';
    END IF;
    SELECT * INTO v_c FROM edu_courses c
     WHERE c.course_id = v_n.course_id;
    IF v_c.tutor <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_n.state <> 'accepted' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE edu_enrollments
       SET state = 'in_progress', started_at = now()
     WHERE enrollment_id = p_enrollment;
    INSERT INTO edu_log (course_id, enrollment_id, actor, from_state,
                         to_state)
    VALUES (v_n.course_id, p_enrollment, v_user, 'accepted',
            'in_progress');
    RETURN 'started';
END $$;

-- The learner releases one milestone as delivery completes. Delegates
-- to release_escrow_milestone (payer-only, settlement-gated there);
-- the last release completes the escrow and the enrollment together.
-- Outcomes: 'confirmed' | 'completed' | 'forbidden'
-- | 'unknown_enrollment' | 'illegal_state'
-- | the release_escrow_milestone outcome verbatim.
CREATE OR REPLACE FUNCTION confirm_enrollment_milestone(
    p_enrollment uuid, p_milestone smallint)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_n    edu_enrollments%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_n FROM edu_enrollments n
     WHERE n.enrollment_id = p_enrollment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_enrollment';
    END IF;
    IF v_user <> v_n.learner THEN
        RETURN 'forbidden';
    END IF;
    IF v_n.state <> 'in_progress' THEN
        RETURN 'illegal_state';
    END IF;
    v_out := release_escrow_milestone(v_n.escrow_id, p_milestone);
    IF v_out = 'released' THEN
        INSERT INTO edu_log (course_id, enrollment_id, actor, from_state,
                             to_state)
        VALUES (v_n.course_id, p_enrollment, v_user, 'in_progress',
                'milestone_confirmed');
        RETURN 'confirmed';
    END IF;
    IF v_out = 'completed' THEN
        UPDATE edu_enrollments
           SET state = 'completed', completed_at = now()
         WHERE enrollment_id = p_enrollment;
        INSERT INTO edu_log (course_id, enrollment_id, actor, from_state,
                             to_state)
        VALUES (v_n.course_id, p_enrollment, v_user, 'in_progress',
                'completed');
        RETURN 'completed';
    END IF;
    RETURN v_out;
END $$;

-- ------------------------------------------------------------ AMD-EDU-04 --

-- Either party disputes a live enrollment; the escrow freezes until
-- moderation resolves. No value moves here, so no settlement gate — a
-- dispute must always be available.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_enrollment'
-- | 'illegal_state' | the dispute_escrow outcome verbatim.
CREATE OR REPLACE FUNCTION dispute_enrollment(p_enrollment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_n    edu_enrollments%ROWTYPE;
    v_c    edu_courses%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_n FROM edu_enrollments n
     WHERE n.enrollment_id = p_enrollment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_enrollment';
    END IF;
    SELECT * INTO v_c FROM edu_courses c
     WHERE c.course_id = v_n.course_id;
    IF v_user NOT IN (v_n.learner, v_c.tutor) THEN
        RETURN 'forbidden';
    END IF;
    IF v_n.state NOT IN ('accepted', 'in_progress') THEN
        RETURN 'illegal_state';
    END IF;
    v_out := dispute_escrow(v_n.escrow_id);
    IF v_out <> 'disputed' THEN
        RETURN v_out;
    END IF;
    UPDATE edu_enrollments
       SET state = 'disputed', disputed_at = now()
     WHERE enrollment_id = p_enrollment;
    INSERT INTO edu_log (course_id, enrollment_id, actor, from_state,
                         to_state)
    VALUES (v_n.course_id, p_enrollment, v_user, v_n.state, 'disputed');
    RETURN 'disputed';
END $$;

-- Moderation resolves a disputed enrollment by delegating to
-- resolve_escrow — the four-eyes gate (AMD-ESC-01) applies unchanged
-- above 1,000,000 minor of remaining value, and 'approval_required'
-- passes through verbatim. The enrollment row itself is updated inside
-- resolve_escrow's education propagation block, so the direct and the
-- approved paths resolve identically.
-- Outcomes: 'resolved' | 'approval_required' | 'forbidden'
-- | 'invalid_decision' | 'unknown_enrollment' | 'illegal_state'
-- | the resolve_escrow outcome verbatim.
CREATE OR REPLACE FUNCTION resolve_enrollment(
    p_enrollment uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_n    edu_enrollments%ROWTYPE;
    v_out  text;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_n FROM edu_enrollments n
     WHERE n.enrollment_id = p_enrollment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_enrollment';
    END IF;
    IF v_n.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    v_out := resolve_escrow(v_n.escrow_id, p_decision);
    RETURN v_out;
END $$;

-- ------------------------------------------------------------ AMD-EDU-05 --

-- The lifecycle clocks: an accepted enrollment the tutor never started
-- auto-refunds at 168 h (the escrow walks active -> disputed ->
-- refunded inside the one call — the guard's legal path); an
-- in-progress enrollment with no completion for 30 days escalates to
-- disputed for visibility. Value moves on the refund path, so the
-- expirer refuses to run without the settlement gate. Returns the
-- number of enrollments moved.
CREATE OR REPLACE FUNCTION expire_stale_enrollments()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-EDU-05)';
    END IF;
    FOR r IN
        SELECT n.enrollment_id, n.course_id, n.escrow_id
          FROM edu_enrollments n
         WHERE n.state = 'accepted'
           AND n.created_at < now() - interval '168 hours'
    LOOP
        -- The escrow never left 'active'; walk it through the guard's
        -- legal path to refund the untouched hold.
        UPDATE escrow_agreements
           SET state = 'disputed', disputed_at = now()
         WHERE escrow_id = r.escrow_id;
        PERFORM void_wallet_hold(
            (SELECT a.hold_id FROM escrow_agreements a
              WHERE a.escrow_id = r.escrow_id));
        UPDATE escrow_milestones
           SET state = 'refunded', resolved_at = now()
         WHERE escrow_id = r.escrow_id AND state = 'pending';
        UPDATE escrow_agreements
           SET state = 'refunded', resolved_at = now(), resolved_by = NULL
         WHERE escrow_id = r.escrow_id;
        UPDATE edu_enrollments
           SET state = 'cancelled', cancelled_at = now()
         WHERE enrollment_id = r.enrollment_id;
        INSERT INTO edu_log (course_id, enrollment_id, actor, from_state,
                             to_state)
        VALUES (r.course_id, r.enrollment_id, NULL, 'accepted',
                'cancelled');
        n := n + 1;
    END LOOP;
    FOR r IN
        SELECT n.enrollment_id, n.course_id, n.escrow_id
          FROM edu_enrollments n
         WHERE n.state = 'in_progress'
           AND n.started_at < now() - interval '30 days'
    LOOP
        -- The escrow escalates with the enrollment: a disputed
        -- enrollment whose escrow stayed active could never be
        -- resolved (the resolver selects on state = 'disputed') — the
        -- funds would freeze forever.
        UPDATE escrow_agreements
           SET state = 'disputed', disputed_at = now()
         WHERE escrow_id = r.escrow_id AND state = 'active';
        UPDATE edu_enrollments
           SET state = 'disputed', disputed_at = now()
         WHERE enrollment_id = r.enrollment_id;
        INSERT INTO edu_log (course_id, enrollment_id, actor, from_state,
                             to_state)
        VALUES (r.course_id, r.enrollment_id, NULL, 'in_progress',
                'disputed');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- Redefined from 0036 with one addition: the AMD-EDU-04 education
-- propagation block, so the four-eyes approval path resolves
-- enrollments identically to the direct path (the AMD-SVC-03 lesson).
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
-- The education surface joins the export. Course and enrollment rows
-- are financial records — they survive account deletion tied to the
-- tombstone, exactly like transfers, orders, swaps, bookings,
-- savings, estate dues, loans, policies, tickets, engagements, bill
-- payments and positions (AMD-PAY-09/14).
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
-- The education queues join reconciliation — the AMD-ESC-02
-- visibility discipline applied to courses.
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
    );
END $$;
-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON edu_courses, edu_enrollments, edu_log
    TO presence_app;
GRANT EXECUTE ON FUNCTION create_course(text, text, bigint, smallint, integer) TO presence_app;
GRANT EXECUTE ON FUNCTION close_course(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION enroll_course(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION start_enrollment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION confirm_enrollment_milestone(uuid, smallint) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_enrollment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_enrollment(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_enrollments() TO presence_app;

COMMIT;
