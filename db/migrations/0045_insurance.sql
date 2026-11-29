-- 0045_insurance.sql — SRS Addendum 001, AMD-INS-01..06 (batch 75)
--
-- The insurance vertical: member-to-member micro-cover. A member posts
-- a cover request — a cover amount 1..5,000,000 minor units NGN, a
-- premium smaller than the cover, a governed category and a term of 7
-- to 365 days — any verified adult member underwrites it by staking the
-- full cover amount while the covered member's premium is held; a claim
-- inside the cover window is accepted by the provider or resolved by
-- platform moderation. Value moves exclusively through the AMD-PAY-12
-- hold and the AMD-PAY-11 ledger inside the AMD-PAY-15 settlement gate
-- — no new value machinery.
--
-- AMD-INS-01  the cover and its terms: insurance_policies pins the
--             covered member, the bounded cover/premium/term and a
--             governed category vocabulary, and the state machine
--             open -> active -> settled|paid_out, with
--             open -> expired|cancelled — terms immutable, transitions
--             DB-enforced. insurance_events is append-only. Every
--             covered- or provider-facing definer that creates exposure
--             re-proves eligibility at use: kyc_state = 'verified' AND
--             a birth year at least 18 years back (the catalogue row
--             marks insurance requires_kyc + requires_adult; the gate
--             enforces the member's own choice, the definers prove the
--             standing).
-- AMD-INS-02  the two-sided escrow: underwriting is atomic — the
--             provider's stake hold (the full cover amount) and the
--             covered member's premium hold are placed in one definer,
--             so a policy is never half-underwritten (if the premium
--             cannot be held the stake is voided before the refusal
--             returns). The stake is COLLATERAL: it pays out to the
--             covered member on an accepted or moderated-payout claim
--             and voids back to the provider on every other resolution.
--             The premium is EARNED at underwriting: it pays to the
--             provider at every resolution past underwriting — the
--             cover was in force for the term. The displayed premium IS
--             the held premium: what you see is what moves.
-- AMD-INS-03  claims: the covered member files a claim inside the
--             cover window — a governed reason code and an incident
--             date inside the covered period, never free text. Filing,
--             rejection and dispute move no value and carry no
--             settlement gate: a claim channel is always available. At
--             most one LIVE claim per policy (a rejected claim is
--             history and frees the covered member to claim again for
--             a different incident).
-- AMD-INS-04  adjudication: the provider answers a filed claim —
--             accept pays out at once (the stake to the covered member,
--             the earned premium to the provider); reject sends the
--             claim back, and the covered member may dispute. Platform
--             moderation resolves a dispute deterministically:
--             'payout' pays the stake to the covered member,
--             'uphold' returns the stake to the provider — the premium
--             pays to the provider either way, the cover period ran.
--             A dispute only ever sits over two HELD holds, so the
--             value is resolvable both ways at any moment.
-- AMD-INS-05  the clocks: an ununderwritten request expires at 30 days
--             (no value was ever held — a clean expiry); an active
--             policy at its term end settles — the stake voids back to
--             the provider, the earned premium pays over. The expirer
--             refuses to run without the settlement gate — housekeeping
--             is operator-gated everywhere. A policy with a live claim
--             never settles on the clock: the held value resolves
--             first.
-- AMD-INS-06  record-keeping: insurance_events is append-only; the
--             insurance surface joins the DSAR export ('insurance' key)
--             and wallet_reconciliation gains openInsuranceDisputes,
--             oldestInsuranceDisputeSeconds and stuckInsurancePolicies.
--
-- v1 scope notes: insurance is deliberately member-to-member — the
-- catalogue summary's "licensed underwriters" ride the AMD-ONB
-- stakeholder pipeline as the upgrade path (a licensed-underwriter
-- onboarding kind plugs into these same tables without a schema
-- change). There is no partial claim (one claim resolves the policy —
-- an accepted or paid claim ends the cover), no renewal (a new term is
-- a fresh request), no actuarial pricing (the parties name the
-- premium, the platform records outcomes, it does not price risk), and
-- no platform fee on insurance in v1. Blocks gate underwriting in
-- either direction (the AMD-SAV-01 LEAST/GREATEST discipline): cover
-- is a pairwise surface.

BEGIN;

-- ------------------------------------------------------------ AMD-INS-01 --

CREATE TABLE insurance_policies (
    policy_id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    covered           uuid NOT NULL REFERENCES users (user_id),
    provider          uuid REFERENCES users (user_id),
    cover_amount_minor bigint NOT NULL
                      CHECK (cover_amount_minor BETWEEN 1 AND 5000000),
    premium_minor     bigint NOT NULL,
    category          text NOT NULL
                      CHECK (category IN ('health', 'device', 'travel',
                                          'asset', 'event', 'other')),
    term_days         integer NOT NULL
                      CHECK (term_days BETWEEN 7 AND 365),
    currency          text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state             text NOT NULL DEFAULT 'open'
                      CHECK (state IN ('open', 'active', 'settled',
                                       'paid_out', 'expired',
                                       'cancelled')),
    stake_hold_id     uuid UNIQUE REFERENCES wallet_holds (hold_id),
    premium_hold_id   uuid UNIQUE REFERENCES wallet_holds (hold_id),
    created_at        timestamptz NOT NULL DEFAULT now(),
    underwritten_at   timestamptz,
    term_ends_at      timestamptz,
    settled_at        timestamptz,
    paid_out_at       timestamptz,
    expired_at        timestamptz,
    cancelled_at      timestamptz,
    CHECK (premium_minor > 0 AND premium_minor < cover_amount_minor)
);
CREATE INDEX insurance_policies_state_idx ON insurance_policies (state)
    WHERE state = 'open';
CREATE INDEX insurance_policies_covered_idx ON insurance_policies (covered);
CREATE INDEX insurance_policies_provider_idx ON insurance_policies (provider)
    WHERE provider IS NOT NULL;

-- ------------------------------------------------------------ AMD-INS-03 --

CREATE TABLE insurance_claims (
    claim_id     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    policy_id    uuid NOT NULL REFERENCES insurance_policies (policy_id),
    reason_code  text NOT NULL
                 CHECK (reason_code IN ('damage', 'loss', 'theft',
                                        'accident', 'cancellation',
                                        'other')),
    occurred_on  date NOT NULL,
    state        text NOT NULL DEFAULT 'filed'
                 CHECK (state IN ('filed', 'accepted', 'rejected',
                                  'disputed', 'paid', 'upheld')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    decided_at   timestamptz,
    disputed_at  timestamptz,
    resolved_at  timestamptz
);
-- At most one LIVE claim per policy: a rejected claim is history and
-- frees the covered member to claim again for a different incident
-- (AMD-INS-03).
CREATE UNIQUE INDEX insurance_claims_live_idx
    ON insurance_claims (policy_id)
    WHERE state IN ('filed', 'disputed');

CREATE TABLE insurance_events (
    event_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    policy_id  uuid NOT NULL REFERENCES insurance_policies (policy_id),
    actor      uuid REFERENCES users (user_id),
    from_state text,
    to_state   text NOT NULL,
    at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX insurance_events_policy_idx ON insurance_events (policy_id);

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION insurance_policies_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'insurance_policies is append-only (AMD-INS-01)';
    END IF;
    IF NEW.covered <> OLD.covered
       OR NEW.cover_amount_minor <> OLD.cover_amount_minor
       OR NEW.premium_minor <> OLD.premium_minor
       OR NEW.category <> OLD.category
       OR NEW.term_days <> OLD.term_days
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'policy terms are immutable (AMD-INS-01)';
    END IF;
    -- Once stamped, the underwriting facts never move.
    IF (OLD.provider IS NOT NULL
        AND NEW.provider IS DISTINCT FROM OLD.provider)
       OR (OLD.underwritten_at IS NOT NULL
           AND NEW.underwritten_at IS DISTINCT FROM OLD.underwritten_at)
       OR (OLD.term_ends_at IS NOT NULL
           AND NEW.term_ends_at IS DISTINCT FROM OLD.term_ends_at)
       OR (OLD.stake_hold_id IS NOT NULL
           AND NEW.stake_hold_id IS DISTINCT FROM OLD.stake_hold_id)
       OR (OLD.premium_hold_id IS NOT NULL
           AND NEW.premium_hold_id IS DISTINCT FROM OLD.premium_hold_id) THEN
        RAISE EXCEPTION 'policy underwriting facts are immutable (AMD-INS-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.underwritten_at IS DISTINCT FROM OLD.underwritten_at
           OR NEW.term_ends_at IS DISTINCT FROM OLD.term_ends_at
           OR NEW.settled_at IS DISTINCT FROM OLD.settled_at
           OR NEW.paid_out_at IS DISTINCT FROM OLD.paid_out_at
           OR NEW.expired_at IS DISTINCT FROM OLD.expired_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.provider IS DISTINCT FROM OLD.provider
           OR NEW.stake_hold_id IS DISTINCT FROM OLD.stake_hold_id
           OR NEW.premium_hold_id IS DISTINCT FROM OLD.premium_hold_id THEN
            RAISE EXCEPTION 'same-state policy update moves no stamps (AMD-INS-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'open' AND NEW.state IN ('active', 'expired',
                                                  'cancelled'))
            OR (OLD.state = 'active' AND NEW.state IN ('settled',
                                                       'paid_out'))) THEN
        RAISE EXCEPTION 'illegal policy transition % -> % (AMD-INS-01)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'active' THEN
        IF NEW.provider IS NULL OR NEW.underwritten_at IS NULL
           OR NEW.term_ends_at IS NULL OR NEW.stake_hold_id IS NULL
           OR NEW.premium_hold_id IS NULL THEN
            RAISE EXCEPTION 'underwritten policy requires provider, underwritten_at, term_ends_at and both holds (AMD-INS-01)';
        END IF;
    ELSIF NEW.state IN ('expired', 'cancelled') THEN
        -- An ununderwritten request never carries a provider or holds.
        IF NEW.provider IS NOT NULL OR NEW.stake_hold_id IS NOT NULL
           OR NEW.premium_hold_id IS NOT NULL THEN
            RAISE EXCEPTION 'ununderwritten exit carries no provider or holds (AMD-INS-01)';
        END IF;
        IF NEW.state = 'expired' AND NEW.expired_at IS NULL THEN
            RAISE EXCEPTION 'expired policy requires expired_at (AMD-INS-01)';
        END IF;
        IF NEW.state = 'cancelled' AND NEW.cancelled_at IS NULL THEN
            RAISE EXCEPTION 'cancelled policy requires cancelled_at (AMD-INS-01)';
        END IF;
    ELSIF NEW.state = 'settled' AND NEW.settled_at IS NULL THEN
        RAISE EXCEPTION 'settled policy requires settled_at (AMD-INS-01)';
    ELSIF NEW.state = 'paid_out' AND NEW.paid_out_at IS NULL THEN
        RAISE EXCEPTION 'paid_out policy requires paid_out_at (AMD-INS-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER insurance_policies_guard
    BEFORE UPDATE OR DELETE ON insurance_policies
    FOR EACH ROW EXECUTE FUNCTION insurance_policies_guard();

CREATE OR REPLACE FUNCTION insurance_claims_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'insurance_claims is append-only (AMD-INS-03)';
    END IF;
    IF NEW.policy_id <> OLD.policy_id
       OR NEW.reason_code <> OLD.reason_code
       OR NEW.occurred_on <> OLD.occurred_on
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'claim terms are immutable (AMD-INS-03)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.decided_at IS DISTINCT FROM OLD.decided_at
           OR NEW.disputed_at IS DISTINCT FROM OLD.disputed_at
           OR NEW.resolved_at IS DISTINCT FROM OLD.resolved_at THEN
            RAISE EXCEPTION 'same-state claim update moves no stamps (AMD-INS-03)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'filed' AND NEW.state IN ('accepted',
                                                   'rejected'))
            OR (OLD.state = 'rejected' AND NEW.state = 'disputed')
            OR (OLD.state = 'disputed' AND NEW.state IN ('paid',
                                                         'upheld'))) THEN
        RAISE EXCEPTION 'illegal claim transition % -> % (AMD-INS-03)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state IN ('accepted', 'rejected') AND NEW.decided_at IS NULL THEN
        RAISE EXCEPTION 'decided claim requires decided_at (AMD-INS-03)';
    END IF;
    IF NEW.state = 'disputed' AND NEW.disputed_at IS NULL THEN
        RAISE EXCEPTION 'disputed claim requires disputed_at (AMD-INS-03)';
    END IF;
    IF NEW.state IN ('paid', 'upheld') AND NEW.resolved_at IS NULL THEN
        RAISE EXCEPTION 'resolved claim requires resolved_at (AMD-INS-03)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER insurance_claims_guard
    BEFORE UPDATE OR DELETE ON insurance_claims
    FOR EACH ROW EXECUTE FUNCTION insurance_claims_guard();

CREATE OR REPLACE FUNCTION insurance_events_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'insurance_events is append-only (AMD-INS-06)';
END $$;
CREATE TRIGGER insurance_events_guard
    BEFORE UPDATE OR DELETE ON insurance_events
    FOR EACH ROW EXECUTE FUNCTION insurance_events_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE insurance_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE insurance_claims ENABLE ROW LEVEL SECURITY;
ALTER TABLE insurance_events ENABLE ROW LEVEL SECURITY;

-- Open requests are discoverable (a provider must be able to find a
-- request before underwriting it); everything past underwriting is
-- party-only, with platform moderation reading all. No write policies
-- — every write flows through the definers.
CREATE POLICY insurance_policies_read ON insurance_policies
    FOR SELECT USING (state = 'open' OR app_moderator()
                      OR covered = app_user() OR provider = app_user());
CREATE POLICY insurance_claims_read ON insurance_claims
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM insurance_policies p
         WHERE p.policy_id = insurance_claims.policy_id
           AND (p.covered = app_user() OR p.provider = app_user())));
CREATE POLICY insurance_events_read ON insurance_events
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM insurance_policies p
         WHERE p.policy_id = insurance_events.policy_id
           AND (p.covered = app_user() OR p.provider = app_user())));

-- --------------------------------------------------------- lifecycle -----

-- Post a cover request. No value moves, so no settlement gate; the
-- catalogue marks insurance requires_kyc + requires_adult, and the
-- definer proves both standings at use (the AMD-VERT eligibility
-- discipline: the gate enforces the member's own choice, the definer
-- proves the standing).
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'adult_required'
-- | 'invalid_cover' | 'invalid_premium' | 'invalid_category'
-- | 'invalid_term'.
CREATE OR REPLACE FUNCTION create_cover_request(
    p_cover_amount_minor bigint, p_premium_minor bigint,
    p_category text, p_term_days integer)
RETURNS TABLE(outcome text, policy_id uuid)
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
    IF p_cover_amount_minor IS NULL
       OR p_cover_amount_minor < 1 OR p_cover_amount_minor > 5000000 THEN
        RETURN QUERY SELECT 'invalid_cover', NULL::uuid;
        RETURN;
    END IF;
    IF p_premium_minor IS NULL OR p_premium_minor < 1
       OR p_premium_minor >= p_cover_amount_minor THEN
        RETURN QUERY SELECT 'invalid_premium', NULL::uuid;
        RETURN;
    END IF;
    IF p_category IS NULL OR p_category NOT IN
       ('health', 'device', 'travel', 'asset', 'event', 'other') THEN
        RETURN QUERY SELECT 'invalid_category', NULL::uuid;
        RETURN;
    END IF;
    IF p_term_days IS NULL OR p_term_days < 7 OR p_term_days > 365 THEN
        RETURN QUERY SELECT 'invalid_term', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO insurance_policies (covered, cover_amount_minor,
                                    premium_minor, category, term_days)
    VALUES (v_user, p_cover_amount_minor, p_premium_minor, p_category,
            p_term_days)
    RETURNING insurance_policies.policy_id INTO v_id;
    INSERT INTO insurance_events (policy_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'open');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Withdraw an open request. No value was ever held, so no settlement
-- gate; only the covered member withdraws, and only while
-- ununderwritten.
-- Outcomes: 'cancelled' | 'forbidden' | 'unknown_policy'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION cancel_cover_request(p_policy uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    insurance_policies%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_p FROM insurance_policies p
     WHERE p.policy_id = p_policy FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_policy';
    END IF;
    IF v_p.covered <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_p.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE insurance_policies
       SET state = 'cancelled', cancelled_at = now()
     WHERE policy_id = p_policy;
    INSERT INTO insurance_events (policy_id, actor, from_state, to_state)
    VALUES (p_policy, v_user, 'open', 'cancelled');
    RETURN 'cancelled';
END $$;

-- ------------------------------------------------------------ AMD-INS-02 --

-- Internal: void a hold and move its amount between two members'
-- wallets with fresh ledger sums (the AMD-EST-02 transfer discipline).
-- Runs inside accept_claim and the moderated payout; NOT granted to
-- presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _insurance_pay_held(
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
        RAISE EXCEPTION 'recipient wallet unavailable (AMD-INS-02)';
    END IF;
    PERFORM void_wallet_hold(p_hold);
    SELECT w.wallet_id INTO v_payer_wallet FROM wallets w
     WHERE w.owner = p_payer AND w.kind = 'user' AND w.status = 'active';
    IF v_payer_wallet IS NULL THEN
        RAISE EXCEPTION 'payer wallet unavailable (AMD-INS-02)';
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

-- Underwrite an open request: atomic — the provider's stake hold (the
-- full cover amount) and the covered member's premium hold are placed
-- in one definer, so a policy is never half-underwritten; if the
-- premium cannot be held the stake is voided before the refusal
-- returns. A block in either direction against the covered member is
-- an absolute refusal (cover is a pairwise surface); a member never
-- underwrites their own request. Eligibility (KYC + adult) is
-- re-proved.
-- Outcomes: 'underwritten' | 'forbidden' | 'kyc_required'
-- | 'adult_required' | 'unknown_policy' | 'illegal_state'
-- | 'self_underwriting' | 'blocked' | 'wallet_unavailable'
-- | the place_wallet_hold outcomes.
CREATE OR REPLACE FUNCTION underwrite_policy(p_policy uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user           uuid := app_user();
    v_kyc            boolean;
    v_adult          boolean;
    v_p              insurance_policies%ROWTYPE;
    v_wallet         uuid;
    v_covered_wallet uuid;
    v_hold_outcome   text;
    v_stake_hold     uuid;
    v_premium_hold   uuid;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT u.kyc_state = 'verified',
           u.birth_year IS NOT NULL
           AND u.birth_year <= extract(year FROM now())::int - 18
      INTO v_kyc, v_adult
      FROM users u WHERE u.user_id = v_user;
    IF v_kyc IS NOT TRUE THEN
        RETURN 'kyc_required';
    END IF;
    IF v_adult IS NOT TRUE THEN
        RETURN 'adult_required';
    END IF;
    SELECT * INTO v_p FROM insurance_policies p
     WHERE p.policy_id = p_policy FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_policy';
    END IF;
    IF v_p.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    IF v_p.covered = v_user THEN
        RETURN 'self_underwriting';
    END IF;
    -- A block in either direction is an absolute refusal.
    IF EXISTS (SELECT 1 FROM blocks b
                WHERE (b.blocker = LEAST(v_user, v_p.covered)
                       AND b.blocked = GREATEST(v_user, v_p.covered))
                   OR (b.blocked = LEAST(v_user, v_p.covered)
                       AND b.blocker = GREATEST(v_user, v_p.covered))) THEN
        RETURN 'blocked';
    END IF;
    SELECT w.wallet_id INTO v_wallet FROM wallets w
     WHERE w.owner = v_user AND w.kind = 'user' AND w.status = 'active';
    SELECT w.wallet_id INTO v_covered_wallet FROM wallets w
     WHERE w.owner = v_p.covered AND w.kind = 'user'
       AND w.status = 'active';
    IF v_wallet IS NULL OR v_covered_wallet IS NULL THEN
        RETURN 'wallet_unavailable';
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_stake_hold
      FROM place_wallet_hold(v_wallet, v_p.cover_amount_minor, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        RETURN v_hold_outcome;
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_premium_hold
      FROM place_wallet_hold(v_covered_wallet, v_p.premium_minor, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        -- Never half-underwritten: the stake goes back before the
        -- refusal returns.
        PERFORM void_wallet_hold(v_stake_hold);
        RETURN v_hold_outcome;
    END IF;
    UPDATE insurance_policies
       SET state = 'active', provider = v_user, underwritten_at = now(),
           term_ends_at = now() + make_interval(days => v_p.term_days),
           stake_hold_id = v_stake_hold, premium_hold_id = v_premium_hold
     WHERE policy_id = p_policy;
    INSERT INTO insurance_events (policy_id, actor, from_state, to_state)
    VALUES (p_policy, v_user, 'open', 'active');
    RETURN 'underwritten';
END $$;

-- ------------------------------------------------------------ AMD-INS-03 --

-- File a claim inside the cover window: a governed reason code and an
-- incident date inside the covered period — never free text. No value
-- moves, so no settlement gate: a claim channel is always available.
-- At most one live claim per policy.
-- Outcome 'filed' carries the claim id; other outcomes: 'forbidden'
-- | 'unknown_policy' | 'illegal_state' | 'cover_ended'
-- | 'invalid_reason' | 'invalid_incident_date' | 'claim_pending'.
CREATE OR REPLACE FUNCTION file_claim(
    p_policy uuid, p_reason_code text, p_occurred_on date)
RETURNS TABLE(outcome text, claim_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    insurance_policies%ROWTYPE;
    v_id   uuid;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_p FROM insurance_policies p
     WHERE p.policy_id = p_policy FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_policy', NULL::uuid;
        RETURN;
    END IF;
    IF v_p.covered <> v_user THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF v_p.state <> 'active' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    IF now() >= v_p.term_ends_at THEN
        RETURN QUERY SELECT 'cover_ended', NULL::uuid;
        RETURN;
    END IF;
    IF p_reason_code IS NULL OR p_reason_code NOT IN
       ('damage', 'loss', 'theft', 'accident', 'cancellation', 'other') THEN
        RETURN QUERY SELECT 'invalid_reason', NULL::uuid;
        RETURN;
    END IF;
    IF p_occurred_on IS NULL OR p_occurred_on > current_date
       OR p_occurred_on < v_p.underwritten_at::date THEN
        RETURN QUERY SELECT 'invalid_incident_date', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM insurance_claims c
                WHERE c.policy_id = p_policy
                  AND c.state IN ('filed', 'disputed')) THEN
        RETURN QUERY SELECT 'claim_pending', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO insurance_claims (policy_id, reason_code, occurred_on)
    VALUES (p_policy, p_reason_code, p_occurred_on)
    RETURNING insurance_claims.claim_id INTO v_id;
    INSERT INTO insurance_events (policy_id, actor, from_state, to_state)
    VALUES (p_policy, v_user, 'active', 'claim_filed');
    RETURN QUERY SELECT 'filed', v_id;
END $$;

-- ------------------------------------------------------------ AMD-INS-04 --

-- The provider accepts a filed claim: the stake pays out to the
-- covered member, the earned premium pays to the provider, the policy
-- is paid out. Paying out is settlement-gated; receiving money
-- re-proves nothing beyond identity — the AMD-EST-02 collect
-- discipline.
-- Outcomes: 'accepted' | 'forbidden' | 'unknown_claim'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION accept_claim(p_claim uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    insurance_claims%ROWTYPE;
    v_p    insurance_policies%ROWTYPE;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_c FROM insurance_claims c
     WHERE c.claim_id = p_claim FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_claim';
    END IF;
    SELECT * INTO v_p FROM insurance_policies p
     WHERE p.policy_id = v_c.policy_id FOR UPDATE;
    IF v_p.provider IS DISTINCT FROM v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_c.state <> 'filed' THEN
        RETURN 'illegal_state';
    END IF;
    PERFORM _insurance_pay_held(v_p.stake_hold_id, v_p.provider,
                                v_p.covered, v_p.cover_amount_minor);
    PERFORM _insurance_pay_held(v_p.premium_hold_id, v_p.covered,
                                v_p.provider, v_p.premium_minor);
    UPDATE insurance_claims
       SET state = 'accepted', decided_at = now()
     WHERE claim_id = p_claim;
    UPDATE insurance_policies
       SET state = 'paid_out', paid_out_at = now()
     WHERE policy_id = v_c.policy_id;
    INSERT INTO insurance_events (policy_id, actor, from_state, to_state)
    VALUES (v_c.policy_id, v_user, 'active', 'paid_out');
    RETURN 'accepted';
END $$;

-- The provider rejects a filed claim. No value moves, so no settlement
-- gate; the covered member may dispute the rejection.
-- Outcomes: 'rejected' | 'forbidden' | 'unknown_claim'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION reject_claim(p_claim uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    insurance_claims%ROWTYPE;
    v_p    insurance_policies%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_c FROM insurance_claims c
     WHERE c.claim_id = p_claim FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_claim';
    END IF;
    SELECT * INTO v_p FROM insurance_policies p
     WHERE p.policy_id = v_c.policy_id;
    IF v_p.provider IS DISTINCT FROM v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_c.state <> 'filed' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE insurance_claims
       SET state = 'rejected', decided_at = now()
     WHERE claim_id = p_claim;
    INSERT INTO insurance_events (policy_id, actor, from_state, to_state)
    VALUES (v_c.policy_id, v_user, 'active', 'claim_rejected');
    RETURN 'rejected';
END $$;

-- Dispute a rejected claim. Always available — no settlement gate, a
-- dispute never moves value (the AMD-EST-02 discipline). The covered
-- member disputes their own claim; both holds stay put and moderation
-- resolves them. The policy stays active throughout.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_claim'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION dispute_claim(p_claim uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    insurance_claims%ROWTYPE;
    v_p    insurance_policies%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_c FROM insurance_claims c
     WHERE c.claim_id = p_claim FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_claim';
    END IF;
    SELECT * INTO v_p FROM insurance_policies p
     WHERE p.policy_id = v_c.policy_id;
    IF v_p.covered <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_c.state <> 'rejected' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE insurance_claims
       SET state = 'disputed', disputed_at = now()
     WHERE claim_id = p_claim;
    INSERT INTO insurance_events (policy_id, actor, from_state, to_state)
    VALUES (v_c.policy_id, v_user, 'active', 'claim_disputed');
    RETURN 'disputed';
END $$;

-- Moderation resolves a disputed claim deterministically:
--   payout — the stake pays to the covered member, the earned premium
--            pays to the provider, the policy is paid out;
--   uphold — the stake voids back to the provider, the earned premium
--            pays to the provider, the policy settles.
-- A dispute only ever sits over two HELD holds, so the value is
-- resolvable both ways at any moment.
-- Outcomes: 'resolved' | 'forbidden' | 'invalid_decision'
-- | 'unknown_claim' | 'illegal_state'.
CREATE OR REPLACE FUNCTION resolve_insurance_claim(
    p_claim uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    insurance_claims%ROWTYPE;
    v_p    insurance_policies%ROWTYPE;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('payout', 'uphold') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_c FROM insurance_claims c
     WHERE c.claim_id = p_claim FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_claim';
    END IF;
    SELECT * INTO v_p FROM insurance_policies p
     WHERE p.policy_id = v_c.policy_id FOR UPDATE;
    IF v_c.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    IF p_decision = 'payout' THEN
        PERFORM _insurance_pay_held(v_p.stake_hold_id, v_p.provider,
                                    v_p.covered, v_p.cover_amount_minor);
        PERFORM _insurance_pay_held(v_p.premium_hold_id, v_p.covered,
                                    v_p.provider, v_p.premium_minor);
        UPDATE insurance_claims
           SET state = 'paid', resolved_at = now()
         WHERE claim_id = p_claim;
        UPDATE insurance_policies
           SET state = 'paid_out', paid_out_at = now()
         WHERE policy_id = v_c.policy_id;
        INSERT INTO insurance_events (policy_id, actor, from_state,
                                      to_state)
        VALUES (v_c.policy_id, v_user, 'active', 'paid_out');
    ELSE
        PERFORM void_wallet_hold(v_p.stake_hold_id);
        PERFORM _insurance_pay_held(v_p.premium_hold_id, v_p.covered,
                                    v_p.provider, v_p.premium_minor);
        UPDATE insurance_claims
           SET state = 'upheld', resolved_at = now()
         WHERE claim_id = p_claim;
        UPDATE insurance_policies
           SET state = 'settled', settled_at = now()
         WHERE policy_id = v_c.policy_id;
        INSERT INTO insurance_events (policy_id, actor, from_state,
                                      to_state)
        VALUES (v_c.policy_id, v_user, 'active', 'settled');
    END IF;
    RETURN 'resolved';
END $$;

-- ------------------------------------------------------------ AMD-INS-05 --

-- The lifecycle clocks: an ununderwritten request expires at 30 days
-- (no value was ever held — a clean expiry); an active policy at its
-- term end settles — the stake voids back to the provider, the earned
-- premium pays over. A policy with a live claim never settles on the
-- clock: the held value resolves first. The expirer refuses to run
-- without the settlement gate — housekeeping is operator-gated
-- everywhere. Returns the number of policies moved.
CREATE OR REPLACE FUNCTION expire_stale_insurance()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-INS-05)';
    END IF;
    FOR r IN
        SELECT p.policy_id FROM insurance_policies p
         WHERE p.state = 'open'
           AND p.created_at < now() - interval '30 days'
    LOOP
        UPDATE insurance_policies
           SET state = 'expired', expired_at = now()
         WHERE policy_id = r.policy_id;
        INSERT INTO insurance_events (policy_id, actor, from_state,
                                      to_state)
        VALUES (r.policy_id, NULL, 'open', 'expired');
        n := n + 1;
    END LOOP;
    FOR r IN
        SELECT p.policy_id, p.provider, p.covered, p.cover_amount_minor,
               p.premium_minor, p.stake_hold_id, p.premium_hold_id
          FROM insurance_policies p
         WHERE p.state = 'active'
           AND p.term_ends_at < now()
           AND NOT EXISTS (SELECT 1 FROM insurance_claims c
                            WHERE c.policy_id = p.policy_id
                              AND c.state IN ('filed', 'disputed'))
    LOOP
        PERFORM void_wallet_hold(r.stake_hold_id);
        PERFORM _insurance_pay_held(r.premium_hold_id, r.covered,
                                    r.provider, r.premium_minor);
        UPDATE insurance_policies
           SET state = 'settled', settled_at = now()
         WHERE policy_id = r.policy_id;
        INSERT INTO insurance_events (policy_id, actor, from_state,
                                      to_state)
        VALUES (r.policy_id, NULL, 'active', 'settled');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- ------------------------------------------------------------ AMD-INS-06 --

-- The insurance surface joins the export. Policy and claim rows are
-- financial records — they survive account deletion tied to the
-- tombstone, exactly like transfers, orders, swaps, bookings, savings,
-- estate dues and loans (AMD-PAY-09/14).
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

-- The insurance queues join reconciliation — the AMD-ESC-02 visibility
-- discipline applied to member-to-member cover.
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
                                      AND p.term_ends_at < now() - interval '7 days')
    );
END $$;

-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON insurance_policies, insurance_claims, insurance_events
    TO presence_app;
GRANT EXECUTE ON FUNCTION create_cover_request(bigint, bigint, text, integer) TO presence_app;
GRANT EXECUTE ON FUNCTION cancel_cover_request(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION underwrite_policy(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION file_claim(uuid, text, date) TO presence_app;
GRANT EXECUTE ON FUNCTION accept_claim(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION reject_claim(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_claim(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_insurance_claim(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_insurance() TO presence_app;

COMMIT;
