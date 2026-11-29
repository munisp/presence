-- 0046_events.sql — SRS Addendum 001, AMD-EVT-01..06 (batch 76)
--
-- The events vertical: member-to-member ticketed gatherings. A verified
-- member lists an event — a bounded title, a governed category, a
-- ticket price 1..5,000,000 minor units NGN, a capacity 1..10,000 and
-- a start time up to a year out — any verified member buys a ticket,
-- and the ticket price sits in an AMD-PAY-12 hold until the organiser
-- completes the event (held tickets pay out) or the event is cancelled
-- (every live ticket refunds). Value moves exclusively through the
-- hold and the AMD-PAY-11 ledger inside the AMD-PAY-15 settlement gate
-- — no new value machinery.
--
-- AMD-EVT-01  the listing and its terms: event_listings pins the
--             organiser, the bounded title/price/capacity/start and a
--             governed category vocabulary, and the state machine
--             open -> completed|cancelled — terms immutable,
--             transitions DB-enforced. event_log is append-only. The
--             catalogue row marks events requires_kyc (NOT
--             requires_adult); listing creation re-proves the standing
--             at use (the AMD-VERT discipline: the gate enforces the
--             member's own choice, the definer proves the standing).
-- AMD-EVT-02  the escrowed ticket: buying a ticket places the
--             attendee's hold at the displayed price in one definer —
--             the displayed price IS the held price, what you see is
--             what moves. Capacity and the sales window (sales close
--             when the event starts) are enforced in the definer; at
--             most one LIVE ticket per attendee per event (a refunded
--             ticket is history and frees the attendee to buy again).
--             Blocks gate purchase in either direction (the AMD-SAV-01
--             LEAST/GREATEST discipline): ticketing is a pairwise
--             surface.
-- AMD-EVT-03  the door: the organiser checks a ticket in — an
--             attendance stamp, never a value movement, so no
--             settlement gate. Check-in is idempotent-refusing: a
--             checked-in ticket never checks in twice.
-- AMD-EVT-04  completion and cancellation: once the event has started
--             the organiser completes it — every HELD ticket pays out
--             to the organiser in one definer (disputed tickets stay
--             put for moderation). The organiser may instead cancel —
--             every live ticket (held or disputed) refunds in one
--             definer. Both move value, so both are settlement-gated,
--             and both are atomic across the whole gate list: an event
--             never half-settles.
-- AMD-EVT-05  dispute and moderation: the attendee disputes a held
--             ticket — always available, no settlement gate, a dispute
--             never moves value (the AMD-EST-02 discipline). Platform
--             moderation resolves a dispute deterministically:
--             'refund' voids the hold back to the attendee, 'release'
--             pays the organiser. A dispute only ever sits over one
--             HELD hold, so the value is resolvable both ways at any
--             moment.
-- AMD-EVT-06  the clocks and record-keeping: an open event whose
--             start passed 30 days ago cancels on the sweep and every
--             live ticket refunds — the expirer refuses to run without
--             the settlement gate (housekeeping is operator-gated
--             everywhere). event_log is append-only; the events surface
--             joins the DSAR export ('events' key) and
--             wallet_reconciliation gains openEventDisputes,
--             oldestEventDisputeSeconds and stuckEventTickets.
--
-- v1 scope notes: events are deliberately member-to-member — the
-- catalogue summary's professional promoters ride the AMD-ONB
-- stakeholder pipeline as the upgrade path. There are no free events
-- (a zero-price gathering needs no escrow — list it through the
-- existing discovery surfaces), no tiered seating (one price per
-- event), no resale/transfer (a ticket binds buyer, event and hold),
-- no geo-targeting on the listing itself (discovery rides the existing
-- proximity surfaces; the listing stores no new location data), and no
-- platform fee on tickets in v1.

BEGIN;

-- ------------------------------------------------------------ AMD-EVT-01 --

CREATE TABLE event_listings (
    event_id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organizer          uuid NOT NULL REFERENCES users (user_id),
    title              text NOT NULL
                       CHECK (char_length(title) BETWEEN 1 AND 120),
    category           text NOT NULL
                       CHECK (category IN ('concert', 'meetup', 'sports',
                                           'theatre', 'conference',
                                           'other')),
    ticket_price_minor bigint NOT NULL
                       CHECK (ticket_price_minor BETWEEN 1 AND 5000000),
    capacity           integer NOT NULL
                       CHECK (capacity BETWEEN 1 AND 10000),
    starts_at          timestamptz NOT NULL,
    currency           text NOT NULL DEFAULT 'NGN' CHECK (currency = 'NGN'),
    state              text NOT NULL DEFAULT 'open'
                       CHECK (state IN ('open', 'completed',
                                        'cancelled')),
    created_at         timestamptz NOT NULL DEFAULT now(),
    completed_at       timestamptz,
    cancelled_at       timestamptz
);
CREATE INDEX event_listings_state_idx ON event_listings (state)
    WHERE state = 'open';
CREATE INDEX event_listings_organizer_idx ON event_listings (organizer);
CREATE INDEX event_listings_starts_idx ON event_listings (starts_at);

-- ------------------------------------------------------------ AMD-EVT-02 --

CREATE TABLE event_tickets (
    ticket_id     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    event_id      uuid NOT NULL REFERENCES event_listings (event_id),
    attendee      uuid NOT NULL REFERENCES users (user_id),
    price_minor   bigint NOT NULL CHECK (price_minor > 0),
    hold_id       uuid UNIQUE REFERENCES wallet_holds (hold_id),
    state         text NOT NULL DEFAULT 'held'
                  CHECK (state IN ('held', 'settled', 'refunded',
                                   'disputed')),
    created_at    timestamptz NOT NULL DEFAULT now(),
    checked_in_at timestamptz,
    disputed_at   timestamptz,
    resolved_at   timestamptz
);
-- At most one LIVE ticket per attendee per event: a refunded ticket is
-- history and frees the attendee to buy again (AMD-EVT-02).
CREATE UNIQUE INDEX event_tickets_live_idx
    ON event_tickets (event_id, attendee)
    WHERE state IN ('held', 'disputed');
CREATE INDEX event_tickets_event_idx ON event_tickets (event_id);
CREATE INDEX event_tickets_attendee_idx ON event_tickets (attendee);

CREATE TABLE event_log (
    entry_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_id   uuid NOT NULL REFERENCES event_listings (event_id),
    ticket_id  uuid REFERENCES event_tickets (ticket_id),
    actor      uuid REFERENCES users (user_id),
    from_state text,
    to_state   text NOT NULL,
    at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX event_log_event_idx ON event_log (event_id);
CREATE INDEX event_log_ticket_idx ON event_log (ticket_id)
    WHERE ticket_id IS NOT NULL;

-- ------------------------------------------------------------- guards ----

CREATE OR REPLACE FUNCTION event_listings_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'event_listings is append-only (AMD-EVT-01)';
    END IF;
    IF NEW.organizer <> OLD.organizer
       OR NEW.title <> OLD.title
       OR NEW.category <> OLD.category
       OR NEW.ticket_price_minor <> OLD.ticket_price_minor
       OR NEW.capacity <> OLD.capacity
       OR NEW.starts_at <> OLD.starts_at
       OR NEW.currency <> OLD.currency
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'event terms are immutable (AMD-EVT-01)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- A same-state update moves no stamp.
        IF NEW.completed_at IS DISTINCT FROM OLD.completed_at
           OR NEW.cancelled_at IS DISTINCT FROM OLD.cancelled_at THEN
            RAISE EXCEPTION 'same-state event update moves no stamps (AMD-EVT-01)';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT (OLD.state = 'open'
            AND NEW.state IN ('completed', 'cancelled')) THEN
        RAISE EXCEPTION 'illegal event transition % -> % (AMD-EVT-01)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'completed' AND NEW.completed_at IS NULL THEN
        RAISE EXCEPTION 'completed event requires completed_at (AMD-EVT-01)';
    END IF;
    IF NEW.state = 'cancelled' AND NEW.cancelled_at IS NULL THEN
        RAISE EXCEPTION 'cancelled event requires cancelled_at (AMD-EVT-01)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER event_listings_guard
    BEFORE UPDATE OR DELETE ON event_listings
    FOR EACH ROW EXECUTE FUNCTION event_listings_guard();

CREATE OR REPLACE FUNCTION event_tickets_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'event_tickets is append-only (AMD-EVT-02)';
    END IF;
    IF NEW.event_id <> OLD.event_id
       OR NEW.attendee <> OLD.attendee
       OR NEW.price_minor <> OLD.price_minor
       OR NEW.created_at <> OLD.created_at
       OR NEW.hold_id IS DISTINCT FROM OLD.hold_id THEN
        RAISE EXCEPTION 'ticket terms are immutable (AMD-EVT-02)';
    END IF;
    IF NEW.state = OLD.state THEN
        -- Check-in stamps once, only while held; nothing else moves.
        IF NEW.disputed_at IS DISTINCT FROM OLD.disputed_at
           OR NEW.resolved_at IS DISTINCT FROM OLD.resolved_at THEN
            RAISE EXCEPTION 'same-state ticket update moves no stamps (AMD-EVT-02)';
        END IF;
        IF NEW.checked_in_at IS DISTINCT FROM OLD.checked_in_at
           AND NOT (OLD.state = 'held'
                    AND OLD.checked_in_at IS NULL
                    AND NEW.checked_in_at IS NOT NULL) THEN
            RAISE EXCEPTION 'check-in stamps once, only while held (AMD-EVT-03)';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.checked_in_at IS DISTINCT FROM OLD.checked_in_at THEN
        RAISE EXCEPTION 'a transition never moves the check-in stamp (AMD-EVT-03)';
    END IF;
    IF NOT ((OLD.state = 'held' AND NEW.state IN ('settled', 'refunded',
                                                  'disputed'))
            OR (OLD.state = 'disputed'
                AND NEW.state IN ('settled', 'refunded'))) THEN
        RAISE EXCEPTION 'illegal ticket transition % -> % (AMD-EVT-02)',
            OLD.state, NEW.state;
    END IF;
    IF NEW.state = 'disputed' AND NEW.disputed_at IS NULL THEN
        RAISE EXCEPTION 'disputed ticket requires disputed_at (AMD-EVT-05)';
    END IF;
    IF NEW.state IN ('settled', 'refunded') AND NEW.resolved_at IS NULL THEN
        RAISE EXCEPTION 'resolved ticket requires resolved_at (AMD-EVT-04)';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER event_tickets_guard
    BEFORE UPDATE OR DELETE ON event_tickets
    FOR EACH ROW EXECUTE FUNCTION event_tickets_guard();

CREATE OR REPLACE FUNCTION event_log_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'event_log is append-only (AMD-EVT-06)';
END $$;
CREATE TRIGGER event_log_guard
    BEFORE UPDATE OR DELETE ON event_log
    FOR EACH ROW EXECUTE FUNCTION event_log_guard();

-- ----------------------------------------------------------------- RLS ----

ALTER TABLE event_listings ENABLE ROW LEVEL SECURITY;
ALTER TABLE event_tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE event_log ENABLE ROW LEVEL SECURITY;

-- Open listings are discoverable (an attendee must be able to find an
-- event before buying a ticket); everything past open is party-only —
-- the organiser and every ticket holder — with platform moderation
-- reading all. No write policies — every write flows through the
-- definers.
CREATE POLICY event_listings_read ON event_listings
    FOR SELECT USING (state = 'open' OR app_moderator()
                      OR organizer = app_user() OR EXISTS (
        SELECT 1 FROM event_tickets t
         WHERE t.event_id = event_listings.event_id
           AND t.attendee = app_user()));
CREATE POLICY event_tickets_read ON event_tickets
    FOR SELECT USING (app_moderator() OR attendee = app_user()
                      OR EXISTS (
        SELECT 1 FROM event_listings e
         WHERE e.event_id = event_tickets.event_id
           AND e.organizer = app_user()));
CREATE POLICY event_log_read ON event_log
    FOR SELECT USING (app_moderator() OR EXISTS (
        SELECT 1 FROM event_listings e
         WHERE e.event_id = event_log.event_id
           AND (e.organizer = app_user() OR EXISTS (
               SELECT 1 FROM event_tickets t
                WHERE t.event_id = e.event_id
                  AND t.attendee = app_user()))));

-- --------------------------------------------------------- lifecycle -----

-- List an event. No value moves, so no settlement gate; the catalogue
-- marks events requires_kyc (not requires_adult), and the definer
-- proves the standing at use (the AMD-VERT eligibility discipline).
-- The start must be in the future and at most a year out.
-- Outcomes: 'created' | 'forbidden' | 'kyc_required' | 'invalid_title'
-- | 'invalid_category' | 'invalid_price' | 'invalid_capacity'
-- | 'invalid_starts_at'.
CREATE OR REPLACE FUNCTION create_event(
    p_title text, p_category text, p_ticket_price_minor bigint,
    p_capacity integer, p_starts_at timestamptz)
RETURNS TABLE(outcome text, event_id uuid)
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
       ('concert', 'meetup', 'sports', 'theatre', 'conference',
        'other') THEN
        RETURN QUERY SELECT 'invalid_category', NULL::uuid;
        RETURN;
    END IF;
    IF p_ticket_price_minor IS NULL
       OR p_ticket_price_minor < 1 OR p_ticket_price_minor > 5000000 THEN
        RETURN QUERY SELECT 'invalid_price', NULL::uuid;
        RETURN;
    END IF;
    IF p_capacity IS NULL OR p_capacity < 1 OR p_capacity > 10000 THEN
        RETURN QUERY SELECT 'invalid_capacity', NULL::uuid;
        RETURN;
    END IF;
    IF p_starts_at IS NULL OR p_starts_at <= now()
       OR p_starts_at > now() + interval '365 days' THEN
        RETURN QUERY SELECT 'invalid_starts_at', NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO event_listings (organizer, title, category,
                                ticket_price_minor, capacity, starts_at)
    VALUES (v_user, btrim(p_title), p_category, p_ticket_price_minor,
            p_capacity, p_starts_at)
    RETURNING event_listings.event_id INTO v_id;
    INSERT INTO event_log (event_id, actor, from_state, to_state)
    VALUES (v_id, v_user, NULL, 'open');
    RETURN QUERY SELECT 'created', v_id;
END $$;

-- ------------------------------------------------------------ AMD-EVT-04 --

-- Internal: void a hold and move its amount between two members'
-- wallets with fresh ledger sums (the AMD-EST-02 transfer discipline).
-- Runs inside complete_event and the moderated release; NOT granted to
-- presence_app — the definers are the only way in.
CREATE OR REPLACE FUNCTION _event_pay_held(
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
        RAISE EXCEPTION 'recipient wallet unavailable (AMD-EVT-04)';
    END IF;
    PERFORM void_wallet_hold(p_hold);
    SELECT w.wallet_id INTO v_payer_wallet FROM wallets w
     WHERE w.owner = p_payer AND w.kind = 'user' AND w.status = 'active';
    IF v_payer_wallet IS NULL THEN
        RAISE EXCEPTION 'payer wallet unavailable (AMD-EVT-04)';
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

-- Cancel an open event: every live ticket — held or disputed — refunds
-- in one definer, so a cancellation never half-refunds. Refunding is
-- value movement, so cancellation is settlement-gated.
-- Outcomes: 'cancelled' | 'forbidden' | 'unknown_event'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION cancel_event(p_event uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    event_listings%ROWTYPE;
    r      record;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_e FROM event_listings e
     WHERE e.event_id = p_event FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_event';
    END IF;
    IF v_e.organizer <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    FOR r IN
        SELECT t.ticket_id, t.hold_id, t.state FROM event_tickets t
         WHERE t.event_id = p_event AND t.state IN ('held', 'disputed')
    LOOP
        PERFORM void_wallet_hold(r.hold_id);
        UPDATE event_tickets
           SET state = 'refunded', resolved_at = now()
         WHERE ticket_id = r.ticket_id;
        INSERT INTO event_log (event_id, ticket_id, actor, from_state,
                               to_state)
        VALUES (p_event, r.ticket_id, v_user, r.state, 'refunded');
    END LOOP;
    UPDATE event_listings
       SET state = 'cancelled', cancelled_at = now()
     WHERE event_id = p_event;
    INSERT INTO event_log (event_id, actor, from_state, to_state)
    VALUES (p_event, v_user, 'open', 'cancelled');
    RETURN 'cancelled';
END $$;

-- ------------------------------------------------------------ AMD-EVT-02 --

-- Buy a ticket: the attendee's hold is placed at the displayed price in
-- one definer — the displayed price IS the held price. Capacity and the
-- sales window (sales close when the event starts) are enforced here; a
-- block in either direction against the organiser is an absolute
-- refusal; a member never buys their own event's ticket; at most one
-- live ticket per attendee per event. Buying is value exposure, so it
-- is settlement-gated and re-proves KYC.
-- Outcome 'purchased' carries the ticket id; other outcomes:
-- 'forbidden' | 'kyc_required' | 'unknown_event' | 'illegal_state'
-- | 'event_started' | 'sold_out' | 'self_purchase' | 'blocked'
-- | 'duplicate_ticket' | 'wallet_unavailable'
-- | the place_wallet_hold outcomes.
CREATE OR REPLACE FUNCTION buy_ticket(p_event uuid)
RETURNS TABLE(outcome text, ticket_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user   uuid := app_user();
    v_kyc    boolean;
    v_e      event_listings%ROWTYPE;
    v_sold   bigint;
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
    SELECT * INTO v_e FROM event_listings e
     WHERE e.event_id = p_event FOR UPDATE;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'unknown_event', NULL::uuid;
        RETURN;
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN QUERY SELECT 'illegal_state', NULL::uuid;
        RETURN;
    END IF;
    IF v_e.starts_at <= now() THEN
        RETURN QUERY SELECT 'event_started', NULL::uuid;
        RETURN;
    END IF;
    IF v_e.organizer = v_user THEN
        RETURN QUERY SELECT 'self_purchase', NULL::uuid;
        RETURN;
    END IF;
    -- A block in either direction is an absolute refusal.
    IF EXISTS (SELECT 1 FROM blocks b
                WHERE (b.blocker = LEAST(v_user, v_e.organizer)
                       AND b.blocked = GREATEST(v_user, v_e.organizer))
                   OR (b.blocked = LEAST(v_user, v_e.organizer)
                       AND b.blocker = GREATEST(v_user, v_e.organizer))) THEN
        RETURN QUERY SELECT 'blocked', NULL::uuid;
        RETURN;
    END IF;
    SELECT count(*) INTO v_sold FROM event_tickets t
     WHERE t.event_id = p_event AND t.state IN ('held', 'disputed');
    IF v_sold >= v_e.capacity THEN
        RETURN QUERY SELECT 'sold_out', NULL::uuid;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM event_tickets t
                WHERE t.event_id = p_event AND t.attendee = v_user
                  AND t.state IN ('held', 'disputed')) THEN
        RETURN QUERY SELECT 'duplicate_ticket', NULL::uuid;
        RETURN;
    END IF;
    SELECT w.wallet_id INTO v_wallet FROM wallets w
     WHERE w.owner = v_user AND w.kind = 'user' AND w.status = 'active';
    IF v_wallet IS NULL THEN
        RETURN QUERY SELECT 'wallet_unavailable', NULL::uuid;
        RETURN;
    END IF;
    SELECT h.outcome, h.hold_id INTO v_hold_outcome, v_hold
      FROM place_wallet_hold(v_wallet, v_e.ticket_price_minor, NULL) h;
    IF v_hold_outcome <> 'placed' THEN
        RETURN QUERY SELECT v_hold_outcome, NULL::uuid;
        RETURN;
    END IF;
    INSERT INTO event_tickets (event_id, attendee, price_minor, hold_id)
    VALUES (p_event, v_user, v_e.ticket_price_minor, v_hold)
    RETURNING event_tickets.ticket_id INTO v_id;
    INSERT INTO event_log (event_id, ticket_id, actor, from_state,
                           to_state)
    VALUES (p_event, v_id, v_user, 'open', 'ticket_purchased');
    RETURN QUERY SELECT 'purchased', v_id;
END $$;

-- ------------------------------------------------------------ AMD-EVT-03 --

-- Check a ticket in at the door: an attendance stamp, never a value
-- movement, so no settlement gate. Only the organiser checks in, only
-- while the ticket is held and the event is open, and a checked-in
-- ticket never checks in twice.
-- Outcomes: 'checked_in' | 'forbidden' | 'unknown_ticket'
-- | 'illegal_state' | 'already_checked_in'.
CREATE OR REPLACE FUNCTION check_in_ticket(p_ticket uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_t    event_tickets%ROWTYPE;
    v_e    event_listings%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_t FROM event_tickets t
     WHERE t.ticket_id = p_ticket FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_ticket';
    END IF;
    SELECT * INTO v_e FROM event_listings e
     WHERE e.event_id = v_t.event_id;
    IF v_e.organizer <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_t.state <> 'held' OR v_e.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    IF v_t.checked_in_at IS NOT NULL THEN
        RETURN 'already_checked_in';
    END IF;
    UPDATE event_tickets
       SET checked_in_at = now()
     WHERE ticket_id = p_ticket;
    INSERT INTO event_log (event_id, ticket_id, actor, from_state,
                           to_state)
    VALUES (v_t.event_id, p_ticket, v_user, 'held', 'ticket_checked_in');
    RETURN 'checked_in';
END $$;

-- ------------------------------------------------------------ AMD-EVT-05 --

-- Dispute a held ticket. Always available — no settlement gate, a
-- dispute never moves value (the AMD-EST-02 discipline). The attendee
-- disputes their own ticket; the hold stays put and moderation
-- resolves it.
-- Outcomes: 'disputed' | 'forbidden' | 'unknown_ticket'
-- | 'illegal_state'.
CREATE OR REPLACE FUNCTION dispute_ticket(p_ticket uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_t    event_tickets%ROWTYPE;
BEGIN
    IF v_user IS NULL THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_t FROM event_tickets t
     WHERE t.ticket_id = p_ticket FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_ticket';
    END IF;
    IF v_t.attendee <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_t.state <> 'held' THEN
        RETURN 'illegal_state';
    END IF;
    UPDATE event_tickets
       SET state = 'disputed', disputed_at = now()
     WHERE ticket_id = p_ticket;
    INSERT INTO event_log (event_id, ticket_id, actor, from_state,
                           to_state)
    VALUES (v_t.event_id, p_ticket, v_user, 'held', 'disputed');
    RETURN 'disputed';
END $$;

-- ------------------------------------------------------------ AMD-EVT-04 --

-- Complete an open event once it has started: every HELD ticket pays
-- out to the organiser in one definer — an event never half-settles.
-- Disputed tickets stay put: moderation resolves them. Completing is
-- settlement-gated.
-- Outcomes: 'completed' | 'forbidden' | 'unknown_event'
-- | 'illegal_state' | 'not_started'.
CREATE OR REPLACE FUNCTION complete_event(p_event uuid)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_e    event_listings%ROWTYPE;
    r      record;
BEGIN
    IF v_user IS NULL
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    SELECT * INTO v_e FROM event_listings e
     WHERE e.event_id = p_event FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_event';
    END IF;
    IF v_e.organizer <> v_user THEN
        RETURN 'forbidden';
    END IF;
    IF v_e.state <> 'open' THEN
        RETURN 'illegal_state';
    END IF;
    IF v_e.starts_at > now() THEN
        RETURN 'not_started';
    END IF;
    FOR r IN
        SELECT t.ticket_id, t.hold_id, t.attendee, t.price_minor
          FROM event_tickets t
         WHERE t.event_id = p_event AND t.state = 'held'
    LOOP
        PERFORM _event_pay_held(r.hold_id, r.attendee, v_user,
                                r.price_minor);
        UPDATE event_tickets
           SET state = 'settled', resolved_at = now()
         WHERE ticket_id = r.ticket_id;
        INSERT INTO event_log (event_id, ticket_id, actor, from_state,
                               to_state)
        VALUES (p_event, r.ticket_id, v_user, 'held', 'settled');
    END LOOP;
    UPDATE event_listings
       SET state = 'completed', completed_at = now()
     WHERE event_id = p_event;
    INSERT INTO event_log (event_id, actor, from_state, to_state)
    VALUES (p_event, v_user, 'open', 'completed');
    RETURN 'completed';
END $$;

-- Moderation resolves a disputed ticket deterministically:
--   refund  — the hold voids back to the attendee;
--   release — the hold pays out to the organiser.
-- A dispute only ever sits over one HELD hold, so the value is
-- resolvable both ways at any moment.
-- Outcomes: 'resolved' | 'forbidden' | 'invalid_decision'
-- | 'unknown_ticket' | 'illegal_state'.
CREATE OR REPLACE FUNCTION resolve_event_ticket(
    p_ticket uuid, p_decision text)
RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    v_user uuid := app_user();
    v_t    event_tickets%ROWTYPE;
    v_e    event_listings%ROWTYPE;
BEGIN
    IF v_user IS NULL OR NOT app_moderator()
       OR current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RETURN 'forbidden';
    END IF;
    IF p_decision NOT IN ('refund', 'release') THEN
        RETURN 'invalid_decision';
    END IF;
    SELECT * INTO v_t FROM event_tickets t
     WHERE t.ticket_id = p_ticket FOR UPDATE;
    IF NOT FOUND THEN
        RETURN 'unknown_ticket';
    END IF;
    SELECT * INTO v_e FROM event_listings e
     WHERE e.event_id = v_t.event_id;
    IF v_t.state <> 'disputed' THEN
        RETURN 'illegal_state';
    END IF;
    IF p_decision = 'refund' THEN
        PERFORM void_wallet_hold(v_t.hold_id);
        UPDATE event_tickets
           SET state = 'refunded', resolved_at = now()
         WHERE ticket_id = p_ticket;
    ELSE
        PERFORM _event_pay_held(v_t.hold_id, v_t.attendee, v_e.organizer,
                                v_t.price_minor);
        UPDATE event_tickets
           SET state = 'settled', resolved_at = now()
         WHERE ticket_id = p_ticket;
    END IF;
    INSERT INTO event_log (event_id, ticket_id, actor, from_state,
                           to_state)
    VALUES (v_t.event_id, p_ticket, v_user, 'disputed',
            CASE WHEN p_decision = 'refund' THEN 'refunded'
                 ELSE 'settled' END);
    RETURN 'resolved';
END $$;

-- ------------------------------------------------------------ AMD-EVT-06 --

-- The lifecycle clock: an open event whose start passed 30 days ago
-- cancels on the sweep and every live ticket — held or disputed —
-- refunds. The expirer refuses to run without the settlement gate:
-- housekeeping is operator-gated everywhere. Returns the number of
-- events moved.
CREATE OR REPLACE FUNCTION expire_stale_events()
RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    e record;
    t record;
    n integer := 0;
BEGIN
    IF current_setting('app.transfer_settlement', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'settlement gate required (AMD-EVT-06)';
    END IF;
    FOR e IN
        SELECT l.event_id FROM event_listings l
         WHERE l.state = 'open'
           AND l.starts_at < now() - interval '30 days'
    LOOP
        FOR t IN
            SELECT k.ticket_id, k.hold_id, k.state FROM event_tickets k
             WHERE k.event_id = e.event_id
               AND k.state IN ('held', 'disputed')
        LOOP
            PERFORM void_wallet_hold(t.hold_id);
            UPDATE event_tickets
               SET state = 'refunded', resolved_at = now()
             WHERE ticket_id = t.ticket_id;
            INSERT INTO event_log (event_id, ticket_id, actor,
                                   from_state, to_state)
            VALUES (e.event_id, t.ticket_id, NULL, t.state, 'refunded');
        END LOOP;
        UPDATE event_listings
           SET state = 'cancelled', cancelled_at = now()
         WHERE event_id = e.event_id;
        INSERT INTO event_log (event_id, actor, from_state, to_state)
        VALUES (e.event_id, NULL, 'open', 'cancelled');
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

-- The events surface joins the export. Listing and ticket rows are
-- financial records — they survive account deletion tied to the
-- tombstone, exactly like transfers, orders, swaps, bookings, savings,
-- estate dues, loans and policies (AMD-PAY-09/14).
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

-- The event ticket queues join reconciliation — the AMD-ESC-02
-- visibility discipline applied to ticketed gatherings.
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
    );
END $$;

-- ------------------------------------------------------------ grants -------
-- Reads are RLS-governed; every write flows through the definers above.
GRANT SELECT ON event_listings, event_tickets, event_log
    TO presence_app;
GRANT EXECUTE ON FUNCTION create_event(text, text, bigint, integer, timestamptz) TO presence_app;
GRANT EXECUTE ON FUNCTION cancel_event(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION buy_ticket(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION check_in_ticket(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION dispute_ticket(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION complete_event(uuid) TO presence_app;
GRANT EXECUTE ON FUNCTION resolve_event_ticket(uuid, text) TO presence_app;
GRANT EXECUTE ON FUNCTION expire_stale_events() TO presence_app;

COMMIT;
