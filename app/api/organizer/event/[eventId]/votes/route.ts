import { NextResponse } from 'next/server'
import { createClient } from '@/lib/supabase/server'
import { ensureEventOwnedByOrganizer, requireRole } from '@/lib/api-auth'
import { getSupabaseAdminClient } from '@/lib/server-security'
import { fetchAllRows } from '@/lib/supabase/fetch-all'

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

  const { data: eventById } = await adminSupabase
    .from('events')
    .select('id, organizer_id')
    .eq('id', eventId)
    .maybeSingle()

  let eventData = eventById

  if (!eventData) {
    const { data: byCode } = await adminSupabase
      .from('events')
      .select('id, organizer_id')
      .or(`short_code.eq.${eventId},event_code.eq.${eventId}`)
      .maybeSingle()
    eventData = byCode || null
  }

  if (!eventData) {
    return NextResponse.json({ error: 'Event not found' }, { status: 404 })
  }

  const resolvedEventId = String(eventData.id || '')

  const ownershipError = await ensureEventOwnedByOrganizer(adminSupabase, resolvedEventId, auth.userId)
  if (ownershipError) {
    return ownershipError
  }

  let votes: any[]
  try {
    // PostgREST caps responses at ~1000 rows; page through the full list.
    votes = await fetchAllRows<any>((from, to) =>
      adminSupabase
        .from('votes')
        .select(`
          *,
          nominations (nominee_name)
        `)
        .eq('event_id', resolvedEventId)
        .order('created_at', { ascending: false })
        .range(from, to)
    )
  } catch (err: any) {
    return NextResponse.json({ error: err?.message || 'Failed to fetch votes' }, { status: 500 })
  }

  return NextResponse.json({ votes: votes || [] })
}
