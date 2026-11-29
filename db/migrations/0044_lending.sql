-- 0044_lending.sql — SRS Addendum 001, AMD-LND-01..06 (batch 74)
--
-- The lending vertical: member-to-member credit. A borrower posts a loan
-- request — principal 1..5,000,000 minor units NGN, a term of 7 to 365
-- days and an interest rate of 0 to 2000 bps (at most 20%) — any
-- verified adult member funds it atomically, the borrower repays
-- principal + interest in one shot, the lender confirms, and moderation
-- resolves disputes deterministically. Value moves exclusively through
-- the AMD-PAY-12 hold and the AMD-PAY-11 ledger inside the AMD-PAY-15
-- settlement gate — no new value machinery.
--
-- AMD-LND-01  the loan and its terms: lending_loans pins the borrower,
--             the bounded principal/interest/term and the state machine
--             open -> active -> repaid|defaulted|forgiven, with
--             open -> expired|cancelled and defaulted -> forgiven —
--             terms immutable, transitions DB-enforced. lending_events
--             is append-only. Every borrower- or lender-facing definer
--             re-proves eligibility at use: kyc_state = 'verified' AND
--             a birth year at least 18 years back (the catalogue row
--             marks lending requires_kyc + requires_adult; the gate
--             enforces the member's own choice, the definers prove the
--             standing).
-- AMD-LND-02  the value flow: funding is atomic — the lender's wallet
--             hold is placed and released to the borrower in one
--             definer, so a loan is never half-funded. Repayment is
--             one shot, principal + interest computed with truncating
--             integer bps maths — the displayed amount IS the held
--             amount, so what you see is what moves. The hold IS the
--             repayment (exactly like the escrow hold and the estate
--             due); at most one live repayment per loan (a refunded
--             repayment frees the loan to be repaid again).
-- AMD-LND-03  disputes: the borrower may dispute a held repayment at
--             any time — no settlement gate, a dispute is always
--             available. Platform moderation resolves deterministically:
--             'refund' voids the hold back to the borrower (the loan
--             stays active — the obligation stands), 'release' pays the
--             lender and the loan is repaid. A dispute only ever sits
--             over a HELD repayment, so the value is resolvable both
--             ways at any moment.
-- AMD-LND-04  forgiveness: the lender may forgive an active or
--             defaulted loan — a one-way gift, no value moves, no
--             settlement gate. A loan with a live repayment refuses:
--             the held value resolves first.
-- AMD-LND-05  the clocks: an unfunded request expires at 30 days (no
--             value was ever held — a clean expiry); an active loan
--             past its due date plus a 7-day grace defaults. The
--             expirer refuses to run without the settlement gate —
--             housekeeping is operator-gated everywhere. A loan with a
--             live repayment never defaults on the clock: the held
--             value resolves first.
-- AMD-LND-06  record-keeping: lending_events is append-only; the
--             lending surface joins the DSAR export ('lending' key)
--             and wallet_reconciliation gains openLendingDisputes,
--             oldestLendingDisputeSeconds and stuckLendingLoans.
--
-- v1 scope notes: lending is deliberately member-to-member — the
-- catalogue summary's "licensed lenders" ride the AMD-ONB stakeholder
-- pipeline as the upgrade path (a licensed-lender onboarding kind
-- plugs into these same tables without a schema change). There is no
-- partial repayment (one shot keeps the held value exactly resolvable),
-- no rescheduling (a defaulted loan exits only through forgiveness —
-- renegotiation is a fresh request after resolution), no credit
-- scoring (the platform records outcomes, it does not score), and no
-- platform fee on lending in v1. Blocks gate funding in either
-- direction (the AMD-SAV-01 LEAST/GREATEST discipline): credit is a
-- pairwise surface.

BEGIN;

-- ------------------------------------------------------------ AMD-LND-01 --

CREATE TABLE lending_loans (
    loan_id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    borrower        uuid NOT NULL REFERENCES users (user_id),
    lender          uuid REFERENCES users (user_id),
    principal_minor bigint NOT NULL
                    CHECK (principal_minor BETWEEN 1 AND 5000000),
    interest_bps    integer NOT NULL
                    CHECK (interest_bps BETWEEN 0 AND 2000),
    term_days       integer NOT NULL
                    CHECK (term_days BETWEEN 7 AND 365),
    currency        text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state           text NOT NULL DEFAULT 'open'
                    CHECK (state IN ('open', 'active', 'repaid',
                                     'defaulted', 'forgiven',
                                     'expired', 'cancelled')),
    created_at      timestamptz NOT NULL DEFAULT now(),
    funded_at       timestamptz,
    due_at          timestamptz,
    repaid_at       timestamptz,
    defaulted_at    timestamptz,
    forgiven_at     timestamptz,
    expired_at      timestamptz,
    cancelled_at    timestamptz
);
CREATE INDEX lending_loans_state_idx ON lending_loans (state)
    WHERE state = 'open';
CREATE INDEX lending_loans_borrower_idx ON lending_loans (borrower);
CREATE INDEX lending_loans_lender_idx ON lending_loans (lender)
    WHERE lender IS NOT NULL;

-- ------------------------------------------------------------ AMD-LND-02 --

CREATE TABLE lending_repayments (
    repayment_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    loan_id      uuid NOT NULL REFERENCES lending_loans (loan_id),
    hold_id      uuid NOT NULL UNIQUE REFERENCES wallet_holds (hold_id),
    amount_minor bigint NOT NULL CHECK (amount_minor > 0),
    state        text NOT NULL DEFAULT 'held'
                 CHECK (state IN ('held', 'settled', 'refunded',
                                  'disputed')),
    created_at   timestamptz NOT NULL DEFAULT now(),
    settled_at   timestamptz,
    disputed_at  timestamptz
);
-- At most one LIVE repayment per loan: a refunded repayment is history
-- and frees the loan to be repaid again (AMD-LND-02).
CREATE UNIQUE INDEX lending_repayments_live_idx
    ON lending_repayments (loan_id)
    WHERE state IN ('held', 'disputed');

CREATE TABLE lending_events (
    event_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    loan_id    uuid NOT NULL REFERENCES lending_loans (loan_id),
    actor      uuid REFERENCES users (user_id),
    from_state text,
    to_state   text NOT NULL,
    at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX lending_events_loan_idx ON lending_events (loan_id);

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION lending_loans_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'lending_loans is append-only (AMD-LND-01)';
    END IF;
    IF NEW.borrower <> OLD.borrower
       OR NEW.principal_minor <> OLD.principal_minor
       OR NEW.interest_bps <> OLD.interest_bps
       OR NEW.term_days <> OLD.term_days
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'loan terms are immutable (AMD-LND-01)';
    END IF;
    -- Once stamped, the funding facts never move.
    IF (OLD.lender IS NOT NULL
        AND NEW.lender IS DISTINCT FROM OLD.lender)
       OR (OLD.funded_at IS NOT NULL
           AND NEW.funded_at IS DISTINCT FROM OLD.funded_at)
       OR (OLD.due_at IS NOT NULL
           AND NEW.due_at IS DISTINCT FROM OLD.due_at) THEN
        RAISE EXCEPTION 'loan funding facts are immutable (AMD-LND-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.funded_at IS DISTINCT FROM OLD.funded_at
           OR NEW.due_at IS DISTINCT FROM OLD.due_at
           OR NEW.repaid_at IS DISTINCT FROM OLD.repaid_at
           OR NEW.defaulted_at IS DISTINCT FROM OLD.defaulted_at
           OR NEW.forgiven_at IS DISTINCT FROM OLD.forgiven_at
           OR NEW.expired_at IS DISTINCT FROM OLD.expired_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.lender IS DISTINCT FROM OLD.lender THEN
            RAISE EXCEPTION 'same-state loan update moves no stamps (AMD-LND-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'open' AND NEW.state IN ('active', 'expired',
                                                  'cancelled'))
            OR (OLD.state = 'active' AND NEW.state IN ('repaid',
                                                       'defaulted',
                                                       'forgiven'))
            OR (OLD.state = 'defaulted' AND NEW.state = 'forgiven')) THEN
        RAISE EXCEPTION 'illegal loan transition % -> % (AMD-LND-01)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'active' THEN
        IF NEW.lender IS NULL OR NEW.funded_at IS NULL
           OR NEW.due_at IS NULL THEN
            RAISE EXCEPTION 'funded loan requires lender, funded_at and due_at (AMD-LND-01)';
        END IF;
    ELSIF NEW.state IN ('expired', 'cancelled') THEN
        -- An unfunded request never carries a lender.
        IF NEW.lender IS NOT NULL THEN
            RAISE EXCEPTION 'unfunded exit carries no lender (AMD-LND-01)';
        END IF;
        IF NEW.state = 'expired' AND NEW.expired_at IS NULL THEN
            RAISE EXCEPTION 'expired loan requires expired_at (AMD-LND-01)';
        END IF;
        IF NEW.state = 'cancelled' AND NEW.cancelled_at IS NULL THEN
            RAISE EXCEPTION 'cancelled loan requires cancelled_at (AMD-LND-01)';
        END IF;
    ELSIF NEW.state = 'repaid' AND NEW.repaid_at IS NULL THEN
        RAISE EXCEPTION 'repaid loan requires repaid_at (AMD-LND-01)';
    ELSIF NEW.state = 'defaulted' AND NEW.defaulted_at IS NULL THEN
        RAISE EXCEPTION 'defaulted loan requires defaulted_at (AMD-LND-01)';
    ELSIF NEW.state = 'forgiven' AND NEW.forgiven_at IS NULL THEN
        RAISE EXCEPTION 'forgiven loan requires forgiven_at (AMD-LND-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER lending_loans_guard
    BEFORE UPDATE OR DELETE ON lending_loans
    FOR EACH ROW EXECUTE FUNCTION lending_loans_guard();

CREATE OR REPLACE FUNCTION lending_repayments_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'lending_repayments is append-only (AMD-LND-02)';
    END IF;
    IF NEW.loan_id <> OLD.loan_id OR NEW.hold_id <> OLD.hold_id
       OR NEW.amount_minor <> OLD.amount_minor
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'repayment terms are immutable (AMD-LND-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        IF NEW.settled_at IS DISTINCT FROM OLD.settled_at
           OR NEW.disputed_at IS DISTINCT FROM OLD.disputed_at THEN
            RAISE EXCEPTION 'same-state repayment update moves no stamps (AMD-LND-02)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'held' AND NEW.state IN ('settled', 'refunded',
                                                  'disputed'))
            OR (OLD.state = 'disputed' AND NEW.state IN ('settled',
                                                         'refunded'))) THEN
        RAISE EXCEPTION 'illegal repayment transition % -> % (AMD-LND-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'disputed' AND NEW.disputed_at IS NULL THEN
        RAISE EXCEPTION 'disputed repayment requires disputed_at (AMD-LND-02)';
    END IF;
    IF NEW.state IN ('settled', 'refunded') AND NEW.settled_at IS NULL THEN
        RAISE EXCEPTION 'resolved repayment requires settled_at (AMD-LND-02)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER lending_repayments_guard
    BEFORE UPDATE OR DELETE ON lending_repayments
    FOR EACH ROW EXECUTE FUNCTION lending_repayments_guard();

CREATE OR REPLACE FUNCTION lending_events_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'lending_events is append-only (AMD-LND-06)';
END $$;
CREATE TRIGGER lending_events_guard
    BEFORE UPDATE OR DELETE ON lending_events
    FOR EACH ROW EXECUTE FUNCTION lending_events_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE lending_loans ENABLE ROW LEVEL SECURITY;
ALTER TABLE lending_repayments ENABLE ROW LEVEL SECURITY;
ALTER TABLE lending_events ENABLE ROW LEVEL SECURITY;

-- Open requests are discoverable (a lender must be able to find a
-- request before funding it); everything past funding is party-only,
-- with platform moderation reading all. No write policies — every
-- write flows through the definers.
CREATE POLICY lending_loans_read ON lending_loans
    FOR SELECT USING (state = 'open' OR app_moderator()
                      OR borrower = app_user() OR lender = app_user());
CREATE POLICY lending_repayments_read ON lending_repayments
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM lending_loans l
         WHERE l.loan_id = lending_repayments.loan_id
           AND (l.borrower = app_user() OR l.lender = app_user())));
CREATE POLICY lending_events_read ON lending_events
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM lending_loans l
         WHERE l.loan_id = lending_events.loan_id
           AND (l.borrower = app_user() OR l.lender = app_user())));

-- --------------------------------------------------------- lifecycle -----

-- Post a loan request. No value moves, so no settlement gate; the
-- catalogue marks lending requires_kyc + requires_adult, and the
-- definer proves both standings at use (the AMD-VERT eligibility
-- discipline: the gate enforces the member's own choice, the definer
-- proves the standing).
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'adult_required'
-- | 'invalid_principal' | 'invalid_interest' | 'invalid_term'.
CREATE OR REPLACE FUNCTION create_loan_request(
    p_principal_minor bigint, p_interest_bps integer, p_term_days integer)
RETURNS TABLE(outcome text, loan_id uuid)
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
    IF p_principal_minor IS NULL
       OR p_principal_minor < 1 OR p_principal_minor > 5000000 THEN
        RETURN QUERY SELECT 'invalid_principal', NULL::uuid;
        RETURN;
    END IF;
    IF p_interest_bps IS NULL
       OR p_interest_bps < 0 OR p_interest_bps > 2000 THEN
        RETURN QUERY SELECT 'invalid_interest', NULL::uuid;
        RETURN;
    END IF;
    IF p_term_days IS NULL OR p_term_days < 7 OR p_term_days > 365 THEN
        RETURN QUERY SELECT 'invalid_term', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO lending_loans (borrower, principal_minor, interest_bps,
                               term_days)
    VALUES (v_user, p_principal_minor, p_interest_bps, p_term_days)
    RETURNING lending_loans.loan_id INTO v_id;
    INSERT INTO lending_events (loan_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'open');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Withdraw an open request. No value was ever held, so no settlement
-- gate; only the borrower withdraws, and only while unfunded.
-- Outcomes: 'cancelled' | 'forbidden' | 'unknown_loan'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION cancel_loan_request(p_loan uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_l    lending_loans%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_l FROM lending_loans l
     WHERE l.loan_id = p_loan FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_loan';
    END IF;
    IF v_l.borrower <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_l.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE lending_loans
       SET state = 'cancelled', cancelled_at = now()
     WHERE loan_id = p_loan;
    INSERT INTO lending_events (loan_id, actor, from_state, to_state)
    VALUES (p_loan, v_user, 'open', 'cancelled');
    RETURN 'cancelled';
END $$;

-- ------------------------------------------------------------ AMD-LND-02 --

-- Internal: void a hold and move its amount between two members'
-- wallets with fresh ledger sums (the AMD-EST-02 transfer discipline).
-- Runs inside fund_loan, confirm_repayment and the moderated release;
-- NOT granted to presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _lending_pay_held(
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
        RAISE EXCEPTION 'recipient wallet unavailable (AMD-LND-02)';
    END IF;
    PERFORM void_wallet_hold(p_hold);
    SELECT w.wallet_id INTO v_payer_wallet FROM wallets w
     WHERE w.owner = p_payer AND w.kind = 'user' AND w.status = 'active';
    IF v_payer_wallet IS NULL THEN
        RAISE EXCEPTION 'payer wallet unavailable (AMD-LND-02)';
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

-- Fund an open request: atomic — the lender's hold is placed and
-- released to the borrower in one definer, so a loan is never
-- half-funded. A block in either direction against the borrower is an
-- absolute refusal (credit is a pairwise surface); a member never
-- funds their own request. Eligibility (KYC + adult) is re-proved.
-- Outcomes: 'funded' | 'forbidden' | 'kyc_required' | 'adult_required'
-- | 'unknown_loan' | 'illegal_state' | 'self_funding' | 'blocked'
-- | 'wallet_unavailable' | the place_wallet_hold outcomes.
CREATE OR REPLACE FUNCTION fund_loan(p_loan uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user         uuid := app_user();
    v_kyc          boolean;
    v_adult        boolean;
    v_l            lending_loans%ROWTYPE;
    v_wallet       uuid;
    v_hold_outcome text;
    v_hold         uuid;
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
    SELECT * INTO v_l FROM lending_loans l
     WHERE l.loan_id = p_loan FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_loan';
    END IF;
    IF v_l.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    IF v_l.borrower = v_user THEN
        RETURN 'self_funding';
    END IF;
    -- A block in either direction is an absolute refusal.
    IF EXISTS (SELECT 1 FROM blocks b
                WHERE (b.blocker = LEAST(v_user, v_l.borrower)
                       AND b.blocked = GREATEST(v_user, v_l.borrower))
                   OR (b.blocked = LEAST(v_user, v_l.borrower)
                       AND b.blocker = GREATEST(v_user, v_l.borrower))) THEN
        RETURN 'blocked';
    END IF;
    SELECT w.wallet_id INTO v_wallet FROM wallets w
     WHERE w.owner = v_user AND w.kind = 'user' AND w.status = 'active';
    IF v_wallet IS NULL THEN
        RETURN 'wallet_unavailable';
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_hold
      FROM place_wallet_hold(v_wallet, v_l.principal_minor, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        RETURN v_hold_outcome;
    END IF;
    PERFORM _lending_pay_held(v_hold, v_user, v_l.borrower,
                              v_l.principal_minor);
    UPDATE lending_loans
       SET state = 'active', lender = v_user, funded_at = now(),
           due_at = now() + make_interval(days => v_l.term_days)
     WHERE loan_id = p_loan;
    INSERT INTO lending_events (loan_id, actor, from_state, to_state)
    VALUES (p_loan, v_user, 'open', 'active');
    RETURN 'funded';
END $$;

-- Repay: one shot, principal + interest with truncating integer bps
-- maths — the amount the edge displays is this exact computation, so
-- what you see is what moves. The hold IS the repayment; the loan
-- stays active until the lender confirms (or the borrower disputes
-- and moderation resolves). The borrower re-proves KYC at use.
-- Outcome 'held' carries the repayment id; other outcomes:
-- 'forbidden' | 'kyc_required' | 'unknown_loan' | 'illegal_state'
-- | 'repayment_pending' | 'wallet_unavailable' | the
-- place_wallet_hold outcomes.
CREATE OR REPLACE FUNCTION repay_loan(p_loan uuid)
RETURNS TABLE(outcome text, repayment_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user         uuid := app_user();
    v_l            lending_loans%ROWTYPE;
    v_wallet       uuid;
    v_amount       bigint;
    v_hold_outcome text;
    v_hold         uuid;
    v_id           uuid;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM users u
                    WHERE u.user_id = v_user
                      AND u.kyc_state = 'verified') THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_l FROM lending_loans l
     WHERE l.loan_id = p_loan FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_loan', NULL::uuid;
        RETURN;
    END IF;
    IF v_l.borrower <> v_user THEN
        RETURN QUERY SELECT 'forbidden', NULL::uuid;
        RETURN;
    END IF;
    IF v_l.state <> 'active' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM lending_repayments r
                WHERE r.loan_id = p_loan
                  AND r.state IN ('held', 'disputed')) THEN
        RETURN QUERY SELECT 'repayment_pending', NULL::uuid;
        RETURN;
    END IF;
    v_amount := v_l.principal_minor
                + (v_l.principal_minor * v_l.interest_bps) / 10000;
    SELECT w.wallet_id INTO v_wallet FROM wallets w
     WHERE w.owner = v_user AND w.kind = 'user' AND w.status = 'active';
    IF v_wallet IS NULL THEN
        RETURN QUERY SELECT 'wallet_unavailable', NULL::uuid;
        RETURN;
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_hold
      FROM place_wallet_hold(v_wallet, v_amount, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        RETURN QUERY SELECT v_hold_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO lending_repayments (loan_id, hold_id, amount_minor)
    VALUES (p_loan, v_hold, v_amount)
    RETURNING lending_repayments.repayment_id INTO v_id;
    INSERT INTO lending_events (loan_id, actor, from_state, to_state)
    VALUES (p_loan, v_user, 'active', 'repayment_held');
    RETURN QUERY SELECT 'held', v_id;
END $$;

-- The lender confirms a held repayment: the hold pays over and the
-- loan is repaid. Receiving money re-proves nothing beyond identity —
-- the AMD-EST-02 collect discipline.
-- Outcomes: 'confirmed' | 'forbidden' | 'unknown_loan'
-- | 'illegal_state' | 'no_repayment'.
CREATE OR REPLACE FUNCTION confirm_repayment(p_loan uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_l    lending_loans%ROWTYPE;
    v_r    lending_repayments%ROWTYPE;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_l FROM lending_loans l
     WHERE l.loan_id = p_loan FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_loan';
    END IF;
    IF v_l.lender IS DISTINCT FROM v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_l.state <> 'active' THEN
        RETURN 'illegal_state';
    END IF;
    SELECT * INTO v_r FROM lending_repayments r
     WHERE r.loan_id = p_loan
       AND r.state IN ('held', 'disputed') FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'no_repayment';
    END IF;
    IF v_r.state <> 'held' THEN
        RETURN 'illegal_state';
    END IF;
    PERFORM _lending_pay_held(v_r.hold_id, v_l.borrower, v_l.lender,
                              v_r.amount_minor);
    UPDATE lending_repayments
       SET state = 'settled', settled_at = now()
     WHERE repayment_id = v_r.repayment_id;
    UPDATE lending_loans
       SET state = 'repaid', repaid_at = now()
     WHERE loan_id = p_loan;
    INSERT INTO lending_events (loan_id, actor, from_state, to_state)
    VALUES (p_loan, v_user, 'active', 'repaid');
    RETURN 'confirmed';
END $$;

-- ------------------------------------------------------------ AMD-LND-03 --

-- Dispute a held repayment. Always available — no settlement gate, a
-- dispute never moves value (the AMD-EST-02 discipline). The borrower
-- disputes their own payment; the hold stays put and moderation
-- resolves it. The loan stays active throughout.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_repayment'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION dispute_repayment(p_repayment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_r    lending_repayments%ROWTYPE;
    v_l    lending_loans%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_r FROM lending_repayments r
     WHERE r.repayment_id = p_repayment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_repayment';
    END IF;
    SELECT * INTO v_l FROM lending_loans l
     WHERE l.loan_id = v_r.loan_id;
    IF v_user <> v_l.borrower THEN
        RETURN 'forbidden';
    END IF;
    IF v_r.state <> 'held' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE lending_repayments
       SET state = 'disputed', disputed_at = now()
     WHERE repayment_id = p_repayment;
    INSERT INTO lending_events (loan_id, actor, from_state, to_state)
    VALUES (v_r.loan_id, v_user, 'active', 'repayment_disputed');
    RETURN 'disputed';
END $$;

-- Moderation resolves a disputed repayment deterministically:
--   refund  — the hold is voided back to the borrower and the loan
--             stays active (the obligation stands; the borrower may
--             repay again);
--   release — the hold pays to the lender and the loan is repaid.
-- A dispute only ever sits over a HELD repayment, so the value is
-- resolvable both ways at any moment.
-- Outcomes: 'resolved' | 'forbidden' | 'invalid_decision'
-- | 'unknown_repayment' | 'illegal_state'.
CREATE OR REPLACE FUNCTION resolve_loan_repayment(
    p_repayment uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_r    lending_repayments%ROWTYPE;
    v_l    lending_loans%ROWTYPE;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_r FROM lending_repayments r
     WHERE r.repayment_id = p_repayment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_repayment';
    END IF;
    SELECT * INTO v_l FROM lending_loans l
     WHERE l.loan_id = v_r.loan_id;
    IF v_r.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    IF p_decision = 'refund' THEN
        PERFORM void_wallet_hold(v_r.hold_id);
        UPDATE lending_repayments
           SET state = 'refunded', settled_at = now()
         WHERE repayment_id = p_repayment;
        INSERT INTO lending_events (loan_id, actor, from_state,
                                    to_state)
        VALUES (v_r.loan_id, v_user, 'active', 'repayment_refunded');
    ELSE
        PERFORM _lending_pay_held(v_r.hold_id, v_l.borrower, v_l.lender,
                                  v_r.amount_minor);
        UPDATE lending_repayments
           SET state = 'settled', settled_at = now()
         WHERE repayment_id = p_repayment;
        UPDATE lending_loans
           SET state = 'repaid', repaid_at = now()
         WHERE loan_id = v_r.loan_id;
        INSERT INTO lending_events (loan_id, actor, from_state,
                                    to_state)
        VALUES (v_r.loan_id, v_user, 'active', 'repaid');
    END IF;
    RETURN 'resolved';
END $$;

-- ------------------------------------------------------------ AMD-LND-04 --

-- Forgive an active or defaulted loan: the lender's one-way gift — no
-- value moves, so no settlement gate. A loan with a live repayment
-- refuses: the held value resolves first.
-- Outcomes: 'forgiven' | 'forbidden' | 'unknown_loan'
-- | 'illegal_state' | 'repayment_pending'.
CREATE OR REPLACE FUNCTION forgive_loan(p_loan uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_l    lending_loans%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_l FROM lending_loans l
     WHERE l.loan_id = p_loan FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_loan';
    END IF;
    IF v_l.lender IS DISTINCT FROM v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_l.state NOT IN ('active', 'defaulted') THEN
        RETURN 'illegal_state';
    END IF;
    IF EXISTS (SELECT 1 FROM lending_repayments r
                WHERE r.loan_id = p_loan
                  AND r.state IN ('held', 'disputed')) THEN
        RETURN 'repayment_pending';
    END IF;
    UPDATE lending_loans
       SET state = 'forgiven', forgiven_at = now()
     WHERE loan_id = p_loan;
    INSERT INTO lending_events (loan_id, actor, from_state, to_state)
    VALUES (p_loan, v_user, v_l.state, 'forgiven');
    RETURN 'forgiven';
END $$;

-- ------------------------------------------------------------ AMD-LND-05 --

-- The lifecycle clocks: an unfunded request expires at 30 days (no
-- value was ever held — a clean expiry); an active loan past its due
-- date plus the 7-day grace defaults. A loan with a live repayment
-- never defaults on the clock: the held value resolves first. The
-- expirer refuses to run without the settlement gate — housekeeping
-- is operator-gated everywhere. Returns the number of loans moved.
CREATE OR REPLACE FUNCTION expire_stale_lending()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-LND-05)';
    END IF;
    FOR r IN
        SELECT l.loan_id FROM lending_loans l
         WHERE l.state = 'open'
           AND l.created_at < now() - interval '30 days'
    LOOP
        UPDATE lending_loans
           SET state = 'expired', expired_at = now()
         WHERE loan_id = r.loan_id;
        INSERT INTO lending_events (loan_id, actor, from_state,
                                    to_state)
        VALUES (r.loan_id, NULL, 'open', 'expired');
        n := n + 1;
    END LOOP;
    FOR r IN
        SELECT l.loan_id FROM lending_loans l
         WHERE l.state = 'active'
           AND l.due_at < now() - interval '7 days'
           AND NOT EXISTS (SELECT 1 FROM lending_repayments rp
                            WHERE rp.loan_id = l.loan_id
                              AND rp.state IN ('held', 'disputed'))
    LOOP
        UPDATE lending_loans
           SET state = 'defaulted', defaulted_at = now()
         WHERE loan_id = r.loan_id;
        INSERT INTO lending_events (loan_id, actor, from_state,
                                    to_state)
        VALUES (r.loan_id, NULL, 'active', 'defaulted');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- ------------------------------------------------------------ AMD-LND-06 --

-- The lending surface joins the export. Loan and repayment rows are
-- financial records — they survive account deletion tied to the
-- tombstone, exactly like transfers, orders, swaps, bookings, savings
-- and estate dues (AMD-PAY-09/14).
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

-- The lending queues join reconciliation — the AMD-ESC-02 visibility
-- discipline applied to member-to-member credit.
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
                                 AND l.due_at < now() - interval '7 days')
    );
END $$;

-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON lending_loans, lending_repayments, lending_events
    TO presence_app;
GRANT EXECUTE ON FUNCTION create_loan_request(bigint, integer, integer) TO presence_app;
GRANT EXECUTE ON FUNCTION cancel_loan_request(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION fund_loan(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION repay_loan(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION confirm_repayment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_repayment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_loan_repayment(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION forgive_loan(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_lending() TO presence_app;

COMMIT;
