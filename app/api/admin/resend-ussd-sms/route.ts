import { NextRequest, NextResponse } from 'next/server'
import { createClient } from '@/lib/supabase/server'
import { requireRole } from '@/lib/api-auth'
import { getSupabaseAdminClient } from '@/lib/server-security'
import { notifyUssdPaymentSms } from '@/lib/ussd-sms'

/**
 * POST /api/admin/resend-ussd-sms
 *
 * Admin-only recovery endpoint: resends the USSD payment SMS (ticket codes /
 * vote confirmation) for a USSD-* payment reference. Useful when the SMS
 * failed or was never triggered (e.g. payment confirmed via verify polling
 * before the notification was moved into paymentService.handleSuccess).
 */
export async function POST(request: NextRequest) {
  try {
    const supabase = await createClient()
    const auth = await requireRole(supabase, ['admin'])

    if (!auth.ok) {
      return auth.response
    }

    const body = await request.json().catch(() => ({}))
    const reference = String(body.reference ?? '').trim()

    if (!reference) {
      return NextResponse.json({ error: 'Missing payment reference' }, { status: 400 })
    }

    if (!reference.toUpperCase().startsWith('USSD-')) {
      return NextResponse.json({ error: 'Only USSD payment references are supported' }, { status: 400 })
    }

    const adminSupabase = getSupabaseAdminClient()
    const { data: payment, error: paymentError } = await adminSupabase
      .from('payments')
      .select('reference, amount, payment_context, event_id, status')
      .eq('reference', reference)
      .maybeSingle()

    if (paymentError) {
      return NextResponse.json({ error: paymentError.message }, { status: 500 })
    }

    if (!payment) {
      return NextResponse.json({ error: 'Payment not found' }, { status: 404 })
    }

    const context = String(payment.payment_context || '').toLowerCase()
    if (!['vote', 'ticket'].includes(context)) {
      return NextResponse.json({ error: `Unsupported payment context: ${context || 'unknown'}` }, { status: 400 })
    }

    await notifyUssdPaymentSms({
      reference,
      amountPaid: Number(payment.amount || 0),
      resultBody: {
        resource: context as 'vote' | 'ticket',
        eventId: payment.event_id ? String(payment.event_id) : undefined,
      },
    })

    return NextResponse.json({ success: true, reference, context })
  } catch (error) {
    const message = error instanceof Error ? error.message : 'Failed to resend USSD SMS'
    console.error('[admin/resend-ussd-sms]', message)
    return NextResponse.json({ error: message }, { status: 500 })
  }
}
