-- 0048_utilities.sql — SRS Addendum 001, AMD-BIL-01..06 (batch 78)
--
-- The utilities vertical: bills from the wallet. A verified member
-- picks a biller from the platform's governed directory — power,
-- water, data or TV — enters the biller's account reference (a meter,
-- customer account, phone or smartcard number, machine-checked against
-- the biller's own format), and pays from the wallet. The amount moves
-- into an AMD-PAY-12 hold at payment time; the settlement sweep
-- confirms the bill with a receipt reference (and a prepaid token for
-- power) and moves the value from the member's wallet to the biller's
-- settlement wallet inside the AMD-PAY-15 settlement gate. A biller
-- that goes inactive, an account reference the biller rejects and a
-- payment the sweep cannot confirm inside 24 hours all fail with a
-- full refund; the payer can cancel while the payment is still
-- pending; platform moderation can reverse a settled payment
-- deterministically. Value moves exclusively through the hold and the
-- AMD-PAY-11 ledger — no new value machinery.
--
-- AMD-BIL-01  the biller directory: billers pins the platform-managed
--             catalogue — slug, label, category (power, water, data,
--             tv), the account reference's display label and its
--             machine-checked format, per-biller amount bounds, and
--             the biller's own settlement wallet (kind 'biller',
--             owner NULL — invisible to every application-scoped read,
--             exactly like the AMD-PAY-13 fee wallet). Billers are
--             never deleted — a biller goes inactive — and every term
--             but the active flag is immutable. The catalogue row
--             marks utilities requires_kyc (NOT requires_adult); the
--             pay definer re-proves the standing at use.
-- AMD-BIL-02  the payment: bill_payments pins the payer, the biller,
--             the bounded account reference (1..40 chars, matched
--             against the biller's format at pay time and re-checked
--             at settle time), the amount (inside the biller's bounds,
--             never above 10,000,000 minor NGN) and the hold with a
--             unique back-reference. There is NO free text — no memo,
--             no narration — and the account reference never touches
--             matching, discovery or the interest graph. The state
--             machine is pending -> settled|failed|cancelled and
--             settled -> reversed, DB-enforced, stamps required.
-- AMD-BIL-03  the settlement sweep: settle_bill_payments refuses to
--             run without the settlement gate (housekeeping is
--             operator-gated everywhere) and walks every pending
--             payment deterministically — a payment the biller can no
--             longer take (biller inactive, account reference rejected
--             on the settle-time re-check) or one that waited 24 hours
--             fails with a full refund; everything else settles: the
--             hold voids, the paired AMD-PAY-11 entries move the value
--             member -> biller wallet, and the receipt lands — a
--             receipt reference for every biller, plus a deterministic
--             20-digit prepaid token for power. The ungranted internal
--             _bill_settle_held does the paying.
-- AMD-BIL-04  cancellation: the payer cancels a pending payment — the
--             hold voids, nothing ever moved. Settlement-gated: a
--             cancellation releases a reservation on the rail.
-- AMD-BIL-05  reversal: platform moderation reverses a settled
--             payment deterministically — the paired entries move the
--             exact amount back biller wallet -> member. A settled
--             payment only ever sits over value the biller wallet
--             holds, so a reversal is always resolvable; a pending
--             payment is the payer's to cancel, never moderation's to
--             reverse.
-- AMD-BIL-06  the clock and the record: a pending payment the sweep
--             cannot confirm inside 24 hours fails 'settlement_timeout'
--             with a full refund. bill_log is append-only; billers are
--             readable while active (moderation sees all), payments
--             and log are payer-or-moderator; the DSAR export gains
--             the 'utilities' key and reconciliation gains
--             pendingBillPayments, oldestPendingBillSeconds and
--             stuckBillPayments.
--
-- v1 scope notes: bill payment is member -> biller — the biller is a
-- platform settlement account, not a member, so there is no pairwise
-- block surface and no member dispute (a pending payment is the
-- payer's to cancel; a settled payment is moderation's to reverse —
-- the support path). The external provider rails (Vend/live
-- fulfilment) are the upgrade path — the sweep models provider
-- confirmation inside the platform until then, exactly like the
-- reference engines stand in for the real OpenKYC stack. There is no
-- platform fee on bills in v1 (the convenience fee is the upgrade
-- path), no saved beneficiaries (every payment is keyed fresh), no
-- scheduled or recurring payments, no biller-onboarding self-serve
-- (the directory is platform-managed; biller onboarding rides the
-- AMD-ONB stakeholder pipeline as the upgrade path), and no airtime
-- resale between members.

BEGIN;

-- ------------------------------------------------------------ AMD-BIL-01 --

-- Biller settlement accounts ride the wallet rail as a third kind.
-- owner NULL keeps them invisible to every application-scoped read
-- (the AMD-PAY-13 fee-wallet discipline); the platform fee wallet's
-- partial unique index is untouched.
ALTER TABLE wallets DROP CONSTRAINT wallets_kind_check;
ALTER TABLE wallets ADD CONSTRAINT wallets_kind_check
    CHECK (kind IN ('user', 'platform', 'biller'));

CREATE TABLE billers (
    biller_id       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    slug            text NOT NULL UNIQUE
                    CHECK (slug ~ '^[a-z0-9-]{2,40}$'),
    label           text NOT NULL
                    CHECK (char_length(label) BETWEEN 1 AND 60),
    category        text NOT NULL
                    CHECK (category IN ('power', 'water', 'data',
                                        'tv')),
    account_label   text NOT NULL
                    CHECK (char_length(account_label) BETWEEN 1 AND 40),
    account_pattern text NOT NULL
                    CHECK (char_length(account_pattern) BETWEEN 1
                           AND 120),
    min_minor       bigint NOT NULL CHECK (min_minor >= 1),
    max_minor       bigint NOT NULL
                    CHECK (max_minor <= 10000000),
    active          boolean NOT NULL DEFAULT true,
    wallet_id       uuid NOT NULL UNIQUE REFERENCES wallets (wallet_id),
    created_at      timestamptz NOT NULL DEFAULT now(),
    CHECK (max_minor >= min_minor)
);
CREATE INDEX billers_category_idx ON billers (category) WHERE active;

-- ------------------------------------------------------------ AMD-BIL-02 --

CREATE TABLE bill_payments (
    payment_id     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    payer          uuid NOT NULL REFERENCES users (user_id),
    biller_id      uuid NOT NULL REFERENCES billers (biller_id),
    account_ref    text NOT NULL
                   CHECK (char_length(account_ref) BETWEEN 1 AND 40),
    amount_minor   bigint NOT NULL
                   CHECK (amount_minor BETWEEN 1 AND 10000000),
    currency       text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state          text NOT NULL DEFAULT 'pending'
                   CHECK (state IN ('pending', 'settled', 'failed',
                                    'cancelled', 'reversed')),
    hold_id        uuid UNIQUE REFERENCES wallet_holds (hold_id),
    receipt_ref    text,
    receipt_token  text,
    failure_reason text
                   CHECK (failure_reason IN ('biller_inactive',
                                             'account_ref_rejected',
                                             'settlement_timeout')),
    created_at     timestamptz NOT NULL DEFAULT now(),
    settled_at     timestamptz,
    failed_at      timestamptz,
    cancelled_at   timestamptz,
    reversed_at    timestamptz
);
CREATE INDEX bill_payments_state_idx ON bill_payments (state)
    WHERE state = 'pending';
CREATE INDEX bill_payments_payer_idx ON bill_payments (payer);
CREATE INDEX bill_payments_biller_idx ON bill_payments (biller_id);

CREATE TABLE bill_log (
    entry_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    payment_id uuid NOT NULL REFERENCES bill_payments (payment_id),
    actor      uuid REFERENCES users (user_id),
    from_state text,
    to_state   text NOT NULL,
    at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX bill_log_payment_idx ON bill_log (payment_id);

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION billers_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'billers is append-only — deactivate instead (AMD-BIL-01)';
    END IF;
    IF NEW.slug <> OLD.slug
       OR NEW.label <> OLD.label
       OR NEW.category <> OLD.category
       OR NEW.account_label <> OLD.account_label
       OR NEW.account_pattern <> OLD.account_pattern
       OR NEW.min_minor <> OLD.min_minor
       OR NEW.max_minor <> OLD.max_minor
       OR NEW.wallet_id <> OLD.wallet_id
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'biller terms are immutable (AMD-BIL-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER billers_guard
    BEFORE UPDATE OR DELETE ON billers
    FOR EACH ROW EXECUTE FUNCTION billers_guard();

CREATE OR REPLACE FUNCTION bill_payments_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'bill_payments is append-only (AMD-BIL-02)';
    END IF;
    IF NEW.payer <> OLD.payer
       OR NEW.biller_id <> OLD.biller_id
       OR NEW.account_ref <> OLD.account_ref
       OR NEW.amount_minor <> OLD.amount_minor
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at
       OR NEW.hold_id IS DISTINCT FROM OLD.hold_id THEN
        RAISE EXCEPTION 'bill payment terms are immutable (AMD-BIL-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp and no receipt.
        IF NEW.settled_at IS DISTINCT FROM OLD.settled_at
           OR NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.receipt_token IS DISTINCT FROM OLD.receipt_token
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason THEN
            RAISE EXCEPTION 'same-state bill payment update moves no stamps (AMD-BIL-02)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'pending'
             AND NEW.state IN ('settled', 'failed', 'cancelled'))
            OR (OLD.state = 'settled' AND NEW.state = 'reversed')) THEN
        RAISE EXCEPTION 'illegal bill payment transition % -> % (AMD-BIL-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'settled' THEN
        -- The receipt lands with the settlement.
        IF NEW.settled_at IS NULL OR NEW.receipt_ref IS NULL THEN
            RAISE EXCEPTION 'settled payment requires settled_at and receipt_ref (AMD-BIL-03)';
        END IF;
        IF NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at THEN
            RAISE EXCEPTION 'a settlement moves no other stamps (AMD-BIL-03)';
        END IF;
    ELSIF NEW.state = 'failed' THEN
        -- The failure reason lands with the failure; no receipt moves.
        IF NEW.failed_at IS NULL OR NEW.failure_reason IS NULL THEN
            RAISE EXCEPTION 'failed payment requires failed_at and failure_reason (AMD-BIL-06)';
        END IF;
        IF NEW.settled_at IS DISTINCT FROM OLD.settled_at
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.receipt_token IS DISTINCT FROM OLD.receipt_token
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at THEN
            RAISE EXCEPTION 'a failure moves no other stamps (AMD-BIL-06)';
        END IF;
    ELSIF NEW.state = 'cancelled' THEN
        IF NEW.cancelled_at IS NULL THEN
            RAISE EXCEPTION 'cancelled payment requires cancelled_at (AMD-BIL-04)';
        END IF;
        IF NEW.settled_at IS DISTINCT FROM OLD.settled_at
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.receipt_token IS DISTINCT FROM OLD.receipt_token
           OR NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason
           OR NEW.reversed_at IS DISTINCT FROM OLD.reversed_at THEN
            RAISE EXCEPTION 'a cancellation moves no other stamps (AMD-BIL-04)';
        END IF;
    ELSE
        -- reversed: only the reversal stamp moves.
        IF NEW.reversed_at IS NULL THEN
            RAISE EXCEPTION 'reversed payment requires reversed_at (AMD-BIL-05)';
        END IF;
        IF NEW.settled_at IS DISTINCT FROM OLD.settled_at
           OR NEW.receipt_ref IS DISTINCT FROM OLD.receipt_ref
           OR NEW.receipt_token IS DISTINCT FROM OLD.receipt_token
           OR NEW.failed_at IS DISTINCT FROM OLD.failed_at
           OR NEW.failure_reason IS DISTINCT FROM OLD.failure_reason
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at THEN
            RAISE EXCEPTION 'a reversal moves no other stamps (AMD-BIL-05)';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER bill_payments_guard
    BEFORE UPDATE OR DELETE ON bill_payments
    FOR EACH ROW EXECUTE FUNCTION bill_payments_guard();

CREATE OR REPLACE FUNCTION bill_log_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'bill_log is append-only (AMD-BIL-06)';
END $$;
CREATE TRIGGER bill_log_guard
    BEFORE UPDATE OR DELETE ON bill_log
    FOR EACH ROW EXECUTE FUNCTION bill_log_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE billers ENABLE ROW LEVEL SECURITY;
ALTER TABLE bill_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE bill_log ENABLE ROW LEVEL SECURITY;

-- Active billers are discoverable (a member must browse the directory
-- before paying); moderation sees all. Payments and the log are
-- payer-or-moderator. No write policies — every write flows through
-- the definers.
CREATE POLICY billers_read ON billers
    FOR SELECT USING (active OR app_moderator());
CREATE POLICY bill_payments_read ON bill_payments
    FOR SELECT USING (payer = app_user() OR app_moderator());
CREATE POLICY bill_log_read ON bill_log
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM bill_payments p
         WHERE p.payment_id = bill_log.payment_id
           AND p.payer = app_user()));

-- ------------------------------------------------- the seeded directory --
-- Six starter billers with fixed wallet and biller ids — pinned so the
-- rail, the tests and the ops runbooks name the same accounts (the
-- AMD-PAY-13 fee-wallet discipline).

INSERT INTO wallets (wallet_id, owner, kind, currency) VALUES
    ('00000000-0000-0000-0000-00000000b101', NULL, 'biller', 'NGN'),
    ('00000000-0000-0000-0000-00000000b102', NULL, 'biller', 'NGN'),
    ('00000000-0000-0000-0000-00000000b103', NULL, 'biller', 'NGN'),
    ('00000000-0000-0000-0000-00000000b104', NULL, 'biller', 'NGN'),
    ('00000000-0000-0000-0000-00000000b105', NULL, 'biller', 'NGN'),
    ('00000000-0000-0000-0000-00000000b106', NULL, 'biller', 'NGN');

INSERT INTO billers
    (biller_id, slug, label, category, account_label, account_pattern,
     min_minor, max_minor, wallet_id)
VALUES
    ('00000000-0000-0000-0000-00000000b111', 'eko-power',
     'Eko Power Prepaid', 'power', 'Meter number', '^[0-9]{11,13}$',
     50000, 10000000,
     '00000000-0000-0000-0000-00000000b101'),
    ('00000000-0000-0000-0000-00000000b112', 'ibadan-power',
     'Ibadan Power Prepaid', 'power', 'Meter number', '^[0-9]{11,13}$',
     50000, 10000000,
     '00000000-0000-0000-0000-00000000b102'),
    ('00000000-0000-0000-0000-00000000b113', 'lagos-water',
     'Lagos Water', 'water', 'Customer account', '^[0-9]{8,10}$',
     100000, 5000000,
     '00000000-0000-0000-0000-00000000b103'),
    ('00000000-0000-0000-0000-00000000b114', 'nairatel-data',
     'NairaTel Data', 'data', 'Phone number', '^0[789][01][0-9]{8}$',
     5000, 1000000,
     '00000000-0000-0000-0000-00000000b104'),
    ('00000000-0000-0000-0000-00000000b115', 'cellicom-data',
     'CelliCom Data', 'data', 'Phone number', '^0[789][01][0-9]{8}$',
     5000, 1000000,
     '00000000-0000-0000-0000-00000000b105'),
    ('00000000-0000-0000-0000-00000000b116', 'starview-tv',
     'StarView TV', 'tv', 'Smartcard number', '^[0-9]{10}$',
     150000, 5000000,
     '00000000-0000-0000-0000-00000000b106');

-- ------------------------------------------------------------ AMD-BIL-02 --

-- Pay a bill: the amount moves into an AMD-PAY-12 hold on the PAYER's
-- own wallet in one definer. The account reference is machine-checked
-- against the biller's format; the amount must sit inside the biller's
-- bounds. Paying moves a reservation on the rail, so it is
-- settlement-gated and re-proves the payer's KYC (the catalogue marks
-- utilities requires_kyc, not requires_adult — an all-ages surface).
-- Outcome 'pending' carries the payment id; other outcomes:
-- 'forbidden' | 'kyc_required' | 'unknown_biller' | 'biller_inactive'
-- | 'invalid_account_ref' | 'invalid_amount' | 'wallet_unavailable'
-- | the place_wallet_hold outcomes.
CREATE OR REPLACE FUNCTION pay_bill(
    p_biller text, p_account_ref text, p_amount_minor bigint)
RETURNS TABLE(outcome text, payment_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_kyc  boolean;
    v_b    billers%ROWTYPE;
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
    SELECT u.kyc_state = 'verified' INTO v_kyc
      FROM users u WHERE u.user_id = v_user;
    IF v_kyc IS NOT TRUE THEN
        RETURN QUERY SELECT 'kyc_required', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_b FROM billers b WHERE b.slug = p_biller;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_biller', NULL::uuid;
        RETURN;
    END IF;
    IF NOT v_b.active THEN
        RETURN QUERY SELECT 'biller_inactive', NULL::uuid;
        RETURN;
    END IF;
    IF p_account_ref IS NULL
       OR btrim(p_account_ref) !~ v_b.account_pattern THEN
        RETURN QUERY SELECT 'invalid_account_ref', NULL::uuid;
        RETURN;
    END IF;
    IF p_amount_minor IS NULL
       OR p_amount_minor < v_b.min_minor
       OR p_amount_minor > v_b.max_minor THEN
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
    INSERT INTO bill_payments (payer, biller_id, account_ref,
                               amount_minor, hold_id)
    VALUES (v_user, v_b.biller_id, btrim(p_account_ref),
            p_amount_minor, v_hold)
    RETURNING bill_payments.payment_id INTO v_id;
    INSERT INTO bill_log (payment_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'pending');
    RETURN QUERY SELECT 'pending', v_id;
END $$;

-- ------------------------------------------------------------ AMD-BIL-03 --

-- Internal: void a hold and move its amount from the payer's wallet to
-- the biller's settlement wallet with fresh ledger sums (the AMD-JOB-04
-- transfer discipline). Runs inside settle_bill_payments; NOT granted
-- to presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _bill_settle_held(
    p_hold uuid, p_payer uuid, p_biller_wallet uuid, p_amount bigint)
RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_payer_wallet uuid;
    v_balance      bigint;
BEGIN
    PERFORM void_wallet_hold(p_hold);
    SELECT w.wallet_id INTO v_payer_wallet FROM wallets w
     WHERE w.owner = p_payer AND w.kind = 'user' AND w.status = 'active';
    IF v_payer_wallet IS NULL THEN
        RAISE EXCEPTION 'payer wallet unavailable (AMD-BIL-03)';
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
     WHERE e.wallet_id = p_biller_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (p_biller_wallet, 'transfer_in', p_amount,
            v_balance + p_amount);
END $$;

-- The settlement sweep: every pending payment confirms or fails,
-- deterministically, in created-at order — a payment whose biller went
-- inactive or whose account reference the biller now rejects fails
-- with a full refund, as does one that waited 24 hours; everything
-- else settles member -> biller with its receipt (plus a deterministic
-- 20-digit prepaid token for power). The sweep refuses to run without
-- the settlement gate: housekeeping is operator-gated everywhere.
-- Returns the number of payments moved.
CREATE OR REPLACE FUNCTION settle_bill_payments()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    p record;
    n integer := 0;
    v_reason text;
    v_receipt text;
    v_token text;
    v_hash bytea;
    g integer;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-BIL-03)';
    END IF;
    FOR p IN
        SELECT pay.payment_id, pay.payer, pay.account_ref,
               pay.amount_minor, pay.hold_id, pay.created_at,
               b.active AS biller_active, b.account_pattern,
               b.category, b.wallet_id AS biller_wallet
          FROM bill_payments pay
          JOIN billers b ON b.biller_id = pay.biller_id
         WHERE pay.state = 'pending'
         ORDER BY pay.created_at
         FOR UPDATE OF pay
    LOOP
        IF p.created_at < now() - interval '24 hours' THEN
            v_reason := 'settlement_timeout';
        ELSIF NOT p.biller_active THEN
            v_reason := 'biller_inactive';
        ELSIF p.account_ref !~ p.account_pattern THEN
            v_reason := 'account_ref_rejected';
        ELSE
            v_reason := NULL;
        END IF;
        IF v_reason IS NOT NULL THEN
            PERFORM void_wallet_hold(p.hold_id);
            UPDATE bill_payments
               SET state = 'failed', failed_at = now(),
                   failure_reason = v_reason
             WHERE payment_id = p.payment_id;
            INSERT INTO bill_log (payment_id, actor, from_state,
                                  to_state)
            VALUES (p.payment_id, NULL, 'pending', 'failed');
        ELSE
            v_receipt := 'BIL-' || upper(substr(md5(p.payment_id::text),
                                                1, 12));
            v_token := NULL;
            IF p.category = 'power' THEN
                -- The prepaid token: deterministic 20 digits in five
                -- groups of four, derived from the payment id.
                v_hash := decode(md5(p.payment_id::text), 'hex');
                v_token := '';
                FOR g IN 0..4 LOOP
                    v_token := v_token
                        || CASE WHEN g > 0 THEN ' ' ELSE '' END
                        || to_char((get_byte(v_hash, g * 2) * 256
                                    + get_byte(v_hash, g * 2 + 1))
                                   % 10000, 'fm0000');
                END LOOP;
            END IF;
            PERFORM _bill_settle_held(p.hold_id, p.payer,
                                      p.biller_wallet, p.amount_minor);
            UPDATE bill_payments
               SET state = 'settled', settled_at = now(),
                   receipt_ref = v_receipt, receipt_token = v_token
             WHERE payment_id = p.payment_id;
            INSERT INTO bill_log (payment_id, actor, from_state,
                                  to_state)
            VALUES (p.payment_id, NULL, 'pending', 'settled');
        END IF;
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- ------------------------------------------------------------ AMD-BIL-04 --

-- Cancel a pending payment: the hold voids — nothing ever moved.
-- Cancelling releases a reservation on the rail, so it is
-- settlement-gated. Only the payer, only while pending.
-- Outcomes: 'cancelled' | 'forbidden' | 'unknown_payment'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION cancel_bill_payment(p_payment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    bill_payments%ROWTYPE;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_p FROM bill_payments pay
     WHERE pay.payment_id = p_payment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_payment';
    END IF;
    IF v_p.payer <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_p.state <> 'pending' THEN
        RETURN 'illegal_state';
    END IF;
    PERFORM void_wallet_hold(v_p.hold_id);
    UPDATE bill_payments
       SET state = 'cancelled', cancelled_at = now()
     WHERE payment_id = p_payment;
    INSERT INTO bill_log (payment_id, actor, from_state, to_state)
    VALUES (p_payment, v_user, 'pending', 'cancelled');
    RETURN 'cancelled';
END $$;

-- ------------------------------------------------------------ AMD-BIL-05 --

-- Moderation reverses a settled payment deterministically: the paired
-- entries move the exact amount back biller wallet -> member. A
-- settled payment only ever sits over value the biller wallet holds
-- (biller wallets never pay out in v1), so a reversal is always
-- resolvable; a pending payment is the payer's to cancel, never
-- moderation's to reverse.
-- Outcomes: 'reversed' | 'forbidden' | 'unknown_payment'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION reverse_bill_payment(p_payment uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_p    bill_payments%ROWTYPE;
    v_biller_wallet uuid;
    v_payer_wallet  uuid;
    v_balance bigint;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_p FROM bill_payments pay
     WHERE pay.payment_id = p_payment FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_payment';
    END IF;
    IF v_p.state <> 'settled' THEN
        RETURN 'illegal_state';
    END IF;
    SELECT b.wallet_id INTO v_biller_wallet FROM billers b
     WHERE b.biller_id = v_p.biller_id;
    SELECT w.wallet_id INTO v_payer_wallet FROM wallets w
     WHERE w.owner = v_p.payer AND w.kind = 'user'
       AND w.status = 'active';
    IF v_payer_wallet IS NULL THEN
        RAISE EXCEPTION 'payer wallet unavailable (AMD-BIL-05)';
    END IF;
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_biller_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_biller_wallet, 'transfer_out', v_p.amount_minor,
            v_balance - v_p.amount_minor);
    SELECT COALESCE(sum(CASE WHEN e.kind IN ('fund', 'transfer_in',
                                             'fee_revenue')
                             THEN e.amount_minor ELSE -e.amount_minor END), 0)
      INTO v_balance FROM wallet_entries e
     WHERE e.wallet_id = v_payer_wallet;
    INSERT INTO wallet_entries (wallet_id, kind, amount_minor,
                                balance_after)
    VALUES (v_payer_wallet, 'transfer_in', v_p.amount_minor,
            v_balance + v_p.amount_minor);
    UPDATE bill_payments
       SET state = 'reversed', reversed_at = now()
     WHERE payment_id = p_payment;
    INSERT INTO bill_log (payment_id, actor, from_state, to_state)
    VALUES (p_payment, v_user, 'settled', 'reversed');
    RETURN 'reversed';
END $$;

-- ------------------------------------------------------------ AMD-BIL-06 --

-- The utilities surface joins the export. Payment rows are financial
-- records — they survive account deletion tied to the tombstone,
-- exactly like transfers, orders, swaps, bookings, savings, estate
-- dues, loans, policies, tickets and jobs (AMD-PAY-09/14). The account
-- reference rides the export: it is the member's own receipt, exactly
-- like the WhatsApp phone number (AMD-WA-05) — and it never touches
-- matching, discovery or the interest graph.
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

-- The bill queues join reconciliation — the AMD-ESC-02 visibility
-- discipline applied to utilities.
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
    );
END $$;

-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON billers, bill_payments, bill_log
    TO presence_app;
GRANT EXECUTE ON FUNCTION pay_bill(text, text, bigint) TO presence_app;
GRANT EXECUTE ON FUNCTION cancel_bill_payment(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION settle_bill_payments() TO presence_app;
GRANT EXECUTE ON FUNCTION reverse_bill_payment(uuid) TO presence_app;

COMMIT;
