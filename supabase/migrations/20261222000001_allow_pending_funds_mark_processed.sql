-- =============================================================================
-- Migration: Allow pending_funds withdrawals to be marked processed
--
-- Issue:
--   Payouts are now handled manually by the admin (money is sent outside
--   Paystack). mark_organizer_withdrawal_processed() only accepted
--   'pending'/'approved', so a withdrawal stuck at 'pending_funds' (Paystack
--   balance was insufficient on an earlier automated attempt) could never be
--   closed out — neither the cron nor the "Mark as processed" button worked.
--
-- Fix:
--   Accept 'pending_funds' as a valid source status. Bookkeeping is identical:
--   status -> processed, processed_at set, pending_balance released.
-- =============================================================================

CREATE OR REPLACE FUNCTION mark_organizer_withdrawal_processed(
  p_withdrawal_id BIGINT,
  p_payout_ref    TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
  v_row organizer_withdrawals%ROWTYPE;
BEGIN
  SELECT * INTO v_row
  FROM   organizer_withdrawals
  WHERE  id = p_withdrawal_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Withdrawal % not found', p_withdrawal_id;
  END IF;

  IF v_row.status NOT IN ('pending', 'approved', 'pending_funds') THEN
    RAISE EXCEPTION
      'Cannot mark withdrawal % as processed — current status is "%"',
      p_withdrawal_id, v_row.status;
  END IF;

  UPDATE organizer_withdrawals SET
    status           = 'processed',
    processed_at     = timezone('utc', now()),
    payout_reference = COALESCE(p_payout_ref, payout_reference),
    updated_at       = timezone('utc', now())
  WHERE id = p_withdrawal_id;

  -- Release from pending_balance (withdrawable was already reduced on creation).
  UPDATE organizer_wallets SET
    pending_balance = GREATEST(pending_balance - v_row.amount_requested, 0),
    last_updated    = timezone('utc', now())
  WHERE organizer_id = v_row.organizer_id;

  RETURN jsonb_build_object(
    'processed',     true,
    'withdrawal_id', p_withdrawal_id,
    'amount',        v_row.amount_requested,
    'payout_ref',    p_payout_ref
  );
END;
$$;
