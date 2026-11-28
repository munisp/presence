-- 0042_savings.sql — SRS Addendum 001, AMD-SAV-01..06 (batch 72)
--
-- The savings vertical: rotating savings circles (ajo/esusu) — a fixed
-- roster contributes the same amount every round, and each round the whole
-- pot pays out to one member in slot order until every member has received
-- exactly once. Value moves exclusively through the AMD-PAY-12 hold and
-- the AMD-PAY-11 ledger inside the AMD-PAY-15 settlement gate — no new
-- value machinery.
--
-- AMD-SAV-01  the roster: savings_circles pins the creator, the per-round
--             contribution (1..5,000,000 minor NGN, mirroring the
--             AMD-PAY-05 cap), the cadence (weekly|monthly), the capacity
--             (2..24 slots) and the state machine
--             open|active|completed|cancelled|disputed — terms immutable,
--             transitions DB-enforced. savings_memberships pins each
--             member's payout slot (join order, creator takes slot 1) —
--             memberships are append-only; the only state move is
--             active -> defaulted on a moderated release. savings_events
--             is append-only.
-- AMD-SAV-02  the money: contribute_savings_round places a wallet hold
--             for the caller's round contribution (one per member per
--             round, UNIQUE(circle_id, round_no, member)); the hold IS
--             the commitment, exactly like the escrow hold. Contributions
--             are append-only with held -> settled|refunded transitions
--             and immutable terms.
-- AMD-SAV-03  the rotation: settle_savings_round is callable by any
--             active member once EVERY active member holds a contribution
--             for the current round — the pot (contribution x slot count)
--             pays to the slot holder of the round, deterministically, no
--             discretion. The last round completes the circle; otherwise
--             the round advances and the cadence window re-opens.
-- AMD-SAV-04  disputes: any member may dispute an active circle at any
--             time — no settlement gate, a dispute is always available.
--             Moderation resolves deterministically: 'refund' voids the
--             pending round's held contributions back to their members
--             and cancels the circle; 'release' pays out whatever arrived
--             for the pending round to its slot holder, marks the members
--             who did not contribute 'defaulted', and resumes the
--             rotation (or completes the circle on the last round).
-- AMD-SAV-05  lifecycle clocks: an open circle nobody joined beyond the
--             roster auto-cancels at 168 h (no value is ever held before
--             start); an active circle whose round stays unsettled beyond
--             its cadence window (weekly 7 days, monthly 31 days)
--             escalates to disputed so a stalled rotation is seen, never
--             silently stuck (the AMD-ESC-02 visibility discipline). The
--             expirer refuses to run without the settlement gate.
-- AMD-SAV-06  record-keeping: the savings surface joins the DSAR export
--             ('savings' key — circles with role/slot and the member's
--             contributions, financial records that survive account
--             deletion tied to the tombstone, AMD-PAY-09/14 discipline)
--             and wallet_reconciliation gains openSavingsDisputes,
--             oldestSavingsDisputeSeconds and stuckSavingsRounds.
--
-- v1 scope note: there is deliberately no leave definer and no creator
-- cancel definer. A circle nobody wants never starts — the 168 h clock
-- cancels it — and anything that goes wrong mid-rotation is a dispute,
-- which moderation resolves. Fewer surfaces, no ambiguous states.

BEGIN;

-- ------------------------------------------------------------ AMD-SAV-01 --

CREATE TABLE savings_circles (
    circle_id      uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    creator        uuid NOT NULL REFERENCES users (user_id),
    contribution_minor bigint NOT NULL
                   CHECK (contribution_minor > 0
                          AND contribution_minor <= 5000000),
    currency       text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    cadence        text NOT NULL CHECK (cadence IN ('weekly', 'monthly')),
    capacity       smallint NOT NULL CHECK (capacity BETWEEN 2 AND 24),
    member_count   smallint NOT NULL DEFAULT 1 CHECK (member_count >= 1),
    current_round  smallint CHECK (current_round >= 1),
    round_opened_at timestamptz,
    state          text NOT NULL DEFAULT 'open'
                   CHECK (state IN ('open', 'active', 'completed',
                                    'cancelled', 'disputed')),
    created_at     timestamptz NOT NULL DEFAULT now(),
    started_at     timestamptz,
    completed_at   timestamptz,
    cancelled_at   timestamptz,
    disputed_at    timestamptz
);
CREATE INDEX savings_circles_state_idx ON savings_circles (state)
    WHERE state IN ('open', 'active', 'disputed');

CREATE TABLE savings_memberships (
    circle_id  uuid NOT NULL REFERENCES savings_circles (circle_id),
    member     uuid NOT NULL REFERENCES users (user_id),
    slot       smallint NOT NULL CHECK (slot BETWEEN 1 AND 24),
    state      text NOT NULL DEFAULT 'active'
               CHECK (state IN ('active', 'defaulted')),
    joined_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (circle_id, member),
    UNIQUE (circle_id, slot)
);
CREATE INDEX savings_memberships_member_idx ON savings_memberships (member);

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION savings_circles_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'savings_circles is append-only (AMD-SAV-01)';
    END IF;
    IF NEW.creator <> OLD.creator
       OR NEW.contribution_minor <> OLD.contribution_minor
       OR NEW.currency <> OLD.currency
       OR NEW.cadence <> OLD.cadence
       OR NEW.capacity <> OLD.capacity
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'circle terms are immutable (AMD-SAV-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp; only the roster (while open)
        -- or the round pointer (while active) may move.
        IF NEW.started_at IS DISTINCT FROM OLD.started_at
           OR NEW.completed_at IS DISTINCT FROM OLD.completed_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at
           OR NEW.disputed_at IS DISTINCT FROM OLD.disputed_at THEN
            RAISE EXCEPTION 'illegal savings circle update (AMD-SAV-01)';
        END IF;
        IF OLD.state = 'open' THEN
            IF NEW.current_round IS DISTINCT FROM OLD.current_round
               OR NEW.round_opened_at IS DISTINCT FROM OLD.round_opened_at
               OR NEW.member_count < OLD.member_count
               OR NEW.member_count > OLD.capacity THEN
                RAISE EXCEPTION 'illegal savings circle update (AMD-SAV-01)';
            END IF;
        ELSIF OLD.state = 'active' THEN
            IF NEW.member_count <> OLD.member_count
               OR NEW.current_round IS NULL
               OR NEW.current_round < OLD.current_round
               OR NEW.current_round > OLD.member_count THEN
                RAISE EXCEPTION 'illegal savings circle update (AMD-SAV-01)';
            END IF;
        ELSE
            -- Terminal states never update in place.
            RAISE EXCEPTION 'illegal savings circle update (AMD-SAV-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.state = 'open'
             AND NEW.state IN ('active', 'cancelled'))
         OR (OLD.state = 'active'
             AND NEW.state IN ('completed', 'disputed'))
         OR (OLD.state = 'disputed'
             AND NEW.state IN ('active', 'cancelled', 'completed'))) THEN
        RAISE EXCEPTION 'illegal savings circle transition % -> % (AMD-SAV-01)',
            OLD.state, NEW.state;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER savings_circles_guard
    BEFORE UPDATE OR DELETE ON savings_circles
    FOR EACH ROW EXECUTE FUNCTION savings_circles_guard();

CREATE OR REPLACE FUNCTION savings_memberships_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'savings_memberships is append-only (AMD-SAV-01)';
    END IF;
    IF NEW.circle_id <> OLD.circle_id OR NEW.member <> OLD.member
       OR NEW.slot <> OLD.slot OR NEW.joined_at <> OLD.joined_at THEN
        RAISE EXCEPTION 'membership terms are immutable (AMD-SAV-01)';
    END IF;
    IF NOT (OLD.state = 'active' AND NEW.state = 'defaulted') THEN
        RAISE EXCEPTION 'illegal membership transition % -> % (AMD-SAV-01)',
            OLD.state, NEW.state;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER savings_memberships_guard
    BEFORE UPDATE OR DELETE ON savings_memberships
    FOR EACH ROW EXECUTE FUNCTION savings_memberships_guard();

-- ------------------------------------------------------------ AMD-SAV-02 --

CREATE TABLE savings_contributions (
    contribution_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    circle_id   uuid NOT NULL REFERENCES savings_circles (circle_id),
    round_no    smallint NOT NULL CHECK (round_no >= 1),
    member      uuid NOT NULL REFERENCES users (user_id),
    amount_minor bigint NOT NULL
                CHECK (amount_minor > 0 AND amount_minor <= 5000000),
    hold_id     uuid NOT NULL UNIQUE REFERENCES wallet_holds (hold_id),
    state       text NOT NULL DEFAULT 'held'
                CHECK (state IN ('held', 'settled', 'refunded')),
    created_at  timestamptz NOT NULL DEFAULT now(),
    settled_at  timestamptz,
    UNIQUE (circle_id, round_no, member)
);
CREATE INDEX savings_contributions_circle_idx
    ON savings_contributions (circle_id, round_no);

CREATE OR REPLACE FUNCTION savings_contributions_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'savings_contributions is append-only (AMD-SAV-02)';
    END IF;
    IF NEW.circle_id <> OLD.circle_id OR NEW.round_no <> OLD.round_no
       OR NEW.member <> OLD.member OR NEW.amount_minor <> OLD.amount_minor
       OR NEW.hold_id <> OLD.hold_id
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'contribution terms are immutable (AMD-SAV-02)';
    END IF;
    IF NOT (OLD.state = 'held' AND NEW.state IN ('settled', 'refunded')) THEN
        RAISE EXCEPTION 'illegal contribution transition % -> % (AMD-SAV-02)',
            OLD.state, NEW.state;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER savings_contributions_guard
    BEFORE UPDATE OR DELETE ON savings_contributions
    FOR EACH ROW EXECUTE FUNCTION savings_contributions_guard();

CREATE TABLE savings_events (
    event_id   bigserial PRIMARY KEY,
    circle_id  uuid NOT NULL REFERENCES savings_circles (circle_id),
    actor      uuid,
    from_state text,
    to_state   text NOT NULL,
    at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX savings_events_circle_idx ON savings_events (circle_id, at);

CREATE OR REPLACE FUNCTION savings_events_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'savings_events is append-only (AMD-SAV-06)';
END $$;
CREATE TRIGGER savings_events_guard
    BEFORE UPDATE OR DELETE ON savings_events
    FOR EACH ROW EXECUTE FUNCTION savings_events_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE savings_circles ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings_memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings_contributions ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings_events ENABLE ROW LEVEL SECURITY;

-- Open circles are discoverable (a member must be able to preview the
-- roster terms before joining); active circles are member-only; moderation
-- reads all. No write policies — every write flows through the definers.
CREATE POLICY savings_circles_read ON savings_circles
    FOR SELECT USING (state = 'open' OR app_moderator() OR EXISTS (
        SELECT 1 FROM savings_memberships m
         WHERE m.circle_id = savings_circles.circle_id
           AND m.member = app_user()));
CREATE POLICY savings_memberships_read ON savings_memberships
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM savings_memberships m
         WHERE m.circle_id = savings_memberships.circle_id
           AND m.member = app_user()));
CREATE POLICY savings_contributions_read ON savings_contributions
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM savings_memberships m
         WHERE m.circle_id = savings_contributions.circle_id
           AND m.member = app_user()));
CREATE POLICY savings_events_read ON savings_events
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM savings_memberships m
         WHERE m.circle_id = savings_events.circle_id
           AND m.member = app_user()));

-- ------------------------------------------------------------ lifecycle --

-- Create a circle: the creator takes slot 1. No value moves, so no
-- settlement gate — a circle's terms commit nothing until members
-- contribute.
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'invalid_amount'
-- | 'invalid_cadence' | 'invalid_capacity'.
CREATE OR REPLACE FUNCTION create_savings_circle(
    p_contribution_minor bigint, p_cadence text, p_capacity smallint)
RETURNS TABLE(outcome text, circle_id uuid)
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
    IF p_contribution_minor IS NULL OR p_contribution_minor <= 0
       OR p_contribution_minor > 5000000 THEN
        RETURN QUERY SELECT 'invalid_amount', NULL::uuid;
        RETURN;
    END IF;
    IF p_cadence IS NULL OR p_cadence NOT IN ('weekly', 'monthly') THEN
        RETURN QUERY SELECT 'invalid_cadence', NULL::uuid;
        RETURN;
    END IF;
    IF p_capacity IS NULL OR p_capacity < 2 OR p_capacity > 24 THEN
        RETURN QUERY SELECT 'invalid_capacity', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO savings_circles (creator, contribution_minor, cadence,
                                 capacity)
    VALUES (v_user, p_contribution_minor, p_cadence, p_capacity)
    RETURNING savings_circles.circle_id INTO v_id;
    INSERT INTO savings_memberships (circle_id, member, slot)
    VALUES (v_id, v_user, 1);
    INSERT INTO savings_events (circle_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'open');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- Join an open circle: the next slot is assigned in join order. A block
-- against ANY current member refuses — every member transacts with every
-- member each round.
-- Outcomes: 'joined' | 'forbidden' | 'kyc_required' | 'unknown_circle'
-- | 'illegal_state' | 'already_member' | 'circle_full' | 'blocked'.
CREATE OR REPLACE FUNCTION join_savings_circle(p_circle uuid)
RETURNS TABLE(outcome text, slot smallint)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    savings_circles%ROWTYPE;
    v_slot smallint;
BEGIN
    IF v_user IS NULL THEN
        RETURN QUERY SELECT 'forbidden', NULL::smallint;
        RETURN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM users u
                    WHERE u.user_id = v_user AND u.kyc_state = 'verified') THEN
        RETURN QUERY SELECT 'kyc_required', NULL::smallint;
        RETURN;
    END IF;
    SELECT * INTO v_c FROM savings_circles c
     WHERE c.circle_id = p_circle FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_circle', NULL::smallint;
        RETURN;
    END IF;
    IF v_c.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::smallint;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM savings_memberships m
                WHERE m.circle_id = p_circle AND m.member = v_user) THEN
        RETURN QUERY SELECT 'already_member', NULL::smallint;
        RETURN;
    END IF;
    IF v_c.member_count >= v_c.capacity THEN
        RETURN QUERY SELECT 'circle_full', NULL::smallint;
        RETURN;
    END IF;
    -- A block in either direction against any current member is an
    -- absolute refusal.
    IF EXISTS (
        SELECT 1 FROM savings_memberships m
         WHERE m.circle_id = p_circle AND m.state = 'active'
           AND EXISTS (SELECT 1 FROM blocks b
                        WHERE (b.blocker = LEAST(v_user, m.member)
                               AND b.blocked = GREATEST(v_user, m.member))
                           OR (b.blocked = LEAST(v_user, m.member)
                               AND b.blocker = GREATEST(v_user, m.member)))) THEN
        RETURN QUERY SELECT 'blocked', NULL::smallint;
        RETURN;
    END IF;
    v_slot := v_c.member_count + 1;
    UPDATE savings_circles
       SET member_count = member_count + 1
     WHERE circle_id = p_circle;
    INSERT INTO savings_memberships (circle_id, member, slot)
    VALUES (p_circle, v_user, v_slot);
    INSERT INTO savings_events (circle_id, actor, from_state, to_state)
    VALUES (p_circle, v_user, 'open', 'member_joined');
    RETURN QUERY SELECT 'joined', v_slot;
END $$;

-- The creator starts a FULL circle: the roster is fixed here — the rotation
-- runs exactly one round per slot. No value moves, so no settlement gate.
-- Outcomes: 'started' | 'forbidden' | 'unknown_circle' | 'illegal_state'
-- | 'not_full'.
CREATE OR REPLACE FUNCTION start_savings_circle(p_circle uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    savings_circles%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_c FROM savings_circles c
     WHERE c.circle_id = p_circle FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_circle';
    END IF;
    IF v_user <> v_c.creator THEN
        RETURN 'forbidden';
    END IF;
    IF v_c.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    IF v_c.member_count < v_c.capacity THEN
        RETURN 'not_full';
    END IF;
    UPDATE savings_circles
       SET state = 'active', current_round = 1,
           round_opened_at = now(), started_at = now()
     WHERE circle_id = p_circle;
    INSERT INTO savings_events (circle_id, actor, from_state, to_state)
    VALUES (p_circle, v_user, 'open', 'active');
    RETURN 'started';
END $$;

-- Contribute to the current round: the member's wallet hold IS the
-- commitment (the AMD-PAY-12 reservation). One contribution per member per
-- round — a retry answers 'already_contributed', never a second hold.
-- Outcomes: 'contributed' | 'forbidden' | 'kyc_required' | 'unknown_circle'
-- | 'illegal_state' | 'not_a_member' | 'member_defaulted'
-- | 'already_contributed' | 'wallet_unavailable'
-- | the place_wallet_hold outcome verbatim.
CREATE OR REPLACE FUNCTION contribute_savings_round(p_circle uuid)
RETURNS TABLE(outcome text, contribution_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    savings_circles%ROWTYPE;
    v_ms   savings_memberships%ROWTYPE;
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
    SELECT * INTO v_c FROM savings_circles c
     WHERE c.circle_id = p_circle FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_circle', NULL::uuid;
        RETURN;
    END IF;
    IF v_c.state <> 'active' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    SELECT * INTO v_ms FROM savings_memberships m
     WHERE m.circle_id = p_circle AND m.member = v_user;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'not_a_member', NULL::uuid;
        RETURN;
    END IF;
    IF v_ms.state <> 'active' THEN
        RETURN QUERY SELECT 'member_defaulted', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM savings_contributions ct
                WHERE ct.circle_id = p_circle
                  AND ct.round_no = v_c.current_round
                  AND ct.member = v_user) THEN
        RETURN QUERY SELECT 'already_contributed', NULL::uuid;
        RETURN;
    END IF;
    SELECT w.wallet_id INTO v_wallet FROM wallets w
     WHERE w.owner = v_user AND w.kind = 'user' AND w.status = 'active';
    IF v_wallet IS NULL THEN
        RETURN QUERY SELECT 'wallet_unavailable', NULL::uuid;
        RETURN;
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_hold
      FROM place_wallet_hold(v_wallet, v_c.contribution_minor, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        RETURN QUERY SELECT v_hold_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO savings_contributions (circle_id, round_no, member,
                                       amount_minor, hold_id)
    VALUES (p_circle, v_c.current_round, v_user,
            v_c.contribution_minor, v_hold)
    RETURNING savings_contributions.contribution_id INTO v_id;
    INSERT INTO savings_events (circle_id, actor, from_state, to_state)
    VALUES (p_circle, v_user, 'active', 'contributed');
    RETURN QUERY SELECT 'contributed', v_id;
END $$;

-- Internal: pay every held contribution of one round to the recipient,
-- marking each settled. Runs inside settle_savings_round and the moderated
-- release; NOT granted to presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _savings_pay_held(
    p_circle uuid, p_round smallint, p_recipient uuid)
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
        RAISE EXCEPTION 'recipient wallet unavailable (AMD-SAV-03)';
    END IF;
    FOR r IN SELECT ct.contribution_id, ct.member, ct.amount_minor,
                    ct.hold_id
               FROM savings_contributions ct
              WHERE ct.circle_id = p_circle AND ct.round_no = p_round
                AND ct.state = 'held'
              ORDER BY ct.created_at FOR UPDATE LOOP
        PERFORM void_wallet_hold(r.hold_id);
        SELECT w.wallet_id INTO v_member_wallet FROM wallets w
         WHERE w.owner = r.member AND w.kind = 'user' AND w.status = 'active';
        IF v_member_wallet IS NULL THEN
            RAISE EXCEPTION 'member wallet unavailable (AMD-SAV-03)';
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
        UPDATE savings_contributions
           SET state = 'settled', settled_at = now()
         WHERE contribution_id = r.contribution_id;
    END LOOP;
END $$;

-- ------------------------------------------------------------ AMD-SAV-03 --

-- Settle the current round: deterministic — any active member may trigger
-- it once EVERY active member holds a contribution, and the whole pot pays
-- to the round's slot holder. The last round completes the circle;
-- otherwise the round advances and the cadence window re-opens.
-- Outcomes: 'settled' | 'completed' | 'forbidden' | 'unknown_circle'
-- | 'illegal_state' | 'incomplete_round'.
CREATE OR REPLACE FUNCTION settle_savings_round(p_circle uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    savings_circles%ROWTYPE;
    v_required integer;
    v_held integer;
    v_recipient uuid;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_c FROM savings_circles c
     WHERE c.circle_id = p_circle FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_circle';
    END IF;
    IF v_c.state <> 'active' THEN
        RETURN 'illegal_state';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM savings_memberships m
                    WHERE m.circle_id = p_circle AND m.member = v_user
                      AND m.state = 'active') THEN
        RETURN 'forbidden';
    END IF;
    SELECT count(*) INTO v_required FROM savings_memberships m
     WHERE m.circle_id = p_circle AND m.state = 'active';
    SELECT count(*) INTO v_held FROM savings_contributions ct
     WHERE ct.circle_id = p_circle AND ct.round_no = v_c.current_round
       AND ct.state = 'held';
    IF v_held < v_required THEN
        RETURN 'incomplete_round';
    END IF;
    SELECT m.member INTO v_recipient FROM savings_memberships m
     WHERE m.circle_id = p_circle AND m.slot = v_c.current_round
       AND m.state = 'active';
    PERFORM _savings_pay_held(p_circle, v_c.current_round, v_recipient);
    INSERT INTO savings_events (circle_id, actor, from_state, to_state)
    VALUES (p_circle, v_user, 'active', 'round_settled');
    IF v_c.current_round = v_c.member_count THEN
        UPDATE savings_circles
           SET state = 'completed', completed_at = now()
         WHERE circle_id = p_circle;
        INSERT INTO savings_events (circle_id, actor, from_state, to_state)
        VALUES (p_circle, v_user, 'active', 'completed');
        RETURN 'completed';
    END IF;
    UPDATE savings_circles
       SET current_round = current_round + 1, round_opened_at = now()
     WHERE circle_id = p_circle;
    RETURN 'settled';
END $$;

-- ------------------------------------------------------------ AMD-SAV-04 --

-- Any member disputes an active circle; the pending round's holds stay
-- reserved while moderation looks. No value moves here, so no settlement
-- gate — a dispute must always be available.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_circle' | 'illegal_state'.
CREATE OR REPLACE FUNCTION dispute_savings_circle(p_circle uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    savings_circles%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_c FROM savings_circles c
     WHERE c.circle_id = p_circle FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_circle';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM savings_memberships m
                    WHERE m.circle_id = p_circle AND m.member = v_user) THEN
        RETURN 'forbidden';
    END IF;
    IF v_c.state <> 'active' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE savings_circles
       SET state = 'disputed', disputed_at = now()
     WHERE circle_id = p_circle;
    INSERT INTO savings_events (circle_id, actor, from_state, to_state)
    VALUES (p_circle, v_user, 'active', 'disputed');
    RETURN 'disputed';
END $$;

-- Moderation resolves a disputed circle deterministically:
--   refund  — the pending round's held contributions are voided back to
--             their members and the circle is cancelled;
--   release — whatever arrived for the pending round pays to its slot
--             holder, every active member who did not contribute is marked
--             'defaulted', and the rotation resumes (or completes on the
--             last round). A defaulted recipient refuses — refund instead.
-- Outcomes: 'resolved' | 'forbidden' | 'invalid_decision'
-- | 'unknown_circle' | 'illegal_state' | 'recipient_defaulted'.
CREATE OR REPLACE FUNCTION resolve_savings_circle(p_circle uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_c    savings_circles%ROWTYPE;
    r      record;
    v_recipient uuid;
    v_recipient_state text;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_c FROM savings_circles c
     WHERE c.circle_id = p_circle FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_circle';
    END IF;
    IF v_c.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    IF p_decision = 'refund' THEN
        FOR r IN SELECT ct.contribution_id, ct.hold_id
                   FROM savings_contributions ct
                  WHERE ct.circle_id = p_circle
                    AND ct.round_no = v_c.current_round
                    AND ct.state = 'held' FOR UPDATE LOOP
            PERFORM void_wallet_hold(r.hold_id);
            UPDATE savings_contributions
               SET state = 'refunded', settled_at = now()
             WHERE contribution_id = r.contribution_id;
        END LOOP;
        UPDATE savings_circles
           SET state = 'cancelled', cancelled_at = now()
         WHERE circle_id = p_circle;
        INSERT INTO savings_events (circle_id, actor, from_state, to_state)
        VALUES (p_circle, v_user, 'disputed', 'cancelled');
    ELSE
        SELECT m.member, m.state INTO v_recipient, v_recipient_state
          FROM savings_memberships m
         WHERE m.circle_id = p_circle AND m.slot = v_c.current_round;
        IF v_recipient_state <> 'active' THEN
            RETURN 'recipient_defaulted';
        END IF;
        PERFORM _savings_pay_held(p_circle, v_c.current_round, v_recipient);
        -- Members who did not put in for the round are marked defaulted;
        -- the rotation carries on without their payout obligation.
        UPDATE savings_memberships m
           SET state = 'defaulted'
         WHERE m.circle_id = p_circle AND m.state = 'active'
           AND NOT EXISTS (SELECT 1 FROM savings_contributions ct
                            WHERE ct.circle_id = p_circle
                              AND ct.round_no = v_c.current_round
                              AND ct.member = m.member);
        INSERT INTO savings_events (circle_id, actor, from_state, to_state)
        VALUES (p_circle, v_user, 'disputed', 'round_settled');
        IF v_c.current_round = v_c.member_count THEN
            UPDATE savings_circles
               SET state = 'completed', completed_at = now()
             WHERE circle_id = p_circle;
            INSERT INTO savings_events (circle_id, actor, from_state, to_state)
            VALUES (p_circle, v_user, 'disputed', 'completed');
        ELSE
            UPDATE savings_circles
               SET state = 'active', current_round = current_round + 1,
                   round_opened_at = now()
             WHERE circle_id = p_circle;
            INSERT INTO savings_events (circle_id, actor, from_state, to_state)
            VALUES (p_circle, v_user, 'disputed', 'active');
        END IF;
    END IF;
    RETURN 'resolved';
END $$;

-- ------------------------------------------------------------ AMD-SAV-05 --

-- The lifecycle clocks: an open circle nobody filled auto-cancels at 168 h
-- (no value is ever held before start — a clean cancel); an active circle
-- whose round stays unsettled beyond its cadence window (weekly 7 days,
-- monthly 31 days) escalates to disputed for visibility. The refund path
-- of the release moves value, so the expirer refuses to run with the
-- settlement rail off. Returns the number of circles moved.
CREATE OR REPLACE FUNCTION expire_stale_savings()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-SAV-05)';
    END IF;
    FOR r IN
        SELECT c.circle_id FROM savings_circles c
         WHERE c.state = 'open'
           AND c.created_at < now() - interval '168 hours'
    LOOP
        UPDATE savings_circles
           SET state = 'cancelled', cancelled_at = now()
         WHERE circle_id = r.circle_id;
        INSERT INTO savings_events (circle_id, actor, from_state, to_state)
        VALUES (r.circle_id, NULL, 'open', 'cancelled');
        n := n + 1;
    END LOOP;
    FOR r IN
        SELECT c.circle_id FROM savings_circles c
         WHERE c.state = 'active'
           AND c.round_opened_at < now() - CASE c.cadence
               WHEN 'weekly' THEN interval '7 days'
               ELSE interval '31 days' END
    LOOP
        UPDATE savings_circles
           SET state = 'disputed', disputed_at = now()
         WHERE circle_id = r.circle_id;
        INSERT INTO savings_events (circle_id, actor, from_state, to_state)
        VALUES (r.circle_id, NULL, 'active', 'disputed');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- ------------------------------------------------------------ AMD-SAV-06 --
-- The savings surface joins the export. Circle and contribution rows are
-- financial records — they survive account deletion tied to the tombstone,
-- exactly like transfers, orders, swaps and bookings (AMD-PAY-09/14).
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

-- AMD-SAV-06: the savings dispute queue joins reconciliation — open count,
-- oldest age and the stalled-round count beside the escrow, swap and
-- service queues (the AMD-ESC-02 visibility discipline).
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
    );
END $$;

-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON savings_circles, savings_memberships,
                savings_contributions, savings_events TO presence_app;
GRANT EXECUTE ON FUNCTION create_savings_circle(bigint, text, smallint) TO presence_app;
GRANT EXECUTE ON FUNCTION join_savings_circle(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION start_savings_circle(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION contribute_savings_round(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION settle_savings_round(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_savings_circle(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_savings_circle(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_savings() TO presence_app;

COMMIT;
