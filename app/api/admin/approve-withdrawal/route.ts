import { NextResponse } from "next/server"
import { createClient } from "@/lib/supabase/server"
import { requireRole } from "@/lib/api-auth"
import { getSupabaseAdminClient } from "@/lib/server-security"
import { sendWithdrawalApprovalEmail } from '@/lib/organizer-wallet'

export async function POST(req: Request) {
  const supabase = await createClient()

  const auth = await requireRole(supabase, ["admin"])
  if (!auth.ok) {
    return auth.response
  }

  const body = await req.json().catch(() => ({}))
  const withdrawalId = body.withdrawalId
  const adminNote = typeof body.adminNote === 'string' ? body.adminNote.trim() : ''

  if (!withdrawalId) {
    return NextResponse.json({ error: "Missing withdrawalId" }, { status: 400 })
  }

  const { data: withdrawal, error: withdrawalError } = await supabase
    .from("organizer_withdrawals")
    .select("*")
    .eq("id", withdrawalId)
    .single()

  if (withdrawalError || !withdrawal) {
    return NextResponse.json({ error: "Withdrawal not found" }, { status: 404 })
  }

  if (withdrawal.status !== "pending") {
    return NextResponse.json({ error: "Invalid state" }, { status: 400 })
  }

  const { error: updateError } = await supabase
    .from("organizer_withdrawals")
    .update({
      status: "approved",
      approved_at: new Date().toISOString(),
      admin_note: adminNote || withdrawal.admin_note || null,
    })
    .eq("id", withdrawalId)

  if (updateError) {
    return NextResponse.json({ error: updateError.message }, { status: 400 })
  }

  // Payouts are settled manually by the admin — approving marks the withdrawal
  // processed immediately (releases pending_balance) with no Paystack transfer.
  const adminSupabase = getSupabaseAdminClient()
  const { error: rpcError } = await adminSupabase.rpc('mark_organizer_withdrawal_processed', {
    p_withdrawal_id: Number(withdrawalId),
    p_payout_ref:    null,
  })

  if (rpcError) {
    const msg = String(rpcError.message || '').toLowerCase()
    const isMissing = msg.includes('function') || msg.includes('does not exist')

    if (!isMissing) {
      return NextResponse.json({ error: rpcError.message }, { status: 400 })
    }

    // Migration not deployed — fall back to direct update.
    const { error: fallbackError } = await supabase
      .from("organizer_withdrawals")
      .update({
        status: "processed",
        processed_at: new Date().toISOString(),
      })
      .eq("id", withdrawalId)

    if (fallbackError) {
      return NextResponse.json({ error: fallbackError.message }, { status: 400 })
    }
  }

  // Send approval email to organizer
  try {
    const { data: user } = await adminSupabase
      .from('users')
      .select('email, first_name, last_name')
      .eq('id', withdrawal.organizer_id)
      .maybeSingle()

    if (user) {
      const organizerName = [user.first_name, user.last_name].filter(Boolean).join(' ') || 'Organizer'
      void sendWithdrawalApprovalEmail(user.email, organizerName, {
        amount_requested: withdrawal.amount_requested,
        net_amount: withdrawal.net_amount,
        platform_fee_percent: withdrawal.platform_fee_percent,
        platform_fee_amount: withdrawal.platform_fee_amount,
        method: withdrawal.method,
        account_details: withdrawal.account_details,
      })
    }
  } catch (emailError) {
    console.error('Failed to send withdrawal approval email:', emailError)
  }

  return NextResponse.json({ success: true, payoutStatus: 'processed', message: 'Withdrawal approved and marked as processed.' })
}
