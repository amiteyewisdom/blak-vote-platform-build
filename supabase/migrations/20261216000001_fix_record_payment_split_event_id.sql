-- =============================================================================
-- Migration: Fix record_payment_split event lookup type mismatch
--
-- record_payment_split() looked up the event title with:
--   SELECT title INTO v_event_title FROM events WHERE id = p_event_id
-- events.id is UUID while p_event_id is TEXT. Postgres has no uuid = text
-- operator, so the function raised an error on EVERY call. The application
-- then fell back to inserting only an admin_revenue_transactions ledger row,
-- meaning organizer_event_earnings / organizer_wallets /
-- admin_platform_wallet were never updated incrementally — admin event cards
-- and wallet balances only moved when a full recalculate_revenue_state()
-- happened to run.
--
-- This re-creates the function identically except for the corrected join.
-- =============================================================================

CREATE OR REPLACE FUNCTION record_payment_split(
  p_payment_id        TEXT,
  p_payment_reference TEXT,
  p_event_id          TEXT,
  p_organizer_id      UUID,
  p_gross_amount      NUMERIC,
  p_payment_context   TEXT,
  p_fee_percent       NUMERIC,       -- nominal platform fee percent
  p_provider_fee_percent NUMERIC   DEFAULT 0,  -- provider service fee percent
  p_vote_id           TEXT          DEFAULT NULL,
  p_provider          TEXT          DEFAULT 'paystack',
  p_processed_at      TIMESTAMPTZ   DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
  v_fee_amount        NUMERIC;
  v_provider_fee_amount NUMERIC;
  v_organizer_amount  NUMERIC;
  v_event_title       TEXT;
  v_ts                TIMESTAMPTZ;
BEGIN
  IF EXISTS (
    SELECT 1 FROM admin_revenue_transactions WHERE payment_id = p_payment_id
  ) THEN
    RETURN jsonb_build_object('already_recorded', true, 'payment_id', p_payment_id);
  END IF;

  IF p_gross_amount IS NULL OR p_gross_amount <= 0 THEN
    RAISE EXCEPTION 'record_payment_split: gross_amount must be positive (got %)', p_gross_amount;
  END IF;
  IF p_payment_context NOT IN ('vote', 'ticket') THEN
    RAISE EXCEPTION 'record_payment_split: invalid payment_context "%"', p_payment_context;
  END IF;
  IF p_organizer_id IS NULL THEN
    RAISE EXCEPTION 'record_payment_split: organizer_id is required';
  END IF;

  v_fee_amount         := ROUND((p_gross_amount * GREATEST(COALESCE(p_fee_percent, 0), 0)) / 100, 2);
  v_provider_fee_amount := ROUND((p_gross_amount * GREATEST(COALESCE(p_provider_fee_percent, 0), 0)) / 100, 2);
  v_organizer_amount   := ROUND(p_gross_amount - v_fee_amount, 2);
  v_ts                 := COALESCE(p_processed_at, timezone('utc', now()));

  SELECT title INTO v_event_title FROM events WHERE id::TEXT = p_event_id LIMIT 1;

  INSERT INTO admin_revenue_transactions (
    payment_id, payment_reference, event_id, event_title, organizer_id,
    vote_id, vote_type, payment_context, payment_provider,
    gross_amount, platform_fee_percent, platform_fee_amount, provider_fee_amount, organizer_net_amount,
    processed_at
  ) VALUES (
    p_payment_id,
    p_payment_reference,
    p_event_id,
    v_event_title,
    p_organizer_id,
    CASE WHEN p_payment_context = 'vote' THEN p_vote_id ELSE NULL END,
    'paid',
    p_payment_context,
    COALESCE(NULLIF(TRIM(p_provider), ''), 'paystack'),
    ROUND(p_gross_amount, 2),
    ROUND(COALESCE(p_fee_percent, 0), 2),
    v_fee_amount,
    v_provider_fee_amount,
    v_organizer_amount,
    v_ts
  )
  ON CONFLICT (payment_id) DO NOTHING;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('already_recorded', true, 'payment_id', p_payment_id);
  END IF;

  INSERT INTO organizer_wallets (
    organizer_id,
    total_revenue,
    vote_revenue,         ticket_revenue,
    total_paid_votes,     paid_ticket_count,
    manual_votes,
    vote_platform_fees_deducted,
    ticket_platform_fees_deducted,
    platform_fees_deducted,
    net_balance,
    voting_earnings,      ticket_earnings,      total_earnings,
    withdrawable_balance,
    pending_balance,      total_withdrawn,
    transferable_balance,
    last_updated
  ) VALUES (
    p_organizer_id,
    p_gross_amount,
    CASE WHEN p_payment_context = 'vote'   THEN p_gross_amount      ELSE 0 END,
    CASE WHEN p_payment_context = 'ticket' THEN p_gross_amount      ELSE 0 END,
    CASE WHEN p_payment_context = 'vote'   THEN 1                   ELSE 0 END,
    CASE WHEN p_payment_context = 'ticket' THEN 1                   ELSE 0 END,
    0,
    CASE WHEN p_payment_context = 'vote'   THEN v_fee_amount        ELSE 0 END,
    CASE WHEN p_payment_context = 'ticket' THEN v_fee_amount        ELSE 0 END,
    v_fee_amount,
    v_organizer_amount,
    CASE WHEN p_payment_context = 'vote'   THEN v_organizer_amount  ELSE 0 END,
    CASE WHEN p_payment_context = 'ticket' THEN v_organizer_amount  ELSE 0 END,
    v_organizer_amount,
    v_organizer_amount,
    0,
    0,
    0,
    v_ts
  )
  ON CONFLICT (organizer_id) DO UPDATE SET
    total_revenue     = organizer_wallets.total_revenue     + p_gross_amount,
    vote_revenue      = organizer_wallets.vote_revenue
                        + CASE WHEN p_payment_context = 'vote'   THEN p_gross_amount ELSE 0 END,
    ticket_revenue    = organizer_wallets.ticket_revenue
                        + CASE WHEN p_payment_context = 'ticket' THEN p_gross_amount ELSE 0 END,
    total_paid_votes  = organizer_wallets.total_paid_votes
                        + CASE WHEN p_payment_context = 'vote'   THEN 1 ELSE 0 END,
    paid_ticket_count = organizer_wallets.paid_ticket_count
                        + CASE WHEN p_payment_context = 'ticket' THEN 1 ELSE 0 END,
    vote_platform_fees_deducted   = organizer_wallets.vote_platform_fees_deducted
                        + CASE WHEN p_payment_context = 'vote'   THEN v_fee_amount ELSE 0 END,
    ticket_platform_fees_deducted = organizer_wallets.ticket_platform_fees_deducted
                        + CASE WHEN p_payment_context = 'ticket' THEN v_fee_amount ELSE 0 END,
    platform_fees_deducted = organizer_wallets.platform_fees_deducted + v_fee_amount,
    net_balance            = organizer_wallets.net_balance + v_organizer_amount,
    voting_earnings          = organizer_wallets.voting_earnings
                        + CASE WHEN p_payment_context = 'vote'   THEN v_organizer_amount ELSE 0 END,
    ticket_earnings          = organizer_wallets.ticket_earnings
                        + CASE WHEN p_payment_context = 'ticket' THEN v_organizer_amount ELSE 0 END,
    total_earnings           = organizer_wallets.total_earnings + v_organizer_amount,
    withdrawable_balance     = organizer_wallets.withdrawable_balance + v_organizer_amount,
    last_updated             = v_ts;

  INSERT INTO organizer_event_earnings (
    organizer_id, event_id, total_votes, paid_votes, free_votes, manual_votes,
    paid_ticket_count,
    vote_revenue, ticket_revenue, total_revenue,
    vote_platform_fee_deducted, ticket_platform_fee_deducted, platform_fee_deducted,
    provider_fee_deducted,
    vote_net_earnings, ticket_net_earnings, net_earnings,
    withdrawn_vote_revenue, withdrawn_ticket_revenue,
    updated_at
  )
  VALUES (
    p_organizer_id,
    p_event_id,
    CASE WHEN p_payment_context = 'vote'   THEN 1 ELSE 0 END,
    CASE WHEN p_payment_context = 'vote'   THEN 1 ELSE 0 END,
    0,
    0,
    CASE WHEN p_payment_context = 'ticket' THEN 1 ELSE 0 END,
    CASE WHEN p_payment_context = 'vote'   THEN p_gross_amount ELSE 0 END,
    CASE WHEN p_payment_context = 'ticket' THEN p_gross_amount ELSE 0 END,
    p_gross_amount,
    CASE WHEN p_payment_context = 'vote'   THEN v_fee_amount ELSE 0 END,
    CASE WHEN p_payment_context = 'ticket' THEN v_fee_amount ELSE 0 END,
    v_fee_amount,
    v_provider_fee_amount,
    CASE WHEN p_payment_context = 'vote'   THEN v_organizer_amount ELSE 0 END,
    CASE WHEN p_payment_context = 'ticket' THEN v_organizer_amount ELSE 0 END,
    v_organizer_amount,
    0,
    0,
    v_ts
  )
  ON CONFLICT (organizer_id, event_id) DO UPDATE SET
    total_votes            = organizer_event_earnings.total_votes
                           + CASE WHEN p_payment_context = 'vote' THEN 1 ELSE 0 END,
    paid_votes             = organizer_event_earnings.paid_votes
                           + CASE WHEN p_payment_context = 'vote' THEN 1 ELSE 0 END,
    paid_ticket_count      = organizer_event_earnings.paid_ticket_count
                           + CASE WHEN p_payment_context = 'ticket' THEN 1 ELSE 0 END,
    vote_revenue           = organizer_event_earnings.vote_revenue
                           + CASE WHEN p_payment_context = 'vote'   THEN p_gross_amount ELSE 0 END,
    ticket_revenue         = organizer_event_earnings.ticket_revenue
                           + CASE WHEN p_payment_context = 'ticket' THEN p_gross_amount ELSE 0 END,
    total_revenue          = organizer_event_earnings.total_revenue + p_gross_amount,
    vote_platform_fee_deducted   = organizer_event_earnings.vote_platform_fee_deducted
                           + CASE WHEN p_payment_context = 'vote'   THEN v_fee_amount ELSE 0 END,
    ticket_platform_fee_deducted = organizer_event_earnings.ticket_platform_fee_deducted
                           + CASE WHEN p_payment_context = 'ticket' THEN v_fee_amount ELSE 0 END,
    platform_fee_deducted  = organizer_event_earnings.platform_fee_deducted + v_fee_amount,
    provider_fee_deducted  = organizer_event_earnings.provider_fee_deducted + v_provider_fee_amount,
    vote_net_earnings        = organizer_event_earnings.vote_net_earnings
                           + CASE WHEN p_payment_context = 'vote'   THEN v_organizer_amount ELSE 0 END,
    ticket_net_earnings      = organizer_event_earnings.ticket_net_earnings
                           + CASE WHEN p_payment_context = 'ticket' THEN v_organizer_amount ELSE 0 END,
    net_earnings           = organizer_event_earnings.net_earnings + v_organizer_amount,
    updated_at             = v_ts;

  -- Also credit the platform wallet with the full platform fee (not net of provider).
  INSERT INTO admin_platform_wallet (id, platform_voting_earnings, platform_ticket_earnings, total_platform_earnings, last_updated)
  VALUES (1, 0, 0, 0, v_ts)
  ON CONFLICT (id) DO NOTHING;

  UPDATE admin_platform_wallet
  SET
    platform_voting_earnings   = platform_voting_earnings
                                 + CASE WHEN p_payment_context = 'vote'   THEN v_fee_amount ELSE 0 END,
    platform_ticket_earnings   = platform_ticket_earnings
                                 + CASE WHEN p_payment_context = 'ticket' THEN v_fee_amount ELSE 0 END,
    total_platform_earnings      = total_platform_earnings + v_fee_amount,
    last_updated                 = v_ts
  WHERE id = 1;

  RETURN jsonb_build_object(
    'success', true,
    'payment_id', p_payment_id,
    'platform_fee_amount', v_fee_amount,
    'provider_fee_amount', v_provider_fee_amount,
    'organizer_net_amount', v_organizer_amount
  );
END;
$$;

-- Rebuild derived tables so payments that fell back to ledger-only inserts
-- (including your two test votes) are reflected everywhere immediately.
SELECT recalculate_revenue_state();
SELECT sync_organizer_wallet_from_ledger();
SELECT sync_admin_platform_wallet_from_ledger();
