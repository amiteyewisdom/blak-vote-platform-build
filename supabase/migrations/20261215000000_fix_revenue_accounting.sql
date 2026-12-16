-- =============================================================================
-- Migration: Fix revenue accounting gaps
--
-- Problems fixed:
--   1. recalculate_revenue_state() only counted ticket payments whose status was
--      'processed', 'success' or 'paid'. The app marks confirmed payments as
--      'completed' (CANONICAL_PAID_PAYMENT_STATUS), so ticket_revenue was always
--      rebuilt as 0 and admin event cards showed no ticketing revenue.
--   2. trg_capture_admin_revenue_transaction() had the same incomplete status
--      list, so 'completed' payments never wrote ledger rows via the trigger.
--   3. organizer_id was stored in mixed forms (auth user id vs organizers.id).
--      Normalize the ledger and rebuild earnings/wallets under the user id so
--      organizer dashboards, wallets and admin cards all agree.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Rebuild recalculate_revenue_state() with the full set of paid statuses.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION recalculate_revenue_state()
RETURNS VOID
LANGUAGE plpgsql
AS $$
BEGIN
  -- Rebuild per-event earnings from scratch for active events. This avoids stale
  -- rows with mismatched organizer_id values and guarantees every event is
  -- fully recomputed from the source tables.
  DELETE FROM organizer_event_earnings
  WHERE event_id IN (
    SELECT id::TEXT FROM events WHERE status::TEXT NOT IN ('deleted', 'cancelled')
  );

  WITH active_events AS (
    SELECT DISTINCT COALESCE(o.user_id, e.organizer_id) AS organizer_id, e.id::TEXT AS event_id
    FROM events e
    LEFT JOIN organizers o ON o.id = e.organizer_id
    WHERE e.status::TEXT NOT IN ('deleted', 'cancelled')
  ),
  vote_metrics AS (
    -- Mirrors buildOrganizerEventMetrics() in lib/organizer-wallet.ts:
    -- a vote counts as paid when vote_type = 'paid' OR (vote_type is not
    -- 'manual' and amount_paid > 0). Legacy rows can have vote_type NULL.
    SELECT
      COALESCE(o.user_id, e.organizer_id) AS organizer_id,
      v.event_id::TEXT AS event_id,
      COALESCE(SUM(v.quantity), 0)::BIGINT AS total_votes,
      COALESCE(SUM(CASE WHEN v.vote_type = 'paid' OR (COALESCE(v.vote_type, '') <> 'manual' AND v.amount_paid > 0) THEN v.quantity ELSE 0 END), 0)::BIGINT AS paid_votes,
      COALESCE(SUM(CASE WHEN v.vote_type = 'free' AND NOT (COALESCE(v.vote_type, '') <> 'manual' AND v.amount_paid > 0) THEN v.quantity ELSE 0 END), 0)::BIGINT AS free_votes,
      COALESCE(SUM(CASE WHEN v.vote_type = 'manual' THEN v.quantity ELSE 0 END), 0)::BIGINT AS manual_votes,
      COALESCE(SUM(CASE WHEN v.vote_type = 'paid' OR (COALESCE(v.vote_type, '') <> 'manual' AND v.amount_paid > 0) THEN v.amount_paid ELSE 0 END), 0) AS vote_revenue
    FROM votes v
    JOIN events e ON e.id::TEXT = v.event_id::TEXT
    LEFT JOIN organizers o ON o.id = e.organizer_id
    WHERE e.status::TEXT NOT IN ('deleted', 'cancelled')
    GROUP BY COALESCE(o.user_id, e.organizer_id), v.event_id::TEXT
  ),
  ticket_payments AS (
    -- Drive revenue from payments (one row per checkout) so a multi-ticket
    -- purchase is not counted once per issued ticket.
    SELECT
      COALESCE(o.user_id, e.organizer_id) AS organizer_id,
      p.event_id::TEXT AS event_id,
      p.amount
    FROM payments p
    JOIN events e ON e.id::TEXT = p.event_id::TEXT
    LEFT JOIN organizers o ON o.id = e.organizer_id
    WHERE e.status::TEXT NOT IN ('deleted', 'cancelled')
      AND p.status IN ('processed', 'success', 'paid', 'completed', 'successful', 'succeeded')
      AND (
        p.payment_context = 'ticket'
        OR p.ticket_id IS NOT NULL
        OR p.metadata ->> 'paymentFor' = 'ticket'
      )
  ),
  ticket_metrics AS (
    SELECT
      organizer_id,
      event_id,
      COALESCE(SUM(amount), 0) AS ticket_revenue
    FROM ticket_payments
    GROUP BY organizer_id, event_id
  ),
  ticket_counts AS (
    SELECT
      COALESCE(o.user_id, e.organizer_id) AS organizer_id,
      t.event_id::TEXT AS event_id,
      COUNT(*)::BIGINT AS paid_ticket_count
    FROM tickets t
    JOIN events e ON e.id::TEXT = t.event_id::TEXT
    LEFT JOIN organizers o ON o.id = e.organizer_id
    WHERE t.payment_reference IS NOT NULL
      AND e.status::TEXT NOT IN ('deleted', 'cancelled')
    GROUP BY COALESCE(o.user_id, e.organizer_id), t.event_id::TEXT
  ),
  fee_metrics AS (
    SELECT
      organizer_id,
      event_id,
      COALESCE(SUM(CASE WHEN payment_context = 'vote' THEN platform_fee_amount ELSE 0 END), 0) AS vote_fee,
      COALESCE(SUM(CASE WHEN payment_context = 'ticket' THEN platform_fee_amount ELSE 0 END), 0) AS ticket_fee,
      COALESCE(SUM(CASE WHEN payment_context = 'vote' THEN provider_fee_amount ELSE 0 END), 0) AS vote_provider_fee,
      COALESCE(SUM(CASE WHEN payment_context = 'ticket' THEN provider_fee_amount ELSE 0 END), 0) AS ticket_provider_fee
    FROM admin_revenue_transactions
    WHERE payment_context IN ('vote', 'ticket')
    GROUP BY organizer_id, event_id
  ),
  withdrawal_metrics AS (
    SELECT
      event_id,
      COALESCE(SUM(CASE WHEN withdrawal_type IN ('vote', 'combined') THEN amount_requested ELSE 0 END), 0) AS vote_wd,
      COALESCE(SUM(CASE WHEN withdrawal_type = 'ticket' THEN amount_requested ELSE 0 END), 0) AS ticket_wd
    FROM organizer_withdrawals
    WHERE status IN ('pending', 'approved', 'processed')
      AND event_id IS NOT NULL
    GROUP BY event_id
  ),
  computed AS (
    SELECT
      ae.organizer_id,
      ae.event_id,
      COALESCE(vm.total_votes, 0) AS total_votes,
      COALESCE(vm.paid_votes, 0) AS paid_votes,
      COALESCE(vm.free_votes, 0) AS free_votes,
      COALESCE(vm.manual_votes, 0) AS manual_votes,
      COALESCE(tc.paid_ticket_count, 0) AS paid_ticket_count,
      COALESCE(vm.vote_revenue, 0) AS vote_revenue,
      COALESCE(tk.ticket_revenue, 0) AS ticket_revenue,
      COALESCE(vm.vote_revenue, 0) + COALESCE(tk.ticket_revenue, 0) AS total_revenue,
      COALESCE(fm.vote_fee, 0) AS vote_fee,
      COALESCE(fm.ticket_fee, 0) AS ticket_fee,
      COALESCE(fm.vote_fee, 0) + COALESCE(fm.ticket_fee, 0) AS platform_fee_deducted,
      COALESCE(fm.vote_provider_fee, 0) + COALESCE(fm.ticket_provider_fee, 0) AS provider_fee_deducted,
      COALESCE(wm.vote_wd, 0) AS withdrawn_vote_revenue,
      COALESCE(wm.ticket_wd, 0) AS withdrawn_ticket_revenue
    FROM active_events ae
    LEFT JOIN vote_metrics vm
      ON vm.organizer_id = ae.organizer_id AND vm.event_id = ae.event_id
    LEFT JOIN ticket_metrics tk
      ON tk.organizer_id = ae.organizer_id AND tk.event_id = ae.event_id
    LEFT JOIN ticket_counts tc
      ON tc.organizer_id = ae.organizer_id AND tc.event_id = ae.event_id
    LEFT JOIN fee_metrics fm
      ON fm.organizer_id = ae.organizer_id AND fm.event_id = ae.event_id
    LEFT JOIN withdrawal_metrics wm
      ON wm.event_id = ae.event_id
  )
  INSERT INTO organizer_event_earnings (
    organizer_id, event_id,
    total_votes, paid_votes, free_votes, manual_votes, paid_ticket_count,
    vote_revenue, ticket_revenue, total_revenue,
    vote_platform_fee_deducted, ticket_platform_fee_deducted, platform_fee_deducted,
    provider_fee_deducted,
    vote_net_earnings, ticket_net_earnings, net_earnings,
    withdrawn_vote_revenue, withdrawn_ticket_revenue,
    updated_at
  )
  SELECT
    organizer_id, event_id,
    total_votes, paid_votes, free_votes, manual_votes, paid_ticket_count,
    vote_revenue, ticket_revenue, total_revenue,
    vote_fee, ticket_fee, platform_fee_deducted,
    provider_fee_deducted,
    vote_revenue - vote_fee, ticket_revenue - ticket_fee, total_revenue - platform_fee_deducted,
    withdrawn_vote_revenue, withdrawn_ticket_revenue,
    timezone('utc', now())
  FROM computed
  ON CONFLICT (organizer_id, event_id) DO UPDATE SET
    total_votes = EXCLUDED.total_votes,
    paid_votes = EXCLUDED.paid_votes,
    free_votes = EXCLUDED.free_votes,
    manual_votes = EXCLUDED.manual_votes,
    paid_ticket_count = EXCLUDED.paid_ticket_count,
    vote_revenue = EXCLUDED.vote_revenue,
    ticket_revenue = EXCLUDED.ticket_revenue,
    total_revenue = EXCLUDED.total_revenue,
    vote_platform_fee_deducted = EXCLUDED.vote_platform_fee_deducted,
    ticket_platform_fee_deducted = EXCLUDED.ticket_platform_fee_deducted,
    platform_fee_deducted = EXCLUDED.platform_fee_deducted,
    provider_fee_deducted = EXCLUDED.provider_fee_deducted,
    vote_net_earnings = EXCLUDED.vote_net_earnings,
    ticket_net_earnings = EXCLUDED.ticket_net_earnings,
    net_earnings = EXCLUDED.net_earnings,
    withdrawn_vote_revenue = EXCLUDED.withdrawn_vote_revenue,
    withdrawn_ticket_revenue = EXCLUDED.withdrawn_ticket_revenue,
    updated_at = EXCLUDED.updated_at;

  -- Roll per-event revenue back up into organizer_wallets.
  UPDATE organizer_wallets ow
  SET
    vote_revenue = COALESCE(subq.vote_revenue, 0),
    ticket_revenue = COALESCE(subq.ticket_revenue, 0),
    total_revenue = COALESCE(subq.vote_revenue, 0) + COALESCE(subq.ticket_revenue, 0),
    total_paid_votes = COALESCE(subq.paid_votes, 0),
    paid_ticket_count = COALESCE(subq.paid_ticket_count, 0),
    manual_votes = COALESCE(subq.manual_votes, 0),
    vote_platform_fees_deducted = COALESCE(subq.vote_fee, 0),
    ticket_platform_fees_deducted = COALESCE(subq.ticket_fee, 0),
    platform_fees_deducted = COALESCE(subq.vote_fee, 0) + COALESCE(subq.ticket_fee, 0),
    net_balance = (COALESCE(subq.vote_revenue, 0) + COALESCE(subq.ticket_revenue, 0))
                - (COALESCE(subq.vote_fee, 0) + COALESCE(subq.ticket_fee, 0)),
    last_updated = timezone('utc', now())
  FROM (
    SELECT
      organizer_id,
      COALESCE(SUM(vote_revenue), 0) AS vote_revenue,
      COALESCE(SUM(ticket_revenue), 0) AS ticket_revenue,
      COALESCE(SUM(paid_votes), 0) AS paid_votes,
      COALESCE(SUM(paid_ticket_count), 0) AS paid_ticket_count,
      COALESCE(SUM(manual_votes), 0) AS manual_votes,
      COALESCE(SUM(vote_platform_fee_deducted), 0) AS vote_fee,
      COALESCE(SUM(ticket_platform_fee_deducted), 0) AS ticket_fee
    FROM organizer_event_earnings
    GROUP BY organizer_id
  ) subq
  WHERE ow.organizer_id = subq.organizer_id;
END;
$$;

-- -----------------------------------------------------------------------------
-- 2. Update the payments trigger: accept every confirmed status and store the
--    canonical organizer user id in the ledger.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_capture_admin_revenue_transaction()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
  v_vote_type TEXT;
  v_vote_amount NUMERIC;
  v_ticketing_commission_percent NUMERIC;
  v_default_platform_fee_percent NUMERIC;
  v_paystack_fee_percent NUMERIC;
  v_nalo_fee_percent NUMERIC;
  v_platform_fee_percent NUMERIC;
  v_provider_fee_percent NUMERIC;
  v_gross_amount NUMERIC;
  v_platform_fee_amount NUMERIC;
  v_provider_fee_amount NUMERIC;
  v_event_title TEXT;
  v_organizer_id UUID;
  v_canonical_organizer_id UUID;
  v_payment_context TEXT;
  v_provider TEXT;
BEGIN
  IF NEW.status NOT IN ('processed', 'success', 'paid', 'completed', 'successful', 'succeeded') THEN
    RETURN NEW;
  END IF;

  -- payment_context is not always persisted; fall back to the issued ticket /
  -- vote linkage so older rows are still classified correctly.
  v_payment_context := LOWER(COALESCE(NEW.payment_context, ''));
  IF v_payment_context = '' THEN
    IF NEW.ticket_id IS NOT NULL
       OR COALESCE(NEW.metadata ->> 'paymentFor', '') = 'ticket'
       OR NEW.metadata ->> 'ticketId' IS NOT NULL THEN
      v_payment_context := 'ticket';
    ELSE
      v_payment_context := 'vote';
    END IF;
  END IF;

  IF v_payment_context = 'vote' AND NEW.vote_id IS NULL THEN
    RETURN NEW;
  END IF;

  IF v_payment_context = 'ticket'
     AND NEW.ticket_id IS NULL
     AND NEW.metadata ->> 'ticketId' IS NULL THEN
    RETURN NEW;
  END IF;

  IF v_payment_context = 'vote' THEN
    SELECT vote_type, COALESCE(amount_paid, 0)
    INTO v_vote_type, v_vote_amount
    FROM votes
    WHERE id::text = NEW.vote_id;
  ELSE
    v_vote_type := 'paid';
    v_vote_amount := COALESCE(NEW.amount, 0);
  END IF;

  IF v_vote_type IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT e.title, e.organizer_id
  INTO v_event_title, v_organizer_id
  FROM events e
  WHERE e.id::TEXT = NEW.event_id;

  -- events.organizer_id may reference organizers.id; ledger rows must use the
  -- auth user id so they join cleanly with organizer_wallets.
  IF v_organizer_id IS NOT NULL THEN
    SELECT o.user_id
    INTO v_canonical_organizer_id
    FROM organizers o
    WHERE o.id = v_organizer_id
    LIMIT 1;

    v_organizer_id := COALESCE(v_canonical_organizer_id, v_organizer_id);
  END IF;

  SELECT
    ticketing_commission_percent,
    platform_fee_percent,
    COALESCE(paystack_fee_percent, 1.95),
    COALESCE(nalo_fee_percent, 2.00)
  INTO
    v_ticketing_commission_percent,
    v_default_platform_fee_percent,
    v_paystack_fee_percent,
    v_nalo_fee_percent
  FROM platform_settings
  LIMIT 1;

  IF v_payment_context = 'vote' THEN
    IF v_organizer_id IS NULL THEN
      v_platform_fee_percent := COALESCE(v_default_platform_fee_percent, 10);
    ELSE
      SELECT get_effective_platform_fee_percent(v_organizer_id)
      INTO v_platform_fee_percent;
      IF v_platform_fee_percent IS NULL THEN
        v_platform_fee_percent := COALESCE(v_default_platform_fee_percent, 10);
      END IF;
    END IF;
  ELSE
    IF v_organizer_id IS NULL THEN
      v_platform_fee_percent := COALESCE(v_ticketing_commission_percent, v_default_platform_fee_percent, 10);
    ELSE
      SELECT get_effective_ticketing_fee_percent(v_organizer_id)
      INTO v_platform_fee_percent;
      IF v_platform_fee_percent IS NULL THEN
        v_platform_fee_percent := COALESCE(v_ticketing_commission_percent, v_default_platform_fee_percent, 10);
      END IF;
    END IF;
  END IF;

  v_provider := LOWER(COALESCE(NEW.provider, 'paystack'));
  v_provider_fee_percent := CASE
    WHEN v_provider = 'nalo' THEN v_nalo_fee_percent
    ELSE v_paystack_fee_percent
  END;

  v_gross_amount := COALESCE(NEW.amount, v_vote_amount, 0);

  v_platform_fee_amount := CASE
    WHEN v_gross_amount > 0 THEN (v_gross_amount * v_platform_fee_percent / 100)
    ELSE 0
  END;

  v_provider_fee_amount := CASE
    WHEN v_gross_amount > 0 THEN (v_gross_amount * v_provider_fee_percent / 100)
    ELSE 0
  END;

  INSERT INTO admin_revenue_transactions (
    payment_id,
    payment_reference,
    event_id,
    event_title,
    organizer_id,
    vote_id,
    vote_type,
    payment_context,
    payment_provider,
    gross_amount,
    platform_fee_percent,
    platform_fee_amount,
    provider_fee_amount,
    organizer_net_amount,
    processed_at
  )
  VALUES (
    NEW.id::text,
    COALESCE(NEW.reference_id, NEW.reference),
    NEW.event_id,
    v_event_title,
    v_organizer_id,
    NEW.vote_id,
    v_vote_type,
    v_payment_context,
    COALESCE(NEW.provider, 'unknown'),
    v_gross_amount,
    v_platform_fee_percent,
    v_platform_fee_amount,
    v_provider_fee_amount,
    (v_gross_amount - v_platform_fee_amount),
    COALESCE(NEW.processed_at, NEW.verified_at, NEW.updated_at, NEW.created_at, timezone('utc', now()))
  )
  ON CONFLICT (payment_id) DO NOTHING;

  RETURN NEW;
END;
$$;

-- -----------------------------------------------------------------------------
-- 3. Normalize historical rows so every ledger/earnings row uses the user id.
-- -----------------------------------------------------------------------------
UPDATE admin_revenue_transactions art
SET organizer_id = o.user_id
FROM organizers o
WHERE art.organizer_id = o.id
  AND o.user_id IS NOT NULL;

-- Per-event earnings: move non-conflicting rows to the user id first.
UPDATE organizer_event_earnings oee
SET organizer_id = o.user_id
FROM organizers o
WHERE oee.organizer_id = o.id
  AND o.user_id IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM organizer_event_earnings x
    WHERE x.organizer_id = o.user_id AND x.event_id = oee.event_id
  );

-- Drop leftover duplicate earnings rows that still use organizers.id when a
-- user-id row already exists for the same event.
DELETE FROM organizer_event_earnings oee
USING organizers o
WHERE oee.organizer_id = o.id
  AND o.user_id IS NOT NULL
  AND EXISTS (
    SELECT 1 FROM organizer_event_earnings x
    WHERE x.organizer_id = o.user_id AND x.event_id = oee.event_id
  );

-- Ensure every organizer referenced by the ledger has a wallet row under the
-- canonical user id before the wallet sync runs.
INSERT INTO organizer_wallets (organizer_id)
SELECT DISTINCT art.organizer_id
FROM admin_revenue_transactions art
WHERE art.organizer_id IS NOT NULL
  AND art.organizer_id IN (SELECT id FROM auth.users)
ON CONFLICT (organizer_id) DO NOTHING;

-- Remove wallet rows keyed by organizers.id once the user-id wallet exists.
DELETE FROM organizer_wallets ow
USING organizers o
WHERE ow.organizer_id = o.id
  AND o.user_id IS NOT NULL
  AND EXISTS (
    SELECT 1 FROM organizer_wallets x WHERE x.organizer_id = o.user_id
  );

-- -----------------------------------------------------------------------------
-- 4. Rebuild all derived accounting tables from the normalized ledger.
-- -----------------------------------------------------------------------------
SELECT recalculate_revenue_state();
SELECT sync_organizer_wallet_from_ledger();
SELECT sync_admin_platform_wallet_from_ledger();
