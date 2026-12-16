import { NextResponse } from 'next/server'
import { createClient } from '@/lib/supabase/server'
import { ensureEventOwnedByOrganizer, requireRole } from '@/lib/api-auth'
import { getSupabaseAdminClient } from '@/lib/server-security'

export async function GET(
  _req: Request,
  { params }: { params: Promise<{ eventId: string }> }
) {
  const sessionClient = await createClient()

  const auth = await requireRole(sessionClient, ['organizer'])
  if (!auth.ok) {
    return auth.response
  }

  const { eventId } = await params

  if (!eventId) {
    return NextResponse.json({ error: 'Missing eventId' }, { status: 400 })
  }

  const adminSupabase = getSupabaseAdminClient()

  let { data: eventData, error } = await adminSupabase
    .from('events')
    .select('*')
    .eq('id', eventId)
    .single()

  if (!eventData && !error) {
    const { data: byCode } = await adminSupabase
      .from('events')
      .select('*')
      .or(`short_code.eq.${eventId},event_code.eq.${eventId}`)
      .single()
    eventData = byCode || null
  }

  if (error || !eventData) {
    return NextResponse.json({ error: 'Event not found' }, { status: 404 })
  }

  const resolvedEventId = String(eventData.id || '')

  const ownershipError = await ensureEventOwnedByOrganizer(adminSupabase, resolvedEventId, auth.userId)
  if (ownershipError) {
    return ownershipError
  }

  const { data: earningsRows } = await adminSupabase
    .from('organizer_event_earnings')
    .select('total_votes,paid_votes,free_votes,manual_votes,paid_ticket_count,vote_revenue,ticket_revenue,total_revenue,platform_fee_percent,vote_platform_fee_deducted,ticket_platform_fee_deducted,platform_fee_deducted,provider_fee_deducted,net_earnings,vote_net_earnings,ticket_net_earnings,withdrawn_vote_revenue,withdrawn_ticket_revenue,updated_at')
    .eq('event_id', resolvedEventId)
    .order('updated_at', { ascending: false })
    .limit(1)

  // organizer_event_earnings can contain more than one row per event when
  // organizer_id was recorded in different forms (user id vs organizers.id);
  // take the most recently updated row instead of erroring on maybeSingle().
  const earnings = earningsRows?.[0]
  const grossRevenue = Number(earnings?.total_revenue ?? eventData.total_revenue ?? 0)
  const netRevenue = Number(earnings?.net_earnings ?? grossRevenue)

  const event = {
    ...eventData,
    total_revenue: grossRevenue,
    gross_revenue: grossRevenue,
    net_earnings: netRevenue,
    vote_revenue: Number(earnings?.vote_revenue ?? 0),
    ticket_revenue: Number(earnings?.ticket_revenue ?? 0),
    paid_ticket_count: Number(earnings?.paid_ticket_count ?? 0),
    platform_fee_deducted: Number(earnings?.platform_fee_deducted ?? 0),
    provider_fee_deducted: Number(earnings?.provider_fee_deducted ?? 0),
    withdrawn_vote_revenue: Number(earnings?.withdrawn_vote_revenue ?? 0),
    withdrawn_ticket_revenue: Number(earnings?.withdrawn_ticket_revenue ?? 0),
  }

  return NextResponse.json({ event })
}