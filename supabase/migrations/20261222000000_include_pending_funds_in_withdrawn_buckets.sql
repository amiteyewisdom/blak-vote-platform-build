-- =============================================================================
-- Migration: Include pending_funds withdrawals in per-event withdrawn buckets
--
-- Issue:
--   recalculate_revenue_state() rebuilds organizer_event_earnings.withdrawn_*
--   from organizer_withdrawals, but its status filter was
--   ('pending', 'approved', 'processed') — 'pending_funds' was missing.
--   pending_funds means the payout was attempted but Paystack balance was
--   insufficient; the funds are still committed. Because the function resets
--   all withdrawn buckets before recomputing, any recalc (e.g. the admin
--   reconcile endpoint) silently restored the available balance for a
--   pending_funds withdrawal, so both the admin event card and the organizer
--   event card showed money that was already spoken for.
--
-- Fix:
--   1. Re-create recalculate_revenue_state() counting 'pending_funds' as a
--      committed withdrawal alongside pending/approved/processed.
--   2. Run it once so existing pending_funds withdrawals are deducted again.
-- =============================================================================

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
    -- 'pending_funds' = payout attempted but provider balance insufficient;
    -- funds are still committed and must keep the balance deducted.
    WHERE status IN ('pending', 'approved', 'pending_funds', 'processed')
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

-- Rebuild all derived accounting tables so the pending_funds withdrawal
-- (e.g. id 28) is deducted from withdrawn_* immediately.
SELECT recalculate_revenue_state();
