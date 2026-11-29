-- 0049_investments.sql — SRS Addendum 001, AMD-INV-01..06 (batch 79)
--
-- The investments vertical: members subscribe to investment products
-- from the platform's governed catalogue. A verified adult member who
-- has explicitly switched the vertical ON — investments is the first
-- default-OFF vertical (AMD-VERT-04) — picks a product, and the amount
-- moves into an AMD-PAY-12 hold at subscription time; the settlement
-- sweep confirms the subscription, pins the payout (principal plus the
-- DECLARED per-term yield, floored to the minor unit) and the maturity
-- date, and moves the value from the member's wallet to the product's
-- settlement wallet inside the AMD-PAY-15 settlement gate. At maturity
-- the sweep pays the pinned payout back to the member with a receipt.
-- A product that goes inactive before confirmation and a position the
-- sweep cannot confirm inside 24 hours both fail with a full refund;
-- the investor can cancel while the position is still held; platform
-- moderation can reverse a paid position deterministically. A matured
-- position whose product wallet cannot cover the payout STAYS ACTIVE —
-- reconciliation counts it and a later sweep after the top-up pays it;
-- there are NO partial payouts. Value moves exclusively through the
-- hold and the AMD-PAY-11 ledger — no new value machinery.
--
-- AMD-INV-01  the product catalogue: investment_products pins the
--             platform-managed catalogue — slug, label, category
--             (money-market, fixed-income, agri, real-estate), the
--             declared risk level (low, moderate, high), the term
--             (30..365 days), the DECLARED per-term yield in basis
--             points (1..2000 — declared, never guaranteed), the
--             per-product amount bounds and the product's own
--             settlement wallet (kind 'product', owner NULL — invisible
--             to every application-scoped read, exactly like the
--             AMD-PAY-13 fee wallet and the AMD-BIL-01 biller wallets).
--             Products are never deleted — a product goes inactive —
--             and every term but the active flag is immutable. The
--             catalogue row marks investments requires_kyc AND
--             requires_adult with default_enabled false: the vertical
--             is OFF until the member explicitly opts in, and the
--             subscribe definer re-proves all three standings at use.
-- AMD-INV-02  the position: investment_positions pins the investor,
--             the product, the amount (inside the product's bounds,
--             never above 10,000,000 minor NGN) and the hold with a
--             unique back-reference. There is NO free text — no memo,
--             no note — and a position never touches matching,
--             discovery or the interest graph. The payout pins at
--             activation and never recomputes. The state machine is
--             held -> active|failed|cancelled, active -> paid and
--             paid -> reversed, DB-enforced, stamps required.
-- AMD-INV-03  the subscription: subscribe_investment moves the amount
--             into an AMD-PAY-12 hold on the INVESTOR's own wallet in
--             one definer. Subscribing moves a reservation on the rail,
--             so it is settlement-gated and re-proves the caller's KYC,
--             their age AND their explicit opt-in through the
--             AMD-VERT-03 resolver — a member who has not switched the
--             vertical on gets 'opt_in_required'. Outcome 'held'
--             carries the position id; other outcomes: 'forbidden'
--             | 'kyc_required' | 'adult_required' | 'opt_in_required'
--             | 'unknown_product' | 'product_inactive'
--             | 'invalid_amount' | 'wallet_unavailable'
--             | the place_wallet_hold outcomes.
-- AMD-INV-04  the settlement sweep: settle_investments refuses to run
--             without the settlement gate and walks two queues
--             deterministically. The held queue, in created-at order:
--             a position the sweep cannot confirm inside 24 hours fails
--             'confirmation_timeout' with a full refund, one whose
--             product went inactive fails 'product_inactive' with a
--             full refund; everything else activates — the hold voids,
--             the paired AMD-PAY-11 entries move the value member ->
--             product wallet, and the payout and the maturity date pin.
--             The maturity queue, in maturity-at order: a matured
--             position pays out product wallet -> member with its
--             receipt; one the product wallet cannot cover STAYS ACTIVE
--             for a later sweep after the top-up. The ungranted
--             internals _inv_activate_held and _inv_pay_matured do the
--             moving.
-- AMD-INV-05  cancellation and reversal: the investor cancels a held
--             position — the hold voids, nothing ever moved; there is
--             NO early exit from an active position in v1, the member
--             is locked to maturity. Platform moderation reverses a
--             PAID position deterministically — the paired entries move
--             the exact payout back member -> product wallet (the
--             audit-recovery path); a reversal the member balance can
--             no longer cover raises, loud and named.
-- AMD-INV-06  the clock and the record: a held position the sweep
--             cannot confirm inside 24 hours fails
--             'confirmation_timeout' with a full refund. investment_log
--             is append-only; products are readable while active
--             (moderation sees all), positions and the log are
--             investor-or-moderator; the DSAR export gains the
--             'investments' key and reconciliation gains
--             pendingInvestments, oldestPendingInvestmentSeconds,
--             stuckInvestments, maturedUnpaidPositions and
--             oldestMaturedUnpaidSeconds.
--
-- v1 scope notes: a subscription is member -> product — the product is
-- a platform settlement account, not a member, so there is no pairwise
-- block surface and no member dispute (a held position is the
-- investor's to cancel; a paid position is moderation's to reverse —
-- the support path). The catalogue carries DECLARED yields only: the
-- platform never promises a return — no guaranteed-return language
-- anywhere in the product surface, and the payout is computed and
-- pinned at activation so it can never drift. The licensed-provider
-- rails (real fund managers and SEC-licensed issuers) are the upgrade
-- path — the sweep models provider confirmation and payout inside the
-- platform until then, exactly like the reference engines stand in for
-- the real OpenKYC stack. There is no secondary market (a position is
-- not transferable), no early exit (the member is locked to maturity),
-- no mid-term dividends (the payout lands once, at maturity), no
-- auto-rollover (a paid position is final — a new subscription is a
-- fresh decision that re-proves the gate standings), no
-- member-to-member investment, no free text anywhere, and no
-- product-onboarding self-serve (the catalogue is platform-managed;
-- product onboarding rides the AMD-ONB stakeholder pipeline as the
-- upgrade path).

BEGIN;

-- ------------------------------------------------------------ AMD-INV-01 --

-- Product settlement accounts ride the wallet rail as a fourth kind.
-- owner NULL keeps them invisible to every application-scoped read
-- (the AMD-PAY-13 fee-wallet discipline, extended by AMD-BIL-01); the
-- platform fee wallet's partial unique index is untouched.
ALTER TABLE wallets DROP CONSTRAINT wallets_kind_check;
ALTER TABLE wallets ADD CONSTRAINT wallets_kind_check
    CHECK (kind IN ('user', 'platform', 'biller', 'product'));

CREATE TABLE investment_products (
    product_id      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    slug            text NOT NULL UNIQUE
                    CHECK (slug ~ '^[a-z0-9-]{2,40}$'),
    label           text NOT NULL
                    CHECK (char_length(label) BETWEEN 1 AND 60),
    category        text NOT NULL
                    CHECK (category IN ('money-market', 'fixed-income',
                                        'agri', 'real-estate')),
    risk            text NOT NULL
                    CHECK (risk IN ('low', 'moderate', 'high')),
    term_days       integer NOT NULL
                    CHECK (term_days BETWEEN 30 AND 365),
    yield_bps       integer NOT NULL
                    CHECK (yield_bps BETWEEN 1 AND 2000),
    min_minor       bigint NOT NULL CHECK (min_minor >= 1),
    max_minor       bigint NOT NULL
                    CHECK (max_minor <= 10000000),
    active          boolean NOT NULL DEFAULT true,
    wallet_id       uuid NOT NULL UNIQUE REFERENCES wallets (wallet_id),
    created_at      timestamptz NOT NULL DEFAULT now(),
    CHECK (max_minor >= min_minor)
);
CREATE INDEX investment_products_category_idx
    ON investment_products (category) WHERE active;

-- ------------------------------------------------------------ AMD-INV-02 --

CREATE TABLE investment_positions (
    position_id    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    investor       uuid NOT NULL REFERENCES users (user_id),
    product_id     uuid NOT NULL
                   REFERENCES investment_products (product_id),
    amount_minor   bigint NOT NULL
                   CHECK (amount_minor BETWEEN 1 AND 10000000),
    currency       text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state          text NOT NULL DEFAULT 'held'
                   CHECK (state IN ('held', 'active', 'paid', 'failed',
                                    'cancelled', 'reversed')),
    hold_id        uuid UNIQUE REFERENCES wallet_holds (hold_id),
    payout_minor   bigint CHECK (payout_minor >= 1),
    receipt_ref    text,
    failure_reason text
                   CHECK (failure_reason IN ('product_inactive',
                                             'confirmation_timeout')),
    created_at     timestamptz NOT NULL DEFAULT now(),
    active_at      timestamptz,
    maturity_at    timestamptz,
    paid_at        timestamptz,
    failed_at      timestamptz,
    cancelled_at   timestamptz,
    reversed_at    timestamptz
);
CREATE INDEX investment_positions_state_idx
    ON investment_positions (state) WHERE state IN ('held', 'active');
CREATE INDEX investment_positions_investor_idx
    ON investment_positions (investor);
CREATE INDEX investment_positions_product_idx
    ON investment_positions (product_id);

CREATE TABLE investment_log (
    entry_id    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    position_id uuid NOT NULL
                REFERENCES investment_positions (position_id),
    actor       uuid REFERENCES users (user_id),
    from_state  text,
    to_state    text NOT NULL,
    at          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX investment_log_position_idx ON investment_log (position_id);

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION investment_products_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'investment_products is append-only — deactivate instead (AMD-INV-01)';
    END IF;
    IF NEW.slug <> OLD.slug
       OR NEW.label <> OLD.label
       OR NEW.category <> OLD.category
       OR NEW.risk <> OLD.risk
       OR NEW.term_days <> OLD.term_days
       OR NEW.yield_bps <> OLD.yield_bps
       OR NEW.min_minor <> OLD.min_minor
       OR NEW.max_minor <> OLD.max_minor
       OR NEW.wallet_id <> OLD.wallet_id
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'product terms are immutable (AMD-INV-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER investment_products_guard
    BEFORE UPDATE OR DELETE ON investment_products
    FOR EACH ROW EXECUTE FUNCTION investment_products_guard();

CREATE OR REPLACE FUNCTION investment_positions_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'investment_positions is append-only (AMD-INV-02)';
    END IF;
    IF NEW.investor <> OLD.investor
       OR NEW.product_id <> OLD.product_id
       OR NEW.amount_minor <> OLD.amount_minor
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at
       OR NEW.hold_id IS DISTINCT FROM OLD.hold_id THEN
        RAISE EXCEPTION 'investment position terms are immutable (AMD-INV-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp, no payout, no receipt.
        IF NEW.active_at IS DISTINCT FROM OLD.active_at
           OR NEW.maturity_at IS DISTINCT FROM OLD.maturity_at
           OR NEW.paid_at IS DISTINCT FROM OLD.paid_at
           OR NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at
           OR NEW.payout_minor IS DISTINCT FROM OLD.payout_minor
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason THEN
            RAISE EXCEPTION 'same-state investment position update moves no stamps (AMD-INV-02)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'held'
             AND NEW.state IN ('active', 'failed', 'cancelled'))
            OR (OLD.state = 'active' AND NEW.state = 'paid')
            OR (OLD.state = 'paid' AND NEW.state = 'reversed')) THEN
        RAISE EXCEPTION 'illegal investment position transition % -> % (AMD-INV-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'active' THEN
        -- The payout and the maturity date pin with the activation.
        IF NEW.active_at IS NULL OR NEW.maturity_at IS NULL
           OR NEW.payout_minor IS NULL THEN
            RAISE EXCEPTION 'active position requires active_at, maturity_at and payout_minor (AMD-INV-04)';
        END IF;
        IF NEW.paid_at IS DISTINCT FROM OLD.paid_at
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at THEN
            RAISE EXCEPTION 'an activation moves no other stamps (AMD-INV-04)';
        END IF;
    ELSIF NEW.state = 'paid' THEN
        -- The receipt lands with the payout; the pinned payout and the
        -- activation stamps never move again.
        IF NEW.paid_at IS NULL OR NEW.receipt_ref IS NULL THEN
            RAISE EXCEPTION 'paid position requires paid_at and receipt_ref (AMD-INV-04)';
        END IF;
        IF NEW.active_at IS DISTINCT FROM OLD.active_at
           OR NEW.maturity_at IS DISTINCT FROM OLD.maturity_at
           OR NEW.payout_minor IS DISTINCT FROM OLD.payout_minor
           OR NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at THEN
            RAISE EXCEPTION 'a payout moves no other stamps (AMD-INV-04)';
        END IF;
    ELSIF NEW.state = 'failed' THEN
        -- The failure reason lands with the failure; no receipt moves.
        IF NEW.failed_at IS NULL OR NEW.failure_reason IS NULL THEN
            RAISE EXCEPTION 'failed position requires failed_at and failure_reason (AMD-INV-06)';
        END IF;
        IF NEW.active_at IS DISTINCT FROM OLD.active_at
           OR NEW.maturity_at IS DISTINCT FROM OLD.maturity_at
           OR NEW.payout_minor IS DISTINCT FROM OLD.payout_minor
           OR NEW.paid_at IS DISTINCT FROM OLD.paid_at
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at THEN
            RAISE EXCEPTION 'a failure moves no other stamps (AMD-INV-06)';
        END IF;
    ELSIF NEW.state = 'cancelled' THEN
        IF NEW.cancelled_at IS NULL THEN
            RAISE EXCEPTION 'cancelled position requires cancelled_at (AMD-INV-05)';
        END IF;
        IF NEW.active_at IS DISTINCT FROM OLD.active_at
           OR NEW.maturity_at IS DISTINCT FROM OLD.maturity_at
           OR NEW.payout_minor IS DISTINCT FROM OLD.payout_minor
           OR NEW.paid_at IS DISTINCT FROM OLD.paid_at
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at THEN
            RAISE EXCEPTION 'a cancellation moves no other stamps (AMD-INV-05)';
        END IF;
    ELSE
        -- reversed: only the reversal stamp moves.
        IF NEW.reversed_at IS NULL THEN
            RAISE EXCEPTION 'reversed position requires reversed_at (AMD-INV-05)';
        END IF;
        IF NEW.active_at IS DISTINCT FROM OLD.active_at
           OR NEW.maturity_at IS DISTINCT FROM OLD.maturity_at
           OR NEW.payout_minor IS DISTINCT FROM OLD.payout_minor
           OR NEW.paid_at IS DISTINCT FROM OLD.paid_at
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at THEN
            RAISE EXCEPTION 'a reversal moves no other stamps (AMD-INV-05)';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER investment_positions_guard
    BEFORE UPDATE OR DELETE ON investment_positions
    FOR EACH ROW EXECUTE FUNCTION investment_positions_guard();

CREATE OR REPLACE FUNCTION investment_log_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'investment_log is append-only (AMD-INV-06)';
END $$;
CREATE TRIGGER investment_log_guard
    BEFORE UPDATE OR DELETE ON investment_log
    FOR EACH ROW EXECUTE FUNCTION investment_log_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE investment_products ENABLE ROW LEVEL SECURITY;
ALTER TABLE investment_positions ENABLE ROW LEVEL SECURITY;
ALTER TABLE investment_log ENABLE ROW LEVEL SECURITY;

-- Active products are discoverable (a member browses the catalogue
-- before subscribing); moderation sees all. Positions and the log are
-- investor-or-moderator. No write policies — every write flows through
-- the definers. Browsing the catalogue is NOT using the vertical: the
-- default-OFF opt-in gate lives in the subscribe definer
-- (AMD-INV-03) and in the edge gate on the /v1/investments prefix
-- (AMD-VERT-03).
CREATE POLICY investment_products_read ON investment_products
    FOR SELECT USING (active OR app_moderator());
CREATE POLICY investment_positions_read ON investment_positions
    FOR SELECT USING (investor = app_user() OR app_moderator());
CREATE POLICY investment_log_read ON investment_log
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM investment_positions p
         WHERE p.position_id = investment_log.position_id
           AND p.investor = app_user()));

-- ------------------------------------------------- the seeded catalogue --
-- Four starter products with fixed wallet and product ids — pinned so
-- the rail, the tests and the ops runbooks name the same accounts (the
-- AMD-PAY-13 fee-wallet discipline). Yields are DECLARED per-term
-- yields in basis points — never guaranteed.

INSERT INTO wallets (wallet_id, owner, kind, currency) VALUES
    ('00000000-0000-0000-0000-00000000c101', NULL, 'product', 'NGN'),
    ('00000000-0000-0000-0000-00000000c102', NULL, 'product', 'NGN'),
    ('00000000-0000-0000-0000-00000000c103', NULL, 'product', 'NGN'),
    ('00000000-0000-0000-0000-00000000c104', NULL, 'product', 'NGN');

INSERT INTO investment_products
    (product_id, slug, label, category, risk, term_days, yield_bps,
     min_minor, max_minor, wallet_id)
VALUES
    ('00000000-0000-0000-0000-00000000c111', 'mmf-naira',
     'Naira Money Market Fund', 'money-market', 'low', 90, 450,
     100000, 10000000,
     '00000000-0000-0000-0000-00000000c101'),
    ('00000000-0000-0000-0000-00000000c112', 'treasury-note',
     'Treasury Note 182', 'fixed-income', 'low', 182, 900,
     500000, 10000000,
     '00000000-0000-0000-0000-00000000c102'),
    ('00000000-0000-0000-0000-00000000c113', 'agri-cycle',
     'Agri Cycle Pool', 'agri', 'moderate', 120, 1200,
     250000, 5000000,
     '00000000-0000-0000-0000-00000000c103'),
    ('00000000-0000-0000-0000-00000000c114', 'estate-yield',
     'Estate Yield Note', 'real-estate', 'high', 365, 1800,
     1000000, 10000000,
     '00000000-0000-0000-0000-00000000c104');

-- ------------------------------------------------------------ AMD-INV-03 --

-- Subscribe: the amount moves into an AMD-PAY-12 hold on the
-- INVESTOR's own wallet in one definer. Subscribing moves a
-- reservation on the rail, so it is settlement-gated; it re-proves the
-- caller's KYC, their age AND their explicit opt-in — investments is
-- the first default-OFF vertical (AMD-VERT-04), and the opt-in is
-- re-proved at use through the AMD-VERT-03 resolver, not just at
-- settings time. Outcome 'held' carries the position id; other
-- outcomes: 'forbidden' | 'kyc_required' | 'adult_required'
-- | 'opt_in_required' | 'unknown_product' | 'product_inactive'
-- | 'invalid_amount' | 'wallet_unavailable' | the place_wallet_hold
-- outcomes.
CREATE OR REPLACE FUNCTION subscribe_investment(
    p_product text, p_amount_minor bigint)
RETURNS TABLE(outcome text, position_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user  uuid := app_user();
    v_kyc   boolean;
    v_adult boolean;
    v_p     investment_products%ROWTYPE;
    v_wallet uuid;
    v_hold_outcome text;
    v_hold  uuid;
    v_id    uuid;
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
    IF NOT vertical_enabled('investments') THEN
        RETURN QUERY SELECT 'opt_in_required', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_p FROM investment_products pr
     WHERE pr.slug = p_product;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_product', NULL::uuid;
        RETURN;
    END IF;
    IF NOT v_p.active THEN
        RETURN QUERY SELECT 'product_inactive', NULL::uuid;
        RETURN;
    END IF;
    IF p_amount_minor IS NULL
       OR p_amount_minor < v_p.min_minor
       OR p_amount_minor > v_p.max_minor THEN
        RETURN QUERY SELECT 'invalid_amount', NULL::uuid;
        RETURN;
    END IF;
    SELECT w.wallet_id INTO v_wallet FROM wallets w
     WHERE w.owner = v_user AND w.kind = 'user' AND w.status = 'active';
    IF v_wallet IS NULL THEN
        RETURN QUERY SELECT 'wallet_unavailable', NULL::uuid;
        RETURN;
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_hold
      FROM place_wallet_hold(v_wallet, p_amount_minor, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        RETURN QUERY SELECT v_hold_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO investment_positions (investor, product_id,
                                      amount_minor, hold_id)
    VALUES (v_user, v_p.product_id, p_amount_minor, v_hold)
    RETURNING investment_positions.position_id INTO v_id;
    INSERT INTO investment_log (position_id, actor, from_state,
                                to_state)
    VALUES (v_id, v_user, NULL, 'held');
    RETURN QUERY SELECT 'held', v_id;
END $$;

-- ------------------------------------------------------------ AMD-INV-04 --

-- Internal: void a hold and move its amount from the investor's wallet
-- to the product's settlement wallet with fresh ledger sums (the
-- AMD-JOB-04 transfer discipline). Runs inside settle_investments; NOT
-- granted to presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _inv_activate_held(
    p_hold uuid, p_investor uuid, p_product_wallet uuid,
    p_amount bigint)
RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_investor_wallet uuid;
    v_balance         bigint;
BEGIN
    PERFORM void_wallet_hold(p_hold);
    SELECT w.wallet_id INTO v_investor_wallet FROM wallets w
     WHERE w.owner = p_investor AND w.kind = 'user'
       AND w.status = 'active';
    IF v_investor_wallet IS NULL THEN
        RAISE EXCEPTION 'investor wallet unavailable (AMD-INV-04)';
    END IF;
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_investor_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_investor_wallet, 'transfer_out', p_amount,
            v_balance - p_amount);
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = p_product_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (p_product_wallet, 'transfer_in', p_amount,
            v_balance + p_amount);
END $$;

-- Internal: pay a matured position — the paired entries move the
-- pinned payout from the product's settlement wallet to the investor
-- with fresh ledger sums. Returns false when the product wallet cannot
-- cover the payout: the position STAYS ACTIVE, reconciliation counts
-- it under maturedUnpaidPositions and a later sweep after the top-up
-- pays it — there are NO partial payouts. Runs inside
-- settle_investments; NOT granted to presence_app.
CREATE OR REPLACE FUNCTION _inv_pay_matured(
    p_position uuid)
RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_pos             investment_positions%ROWTYPE;
    v_product_wallet  uuid;
    v_investor_wallet uuid;
    v_balance         bigint;
BEGIN
    SELECT * INTO v_pos FROM investment_positions p
     WHERE p.position_id = p_position;
    SELECT pr.wallet_id INTO v_product_wallet
      FROM investment_products pr
     WHERE pr.product_id = v_pos.product_id;
    SELECT w.wallet_id INTO v_investor_wallet FROM wallets w
     WHERE w.owner = v_pos.investor AND w.kind = 'user'
       AND w.status = 'active';
    IF v_investor_wallet IS NULL THEN
        RAISE EXCEPTION 'investor wallet unavailable (AMD-INV-04)';
    END IF;
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_product_wallet;
    IF v_balance < v_pos.payout_minor THEN
        RETURN false;
    END IF;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_product_wallet, 'transfer_out', v_pos.payout_minor,
            v_balance - v_pos.payout_minor);
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_investor_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_investor_wallet, 'transfer_in', v_pos.payout_minor,
            v_balance + v_pos.payout_minor);
    RETURN true;
END $$;

-- The settlement sweep: two queues, deterministic. The held queue, in
-- created-at order — a position the sweep cannot confirm inside 24
-- hours fails 'confirmation_timeout' with a full refund, one whose
-- product went inactive fails 'product_inactive' with a full refund;
-- everything else activates member -> product wallet with the payout
-- and the maturity date pinned. The maturity queue, in maturity-at
-- order — a matured position pays out with its receipt; one the
-- product wallet cannot cover stays active for a later sweep. The
-- sweep refuses to run without the settlement gate: housekeeping is
-- operator-gated everywhere. Returns the number of positions moved.
CREATE OR REPLACE FUNCTION settle_investments()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    p record;
    n integer := 0;
    v_reason  text;
    v_receipt text;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-INV-04)';
    END IF;
    -- Pass 1: the held queue — confirm or fail.
    FOR p IN
        SELECT pos.position_id, pos.investor, pos.amount_minor,
               pos.hold_id, pos.created_at,
               pr.active AS product_active, pr.term_days,
               pr.yield_bps, pr.wallet_id AS product_wallet
          FROM investment_positions pos
          JOIN investment_products pr ON pr.product_id = pos.product_id
         WHERE pos.state = 'held'
         ORDER BY pos.created_at
         FOR UPDATE OF pos
    LOOP
        IF p.created_at < now() - interval '24 hours' THEN
            v_reason := 'confirmation_timeout';
        ELSIF NOT p.product_active THEN
            v_reason := 'product_inactive';
        ELSE
            v_reason := NULL;
        END IF;
        IF v_reason IS NOT NULL THEN
            PERFORM void_wallet_hold(p.hold_id);
            UPDATE investment_positions
               SET state = 'failed', failed_at = now(),
                   failure_reason = v_reason
             WHERE position_id = p.position_id;
            INSERT INTO investment_log (position_id, actor, from_state,
                                        to_state)
            VALUES (p.position_id, NULL, 'held', 'failed');
        ELSE
            PERFORM _inv_activate_held(p.hold_id, p.investor,
                                       p.product_wallet, p.amount_minor);
            UPDATE investment_positions
               SET state = 'active', active_at = now(),
                   maturity_at = now()
                       + p.term_days * interval '1 day',
                   payout_minor = p.amount_minor
                       + (p.amount_minor * p.yield_bps) / 10000
             WHERE position_id = p.position_id;
            INSERT INTO investment_log (position_id, actor, from_state,
                                        to_state)
            VALUES (p.position_id, NULL, 'held', 'active');
        END IF;
        n := n + 1;
    END LOOP;
    -- Pass 2: the maturity queue — pay what the product wallet covers;
    -- a position it cannot cover stays active for a later sweep.
    FOR p IN
        SELECT pos.position_id
          FROM investment_positions pos
         WHERE pos.state = 'active'
           AND pos.maturity_at <= now()
         ORDER BY pos.maturity_at
         FOR UPDATE OF pos
    LOOP
        IF _inv_pay_matured(p.position_id) THEN
            v_receipt := 'INV-' || upper(substr(md5(p.position_id::text),
                                                1, 12));
            UPDATE investment_positions
               SET state = 'paid', paid_at = now(),
                   receipt_ref = v_receipt
             WHERE position_id = p.position_id;
            INSERT INTO investment_log (position_id, actor, from_state,
                                        to_state)
            VALUES (p.position_id, NULL, 'active', 'paid');
            n := n + 1;
        END IF;
    END LOOP;
    RETURN n;
END $$;

-- ------------------------------------------------------------ AMD-INV-05 --

-- Cancel a held position: the hold voids — nothing ever moved (a held
-- position is not yet the member's money at work). Cancelling releases
-- a reservation on the rail, so it is settlement-gated. Only the
-- investor, only while held — there is NO early exit from an active
-- position in v1, the member is locked to maturity.
-- Outcomes: 'cancelled' | 'forbidden' | 'unknown_position'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION cancel_investment(p_position uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    investment_positions%ROWTYPE;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_p FROM investment_positions pos
     WHERE pos.position_id = p_position FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_position';
    END IF;
    IF v_p.investor <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_p.state <> 'held' THEN
        RETURN 'illegal_state';
    END IF;
    PERFORM void_wallet_hold(v_p.hold_id);
    UPDATE investment_positions
       SET state = 'cancelled', cancelled_at = now()
     WHERE position_id = p_position;
    INSERT INTO investment_log (position_id, actor, from_state,
                                to_state)
    VALUES (p_position, v_user, 'held', 'cancelled');
    RETURN 'cancelled';
END $$;

-- Moderation reverses a PAID position deterministically: the paired
-- entries move the exact payout back member -> product wallet (the
-- audit-recovery path). A paid position only ever pays value the
-- product wallet covered at maturity; the reversal posts against the
-- member's current balance and raises, loud and named, when the member
-- no longer covers the payout. A held position is the investor's to
-- cancel, never moderation's to reverse.
-- Outcomes: 'reversed' | 'forbidden' | 'unknown_position'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION reverse_investment(p_position uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    investment_positions%ROWTYPE;
    v_product_wallet  uuid;
    v_investor_wallet uuid;
    v_balance bigint;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_p FROM investment_positions pos
     WHERE pos.position_id = p_position FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_position';
    END IF;
    IF v_p.state <> 'paid' THEN
        RETURN 'illegal_state';
    END IF;
    SELECT pr.wallet_id INTO v_product_wallet
      FROM investment_products pr
     WHERE pr.product_id = v_p.product_id;
    SELECT w.wallet_id INTO v_investor_wallet FROM wallets w
     WHERE w.owner = v_p.investor AND w.kind = 'user'
       AND w.status = 'active';
    IF v_investor_wallet IS NULL THEN
        RAISE EXCEPTION 'investor wallet unavailable (AMD-INV-05)';
    END IF;
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_investor_wallet;
    IF v_balance < v_p.payout_minor THEN
        RAISE EXCEPTION 'reversal exceeds the investor balance (AMD-INV-05)';
    END IF;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_investor_wallet, 'transfer_out', v_p.payout_minor,
            v_balance - v_p.payout_minor);
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_product_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_product_wallet, 'transfer_in', v_p.payout_minor,
            v_balance + v_p.payout_minor);
    UPDATE investment_positions
       SET state = 'reversed', reversed_at = now()
     WHERE position_id = p_position;
    INSERT INTO investment_log (position_id, actor, from_state,
                                to_state)
    VALUES (p_position, v_user, 'paid', 'reversed');
    RETURN 'reversed';
END $$;

-- ------------------------------------------------------------ AMD-INV-06 --

-- The investments surface joins the export. Position rows are
-- financial records — they survive account deletion tied to the
-- tombstone, exactly like transfers, orders, swaps, bookings, savings,
-- estate dues, loans, policies, tickets, jobs and bills
-- (AMD-PAY-09/14). There is no free text anywhere on a position — the
-- export carries the product reference and the money facts only.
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

-- The investment queues join reconciliation — the AMD-ESC-02
-- visibility discipline applied to investments: the held queue, its
-- age and its 24-hour stuck count, plus the matured-but-unpaid
-- positions a top-up will release.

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
    );
END $$;
-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers
-- above; the _inv_* internals are deliberately NOT granted.
GRANT SELECT ON investment_products, investment_positions,
    investment_log TO presence_app;
GRANT EXECUTE ON FUNCTION subscribe_investment(text, bigint) TO presence_app;
GRANT EXECUTE ON FUNCTION cancel_investment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION settle_investments() TO presence_app;
GRANT EXECUTE ON FUNCTION reverse_investment(uuid) TO presence_app;

COMMIT;
