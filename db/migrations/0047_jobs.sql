-- 0047_jobs.sql — SRS Addendum 001, AMD-JOB-01..06 (batch 77)
--
-- The jobs vertical: member-to-member gig work. A verified member posts
-- a gig — a bounded title, a governed category, a fixed pay 1..5,000,000
-- minor units NGN and a needed-by time up to 90 days out — another
-- verified member accepts it, and the POSTER's pay sits in an
-- AMD-PAY-12 hold from the moment of acceptance until the poster
-- completes the job (engaged engagements pay out to the worker) or the
-- job is cancelled (every live engagement refunds to the poster). Value
-- moves exclusively through the hold and the AMD-PAY-11 ledger inside
-- the AMD-PAY-15 settlement gate — no new value machinery.
--
-- AMD-JOB-01  the listing and its terms: job_listings pins the poster,
--             the bounded title/pay/needed-by and a governed category
--             vocabulary, and the state machine
--             open -> completed|cancelled — terms immutable,
--             transitions DB-enforced. job_log is append-only. The
--             catalogue row marks jobs requires_kyc (NOT
--             requires_adult); listing creation re-proves the standing
--             at use (the AMD-VERT discipline: the gate enforces the
--             member's own choice, the definer proves the standing).
-- AMD-JOB-02  the escrowed engagement: accepting a job places the
--             POSTER's hold at the displayed pay in one definer — the
--             displayed pay IS the held pay, what you see is what
--             moves. The pay was committed when the poster listed the
--             job at those terms; acceptance merely activates the
--             escrow. At most one LIVE engagement per job (v1 is
--             single-worker; a refunded engagement is history and the
--             job stays open for another worker). Blocks gate
--             acceptance in either direction (the AMD-SAV-01
--             LEAST/GREATEST discipline): gig work is a pairwise
--             surface.
-- AMD-JOB-03  the done stamp: the worker marks the engagement done —
--             an attestation stamp, never a value movement, so no
--             settlement gate. The stamp lands once, only while
--             engaged; an engaged engagement never stamps twice.
-- AMD-JOB-04  completion and cancellation: once every live engagement
--             is done-stamped the poster completes the job — every
--             ENGAGED engagement pays out to its worker in one definer
--             (disputed engagements stay put for moderation). The
--             poster may instead cancel — every live engagement
--             (engaged or disputed) refunds in one definer. Both move
--             value, so both are settlement-gated, and both are atomic
--             across the whole engagement list: a job never
--             half-settles.
-- AMD-JOB-05  dispute and moderation: EITHER party disputes a live
--             engagement — the worker disputes non-delivery of the
--             terms, the poster disputes non-delivery of the work —
--             always available, no settlement gate, a dispute never
--             moves value (the AMD-EST-02 discipline). Platform
--             moderation resolves a dispute deterministically:
--             'refund' voids the hold back to the poster, 'release'
--             pays the worker. A dispute only ever sits over one
--             ENGAGED hold, so the value is resolvable both ways at any
--             moment.
-- AMD-JOB-06  the clocks and record-keeping: an open job whose
--             needed-by passed 30 days ago cancels on the sweep and
--             every live engagement refunds — the expirer refuses to
--             run without the settlement gate (housekeeping is
--             operator-gated everywhere). job_log is append-only; the
--             jobs surface joins the DSAR export ('jobs' key) and
--             wallet_reconciliation gains openJobDisputes,
--             oldestJobDisputeSeconds and stuckJobEngagements.
--
-- v1 scope notes: jobs are deliberately member-to-member — professional
-- employers and agencies ride the AMD-ONB stakeholder pipeline as the
-- upgrade path. There is one worker per job (no crews or multi-slot
-- postings; the catalogue summary's milestone/shift language is the
-- upgrade path, v1 pays in one escrowed sum), no hourly rates (pay is
-- fixed up-front — the displayed pay is the held pay), no application
-- queue or shortlisting (acceptance is first-come, and the poster
-- keeps the cancel lever until completion), no geo-targeting on the
-- listing itself (discovery rides the existing proximity surfaces; the
-- listing stores no new location data), no recurring jobs, and no
-- platform fee on gigs in v1.

BEGIN;

-- ------------------------------------------------------------ AMD-JOB-01 --

CREATE TABLE job_listings (
    job_id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    poster             uuid NOT NULL REFERENCES users (user_id),
    title              text NOT NULL
                       CHECK (char_length(title) BETWEEN 1 AND 120),
    category           text NOT NULL
                       CHECK (category IN ('delivery', 'errand',
                                           'tutoring', 'repairs',
                                           'cleaning', 'other')),
    pay_minor          bigint NOT NULL
                       CHECK (pay_minor BETWEEN 1 AND 5000000),
    needed_by          timestamptz NOT NULL,
    currency           text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state              text NOT NULL DEFAULT 'open'
                       CHECK (state IN ('open', 'completed',
                                        'cancelled')),
    created_at         timestamptz NOT NULL DEFAULT now(),
    completed_at       timestamptz,
    cancelled_at       timestamptz
);
CREATE INDEX job_listings_state_idx ON job_listings (state)
    WHERE state = 'open';
CREATE INDEX job_listings_poster_idx ON job_listings (poster);
CREATE INDEX job_listings_needed_by_idx ON job_listings (needed_by);

-- ------------------------------------------------------------ AMD-JOB-02 --

CREATE TABLE job_engagements (
    engagement_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    job_id        uuid NOT NULL REFERENCES job_listings (job_id),
    worker        uuid NOT NULL REFERENCES users (user_id),
    pay_minor     bigint NOT NULL CHECK (pay_minor > 0),
    hold_id       uuid UNIQUE REFERENCES wallet_holds (hold_id),
    state         text NOT NULL DEFAULT 'engaged'
                  CHECK (state IN ('engaged', 'paid', 'refunded',
                                   'disputed')),
    created_at    timestamptz NOT NULL DEFAULT now(),
    done_at       timestamptz,
    disputed_at   timestamptz,
    resolved_at   timestamptz
);
-- At most one LIVE engagement per job: v1 is single-worker, and a
-- refunded engagement is history — the job stays open for another
-- worker (AMD-JOB-02).
CREATE UNIQUE INDEX job_engagements_live_idx
    ON job_engagements (job_id)
    WHERE state IN ('engaged', 'disputed');
CREATE INDEX job_engagements_job_idx ON job_engagements (job_id);
CREATE INDEX job_engagements_worker_idx ON job_engagements (worker);

CREATE TABLE job_log (
    entry_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id        uuid NOT NULL REFERENCES job_listings (job_id),
    engagement_id uuid REFERENCES job_engagements (engagement_id),
    actor         uuid REFERENCES users (user_id),
    from_state    text,
    to_state      text NOT NULL,
    at            timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX job_log_job_idx ON job_log (job_id);
CREATE INDEX job_log_engagement_idx ON job_log (engagement_id)
    WHERE engagement_id IS NOT NULL;

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION job_listings_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'job_listings is append-only (AMD-JOB-01)';
    END IF;
    IF NEW.poster <> OLD.poster
       OR NEW.title <> OLD.title
       OR NEW.category <> OLD.category
       OR NEW.pay_minor <> OLD.pay_minor
       OR NEW.needed_by <> OLD.needed_by
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'job terms are immutable (AMD-JOB-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.completed_at IS DISTINCT FROM OLD.completed_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at THEN
            RAISE EXCEPTION 'same-state job update moves no stamps (AMD-JOB-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'open'
            AND NEW.state IN ('completed', 'cancelled')) THEN
        RAISE EXCEPTION 'illegal job transition % -> % (AMD-JOB-01)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'completed' AND NEW.completed_at IS NULL THEN
        RAISE EXCEPTION 'completed job requires completed_at (AMD-JOB-01)';
    END IF;
    IF NEW.state = 'cancelled' AND NEW.cancelled_at IS NULL THEN
        RAISE EXCEPTION 'cancelled job requires cancelled_at (AMD-JOB-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER job_listings_guard
    BEFORE UPDATE OR DELETE ON job_listings
    FOR EACH ROW EXECUTE FUNCTION job_listings_guard();

CREATE OR REPLACE FUNCTION job_engagements_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'job_engagements is append-only (AMD-JOB-02)';
    END IF;
    IF NEW.job_id <> OLD.job_id
       OR NEW.worker <> OLD.worker
       OR NEW.pay_minor <> OLD.pay_minor
       OR NEW.created_at <> OLD.created_at
       OR NEW.hold_id IS DISTINCT FROM OLD.hold_id THEN
        RAISE EXCEPTION 'engagement terms are immutable (AMD-JOB-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- The done stamp lands once, only while engaged; nothing else
        -- moves.
        IF NEW.disputed_at IS DISTINCT FROM OLD.disputed_at
           OR NEW.resolved_at IS DISTINCT FROM OLD.resolved_at THEN
            RAISE EXCEPTION 'same-state engagement update moves no stamps (AMD-JOB-02)';
        END IF;
        IF NEW.done_at IS DISTINCT FROM OLD.done_at
           AND NOT (OLD.state = 'engaged'
                    AND OLD.done_at IS NULL
                    AND NEW.done_at IS NOT NULL) THEN
            RAISE EXCEPTION 'the done stamp lands once, only while engaged (AMD-JOB-03)';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.done_at IS DISTINCT FROM OLD.done_at THEN
        RAISE EXCEPTION 'a transition never moves the done stamp (AMD-JOB-03)';
    END IF;
    IF NOT ((OLD.state = 'engaged' AND NEW.state IN ('paid', 'refunded',
                                                     'disputed'))
            OR (OLD.state = 'disputed'
                AND NEW.state IN ('paid', 'refunded'))) THEN
        RAISE EXCEPTION 'illegal engagement transition % -> % (AMD-JOB-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'disputed' AND NEW.disputed_at IS NULL THEN
        RAISE EXCEPTION 'disputed engagement requires disputed_at (AMD-JOB-05)';
    END IF;
    IF NEW.state IN ('paid', 'refunded') AND NEW.resolved_at IS NULL THEN
        RAISE EXCEPTION 'resolved engagement requires resolved_at (AMD-JOB-04)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER job_engagements_guard
    BEFORE UPDATE OR DELETE ON job_engagements
    FOR EACH ROW EXECUTE FUNCTION job_engagements_guard();

CREATE OR REPLACE FUNCTION job_log_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'job_log is append-only (AMD-JOB-06)';
END $$;
CREATE TRIGGER job_log_guard
    BEFORE UPDATE OR DELETE ON job_log
    FOR EACH ROW EXECUTE FUNCTION job_log_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE job_listings ENABLE ROW LEVEL SECURITY;
ALTER TABLE job_engagements ENABLE ROW LEVEL SECURITY;
ALTER TABLE job_log ENABLE ROW LEVEL SECURITY;

-- Open listings are discoverable (a worker must be able to find a gig
-- before accepting it); everything past open is party-only — the poster
-- and the engaged worker — with platform moderation reading all. No
-- write policies — every write flows through the definers.
CREATE POLICY job_listings_read ON job_listings
    FOR SELECT USING (state = 'open' OR app_moderator()
                      OR poster = app_user() OR EXISTS (
        SELECT 1 FROM job_engagements g
         WHERE g.job_id = job_listings.job_id
           AND g.worker = app_user()));
CREATE POLICY job_engagements_read ON job_engagements
    FOR SELECT USING (app_moderator() OR worker = app_user()
                      OR EXISTS (
        SELECT 1 FROM job_listings j
         WHERE j.job_id = job_engagements.job_id
           AND j.poster = app_user()));
CREATE POLICY job_log_read ON job_log
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM job_listings j
         WHERE j.job_id = job_log.job_id
           AND (j.poster = app_user() OR EXISTS (
               SELECT 1 FROM job_engagements g
                WHERE g.job_id = j.job_id
                  AND g.worker = app_user()))));

-- --------------------------------------------------------- lifecycle -----

-- Post a gig. No value moves, so no settlement gate; the catalogue
-- marks jobs requires_kyc (not requires_adult), and the definer proves
-- the standing at use (the AMD-VERT eligibility discipline). The
-- needed-by must be in the future and at most 90 days out.
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'invalid_title'
-- | 'invalid_category' | 'invalid_pay' | 'invalid_needed_by'.
CREATE OR REPLACE FUNCTION create_job(
    p_title text, p_category text, p_pay_minor bigint,
    p_needed_by timestamptz)
RETURNS TABLE(outcome text, job_id uuid)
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
       ('delivery', 'errand', 'tutoring', 'repairs', 'cleaning',
        'other') THEN
        RETURN QUERY SELECT 'invalid_category', NULL::uuid;
        RETURN;
    END IF;
    IF p_pay_minor IS NULL
       OR p_pay_minor < 1 OR p_pay_minor > 5000000 THEN
        RETURN QUERY SELECT 'invalid_pay', NULL::uuid;
        RETURN;
    END IF;
    IF p_needed_by IS NULL OR p_needed_by <= now()
       OR p_needed_by > now() + interval '90 days' THEN
        RETURN QUERY SELECT 'invalid_needed_by', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO job_listings (poster, title, category, pay_minor,
                              needed_by)
    VALUES (v_user, btrim(p_title), p_category, p_pay_minor,
            p_needed_by)
    RETURNING job_listings.job_id INTO v_id;
    INSERT INTO job_log (job_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'open');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- ------------------------------------------------------------ AMD-JOB-04 --

-- Internal: void a hold and move its amount between two members'
-- wallets with fresh ledger sums (the AMD-EST-02 transfer discipline).
-- Runs inside complete_job and the moderated release; NOT granted to
-- presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _job_pay_held(
    p_hold uuid, p_payer uuid, p_recipient uuid, p_amount bigint)
RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_payer_wallet     uuid;
    v_recipient_wallet uuid;
    v_balance          bigint;
BEGIN
    SELECT w.wallet_id INTO v_recipient_wallet FROM wallets w
     WHERE w.owner = p_recipient AND w.kind = 'user'
       AND w.status = 'active';
    IF v_recipient_wallet IS NULL THEN
        RAISE EXCEPTION 'recipient wallet unavailable (AMD-JOB-04)';
    END IF;
    PERFORM void_wallet_hold(p_hold);
    SELECT w.wallet_id INTO v_payer_wallet FROM wallets w
     WHERE w.owner = p_payer AND w.kind = 'user' AND w.status = 'active';
    IF v_payer_wallet IS NULL THEN
        RAISE EXCEPTION 'payer wallet unavailable (AMD-JOB-04)';
    END IF;
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_payer_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_payer_wallet, 'transfer_out', p_amount,
            v_balance - p_amount);
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_recipient_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_recipient_wallet, 'transfer_in', p_amount,
            v_balance + p_amount);
END $$;

-- Cancel an open job: every live engagement — engaged or disputed —
-- refunds to the poster in one definer, so a cancellation never
-- half-refunds. Refunding is value movement, so cancellation is
-- settlement-gated.
-- Outcomes: 'cancelled' | 'forbidden' | 'unknown_job'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION cancel_job(p_job uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_j    job_listings%ROWTYPE;
    r      record;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_j FROM job_listings j
     WHERE j.job_id = p_job FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_job';
    END IF;
    IF v_j.poster <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_j.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    FOR r IN
        SELECT g.engagement_id, g.hold_id, g.state FROM job_engagements g
         WHERE g.job_id = p_job AND g.state IN ('engaged', 'disputed')
    LOOP
        PERFORM void_wallet_hold(r.hold_id);
        UPDATE job_engagements
           SET state = 'refunded', resolved_at = now()
         WHERE engagement_id = r.engagement_id;
        INSERT INTO job_log (job_id, engagement_id, actor, from_state,
                             to_state)
        VALUES (p_job, r.engagement_id, v_user, r.state, 'refunded');
    END LOOP;
    UPDATE job_listings
       SET state = 'cancelled', cancelled_at = now()
     WHERE job_id = p_job;
    INSERT INTO job_log (job_id, actor, from_state, to_state)
    VALUES (p_job, v_user, 'open', 'cancelled');
    RETURN 'cancelled';
END $$;

-- ------------------------------------------------------------ AMD-JOB-02 --

-- Accept a gig: the POSTER's hold is placed at the displayed pay in one
-- definer — the displayed pay IS the held pay, committed when the
-- poster listed the job at those terms. The acceptance window closes at
-- needed_by; a block in either direction against the poster is an
-- absolute refusal; a member never accepts their own job; at most one
-- live engagement per job. Accepting moves value (the poster's), so it
-- is settlement-gated and re-proves the worker's KYC.
-- Outcome 'accepted' carries the engagement id; other outcomes:
-- 'forbidden' | 'kyc_required' | 'unknown_job' | 'illegal_state'
-- | 'listing_expired' | 'self_accept' | 'blocked' | 'job_taken'
-- | 'poster_wallet_unavailable' | the place_wallet_hold outcomes.
CREATE OR REPLACE FUNCTION accept_job(p_job uuid)
RETURNS TABLE(outcome text, engagement_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user   uuid := app_user();
    v_kyc    boolean;
    v_j      job_listings%ROWTYPE;
    v_wallet uuid;
    v_hold_outcome text;
    v_hold   uuid;
    v_id     uuid;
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
    SELECT * INTO v_j FROM job_listings j
     WHERE j.job_id = p_job FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_job', NULL::uuid;
        RETURN;
    END IF;
    IF v_j.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    IF v_j.needed_by <= now() THEN
        RETURN QUERY SELECT 'listing_expired', NULL::uuid;
        RETURN;
    END IF;
    IF v_j.poster = v_user THEN
        RETURN QUERY SELECT 'self_accept', NULL::uuid;
        RETURN;
    END IF;
    -- A block in either direction is an absolute refusal.
    IF EXISTS (SELECT 1 FROM blocks b
                WHERE (b.blocker = LEAST(v_user, v_j.poster)
                       AND b.blocked = GREATEST(v_user, v_j.poster))
                   OR (b.blocked = LEAST(v_user, v_j.poster)
                       AND b.blocker = GREATEST(v_user, v_j.poster))) THEN
        RETURN QUERY SELECT 'blocked', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM job_engagements g
                WHERE g.job_id = p_job
                  AND g.state IN ('engaged', 'disputed')) THEN
        RETURN QUERY SELECT 'job_taken', NULL::uuid;
        RETURN;
    END IF;
    SELECT w.wallet_id INTO v_wallet FROM wallets w
     WHERE w.owner = v_j.poster AND w.kind = 'user' AND w.status = 'active';
    IF v_wallet IS NULL THEN
        RETURN QUERY SELECT 'poster_wallet_unavailable', NULL::uuid;
        RETURN;
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_hold
      FROM place_wallet_hold(v_wallet, v_j.pay_minor, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        RETURN QUERY SELECT v_hold_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO job_engagements (job_id, worker, pay_minor, hold_id)
    VALUES (p_job, v_user, v_j.pay_minor, v_hold)
    RETURNING job_engagements.engagement_id INTO v_id;
    INSERT INTO job_log (job_id, engagement_id, actor, from_state,
                         to_state)
    VALUES (p_job, v_id, v_user, 'open', 'engagement_accepted');
    RETURN QUERY SELECT 'accepted', v_id;
END $$;

-- ------------------------------------------------------------ AMD-JOB-03 --

-- Mark an engagement done: an attestation stamp, never a value
-- movement, so no settlement gate. Only the worker stamps, only while
-- the engagement is engaged and the job is open, and an engaged
-- engagement never stamps twice.
-- Outcomes: 'marked_done' | 'forbidden' | 'unknown_engagement'
-- | 'illegal_state' | 'already_marked_done'.
CREATE OR REPLACE FUNCTION mark_job_done(p_engagement uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_g    job_engagements%ROWTYPE;
    v_j    job_listings%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_g FROM job_engagements g
     WHERE g.engagement_id = p_engagement FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_engagement';
    END IF;
    SELECT * INTO v_j FROM job_listings j
     WHERE j.job_id = v_g.job_id;
    IF v_g.worker <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_g.state <> 'engaged' OR v_j.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    IF v_g.done_at IS NOT NULL THEN
        RETURN 'already_marked_done';
    END IF;
    UPDATE job_engagements
       SET done_at = now()
     WHERE engagement_id = p_engagement;
    INSERT INTO job_log (job_id, engagement_id, actor, from_state,
                         to_state)
    VALUES (v_g.job_id, p_engagement, v_user, 'engaged',
            'engagement_marked_done');
    RETURN 'marked_done';
END $$;

-- ------------------------------------------------------------ AMD-JOB-05 --

-- Dispute a live engagement. Always available to EITHER party — the
-- worker disputes non-delivery of the terms, the poster disputes
-- non-delivery of the work — no settlement gate, a dispute never moves
-- value (the AMD-EST-02 discipline). The hold stays put and moderation
-- resolves it.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_engagement'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION dispute_job(p_engagement uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_g    job_engagements%ROWTYPE;
    v_j    job_listings%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_g FROM job_engagements g
     WHERE g.engagement_id = p_engagement FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_engagement';
    END IF;
    SELECT * INTO v_j FROM job_listings j
     WHERE j.job_id = v_g.job_id;
    IF v_user <> v_g.worker AND v_user <> v_j.poster THEN
        RETURN 'forbidden';
    END IF;
    IF v_g.state <> 'engaged' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE job_engagements
       SET state = 'disputed', disputed_at = now()
     WHERE engagement_id = p_engagement;
    INSERT INTO job_log (job_id, engagement_id, actor, from_state,
                         to_state)
    VALUES (v_g.job_id, p_engagement, v_user, 'engaged', 'disputed');
    RETURN 'disputed';
END $$;

-- ------------------------------------------------------------ AMD-JOB-04 --

-- Complete an open job: every ENGAGED engagement pays out to its worker
-- in one definer — a job never half-settles. Completion requires every
-- live engaged engagement to be done-stamped first (the worker's
-- attestation precedes the poster's payout); disputed engagements stay
-- put — moderation resolves them. Completing is settlement-gated.
-- Outcomes: 'completed' | 'forbidden' | 'unknown_job'
-- | 'illegal_state' | 'not_marked_done'.
CREATE OR REPLACE FUNCTION complete_job(p_job uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_j    job_listings%ROWTYPE;
    r      record;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_j FROM job_listings j
     WHERE j.job_id = p_job FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_job';
    END IF;
    IF v_j.poster <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_j.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    IF EXISTS (SELECT 1 FROM job_engagements g
                WHERE g.job_id = p_job AND g.state = 'engaged'
                  AND g.done_at IS NULL) THEN
        RETURN 'not_marked_done';
    END IF;
    FOR r IN
        SELECT g.engagement_id, g.hold_id, g.worker, g.pay_minor
          FROM job_engagements g
         WHERE g.job_id = p_job AND g.state = 'engaged'
    LOOP
        PERFORM _job_pay_held(r.hold_id, v_user, r.worker,
                              r.pay_minor);
        UPDATE job_engagements
           SET state = 'paid', resolved_at = now()
         WHERE engagement_id = r.engagement_id;
        INSERT INTO job_log (job_id, engagement_id, actor, from_state,
                             to_state)
        VALUES (p_job, r.engagement_id, v_user, 'engaged', 'paid');
    END LOOP;
    UPDATE job_listings
       SET state = 'completed', completed_at = now()
     WHERE job_id = p_job;
    INSERT INTO job_log (job_id, actor, from_state, to_state)
    VALUES (p_job, v_user, 'open', 'completed');
    RETURN 'completed';
END $$;

-- Moderation resolves a disputed engagement deterministically:
--   refund  — the hold voids back to the poster;
--   release — the hold pays out to the worker.
-- A dispute only ever sits over one ENGAGED hold, so the value is
-- resolvable both ways at any moment.
-- Outcomes: 'resolved' | 'forbidden' | 'invalid_decision'
-- | 'unknown_engagement' | 'illegal_state'.
CREATE OR REPLACE FUNCTION resolve_job(
    p_engagement uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_g    job_engagements%ROWTYPE;
    v_j    job_listings%ROWTYPE;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_g FROM job_engagements g
     WHERE g.engagement_id = p_engagement FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_engagement';
    END IF;
    SELECT * INTO v_j FROM job_listings j
     WHERE j.job_id = v_g.job_id;
    IF v_g.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    IF p_decision = 'refund' THEN
        PERFORM void_wallet_hold(v_g.hold_id);
        UPDATE job_engagements
           SET state = 'refunded', resolved_at = now()
         WHERE engagement_id = p_engagement;
    ELSE
        PERFORM _job_pay_held(v_g.hold_id, v_j.poster, v_g.worker,
                              v_g.pay_minor);
        UPDATE job_engagements
           SET state = 'paid', resolved_at = now()
         WHERE engagement_id = p_engagement;
    END IF;
    INSERT INTO job_log (job_id, engagement_id, actor, from_state,
                         to_state)
    VALUES (v_g.job_id, p_engagement, v_user, 'disputed',
            CASE WHEN p_decision = 'refund' THEN 'refunded'
                 ELSE 'paid' END);
    RETURN 'resolved';
END $$;

-- ------------------------------------------------------------ AMD-JOB-06 --

-- The lifecycle clock: an open job whose needed-by passed 30 days ago
-- cancels on the sweep and every live engagement — engaged or disputed
-- — refunds to the poster. The expirer refuses to run without the
-- settlement gate: housekeeping is operator-gated everywhere. Returns
-- the number of jobs moved.
CREATE OR REPLACE FUNCTION expire_stale_jobs()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    j record;
    g record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-JOB-06)';
    END IF;
    FOR j IN
        SELECT l.job_id FROM job_listings l
         WHERE l.state = 'open'
           AND l.needed_by < now() - interval '30 days'
    LOOP
        FOR g IN
            SELECT e.engagement_id, e.hold_id, e.state
              FROM job_engagements e
             WHERE e.job_id = j.job_id
               AND e.state IN ('engaged', 'disputed')
        LOOP
            PERFORM void_wallet_hold(g.hold_id);
            UPDATE job_engagements
               SET state = 'refunded', resolved_at = now()
             WHERE engagement_id = g.engagement_id;
            INSERT INTO job_log (job_id, engagement_id, actor,
                                 from_state, to_state)
            VALUES (j.job_id, g.engagement_id, NULL, g.state,
                    'refunded');
        END LOOP;
        UPDATE job_listings
           SET state = 'cancelled', cancelled_at = now()
         WHERE job_id = j.job_id;
        INSERT INTO job_log (job_id, actor, from_state, to_state)
        VALUES (j.job_id, NULL, 'open', 'cancelled');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- The jobs surface joins the export. Listing and engagement rows
-- are financial records — they survive account deletion tied to the
-- tombstone, exactly like transfers, orders, swaps, bookings, savings,
-- estate dues, loans, policies and tickets (AMD-PAY-09/14).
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

-- The job engagement queues join reconciliation — the AMD-ESC-02
-- visibility discipline applied to gig work.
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
    );
END $$;

-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON job_listings, job_engagements, job_log
    TO presence_app;
GRANT EXECUTE ON FUNCTION create_job(text, text, bigint, timestamptz) TO presence_app;
GRANT EXECUTE ON FUNCTION cancel_job(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION accept_job(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION mark_job_done(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_job(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION complete_job(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_job(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_jobs() TO presence_app;

COMMIT;
