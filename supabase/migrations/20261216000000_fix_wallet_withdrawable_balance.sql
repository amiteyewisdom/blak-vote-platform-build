-- =============================================================================
-- Migration: Fix organizer_wallets.withdrawable_balance
--
-- sync_organizer_wallet_from_ledger() computed:
--   withdrawable_balance = net_balance + transferable_balance - pending_balance
--
-- net_balance is LIFETIME net earnings from the ledger and is never reduced by
-- withdrawals, so withdrawable_balance ignored money already paid out
-- (total_withdrawn). It must subtract every non-cancelled/non-rejected
-- withdrawal — total_withdrawn already includes pending + approved, so
-- subtracting pending_balance as well would double-count.
-- =============================================================================

CREATE OR REPLACE FUNCTION sync_organizer_wallet_from_ledger()
RETURNS TABLE(
  organizer_id         UUID,
  voting_earnings      NUMERIC,
  ticket_earnings      NUMERIC,
  withdrawable_balance NUMERIC
)
LANGUAGE sql
AS $$
  WITH revenue_agg AS (
    SELECT
      art.organizer_id,
      COALESCE(SUM(art.gross_amount),                                                          0) AS total_revenue,
      COALESCE(SUM(CASE WHEN art.payment_context = 'vote'   THEN art.gross_amount       ELSE 0 END), 0) AS vote_revenue,
      COALESCE(SUM(CASE WHEN art.payment_context = 'ticket' THEN art.gross_amount       ELSE 0 END), 0) AS ticket_revenue,
      COALESCE(SUM(art.platform_fee_amount),                                              0) AS platform_fees_deducted,
      COALESCE(SUM(CASE WHEN art.payment_context = 'vote'   THEN art.platform_fee_amount ELSE 0 END), 0) AS vote_fees,
      COALESCE(SUM(CASE WHEN art.payment_context = 'ticket' THEN art.platform_fee_amount ELSE 0 END), 0) AS ticket_fees,
      COALESCE(SUM(art.organizer_net_amount),                                             0) AS net_balance,
      COALESCE(SUM(CASE WHEN art.payment_context = 'vote'   THEN art.organizer_net_amount ELSE 0 END), 0) AS voting_earnings,
      COALESCE(SUM(CASE WHEN art.payment_context = 'ticket' THEN art.organizer_net_amount ELSE 0 END), 0) AS ticket_earnings,
      COUNT(CASE WHEN art.payment_context = 'vote'   THEN 1 END)::BIGINT AS total_paid_votes,
      COUNT(CASE WHEN art.payment_context = 'ticket' THEN 1 END)::BIGINT AS paid_ticket_count
    FROM admin_revenue_transactions art
    WHERE art.organizer_id IS NOT NULL
    GROUP BY art.organizer_id
  ),
  withdrawal_agg AS (
    SELECT
      ow.organizer_id,
      COALESCE(SUM(CASE WHEN ow.status IN ('pending', 'approved')
                        THEN ow.amount_requested ELSE 0 END), 0) AS pending_balance,
      COALESCE(SUM(CASE WHEN ow.status NOT IN ('cancelled', 'rejected')
                        THEN ow.amount_requested ELSE 0 END), 0) AS total_withdrawn
    FROM organizer_withdrawals ow
    GROUP BY ow.organizer_id
  ),
  transferable AS (
    SELECT organizer_id, COALESCE(transferable_balance, 0) AS transferable_balance
    FROM organizer_wallets
  )
  UPDATE organizer_wallets ow
  SET
    total_revenue                 = COALESCE(ra.total_revenue,          0),
    vote_revenue                  = COALESCE(ra.vote_revenue,           0),
    ticket_revenue                = COALESCE(ra.ticket_revenue,         0),
    platform_fees_deducted        = COALESCE(ra.platform_fees_deducted, 0),
    vote_platform_fees_deducted   = COALESCE(ra.vote_fees,              0),
    ticket_platform_fees_deducted = COALESCE(ra.ticket_fees,            0),
    net_balance                   = COALESCE(ra.net_balance,            0),
    voting_earnings               = COALESCE(ra.voting_earnings,        0),
    ticket_earnings               = COALESCE(ra.ticket_earnings,        0),
    total_earnings                = COALESCE(ra.net_balance,            0),
    total_paid_votes              = COALESCE(ra.total_paid_votes,       0),
    paid_ticket_count             = COALESCE(ra.paid_ticket_count,      0),
    pending_balance               = COALESCE(wa.pending_balance,        0),
    total_withdrawn               = COALESCE(wa.total_withdrawn,        0),
    withdrawable_balance          = GREATEST(
                                      COALESCE(ra.net_balance, 0)
                                      + COALESCE(tr.transferable_balance, 0)
                                      - COALESCE(wa.total_withdrawn, 0),
                                      0
                                    ),
    last_updated                  = timezone('utc', now())
  FROM revenue_agg ra
  LEFT JOIN withdrawal_agg wa ON wa.organizer_id = ra.organizer_id
  LEFT JOIN transferable   tr ON tr.organizer_id = ra.organizer_id
  WHERE ow.organizer_id = ra.organizer_id
  RETURNING ow.organizer_id, ow.voting_earnings, ow.ticket_earnings, ow.withdrawable_balance;
$$;

-- Rebuild wallet balances with the corrected formula.
SELECT sync_organizer_wallet_from_ledger();
