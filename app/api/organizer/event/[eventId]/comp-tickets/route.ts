import { NextResponse } from 'next/server'
import { createClient } from '@/lib/supabase/server'
import { ensureEventOwnedByOrganizer, requireRole } from '@/lib/api-auth'
import { getSupabaseAdminClient } from '@/lib/server-security'

// Comp tickets reuse ticket_type='free' (the column is CHECK-constrained to
// 'free'/'paid'); they are identified by the COMP- payment_reference prefix.
const COMP_REFERENCE_PREFIX = 'COMP-'
const MAX_COMP_QUANTITY = 500

function generateTicketCode() {
  return crypto.randomUUID().replace(/-/g, '').toUpperCase().slice(0, 6)
}

async function authorize(req: Request, eventId: string) {
  const sessionClient = await createClient()
  const auth = await requireRole(sessionClient, ['organizer', 'admin'])
  if (!auth.ok) {
    return { error: auth.response }
  }

  const adminSupabase = getSupabaseAdminClient()

  // Admins can comp tickets for any event; organizers only their own.
  if (auth.role !== 'admin') {
    const ownershipError = await ensureEventOwnedByOrganizer(adminSupabase, eventId, auth.userId)
    if (ownershipError) {
      return { error: ownershipError }
    }
  }

  return { auth, adminSupabase }
}

export async function GET(
  req: Request,
  { params }: { params: Promise<{ eventId: string }> }
) {
  const { eventId } = await params
  if (!eventId) {
    return NextResponse.json({ error: 'Missing eventId' }, { status: 400 })
  }

  const ctx = await authorize(req, eventId)
  if ('error' in ctx) {
    return ctx.error
  }

  const { data, error } = await ctx.adminSupabase!
    .from('tickets')
    .select('id, ticket_code, name, buyer_name, buyer_phone, buyer_email, status, usage_status, payment_reference, created_at')
    .eq('event_id', eventId)
    .eq('ticket_kind', 'issued')
    .like('payment_reference', `${COMP_REFERENCE_PREFIX}%`)
    .order('created_at', { ascending: false })
    .limit(200)

  if (error) {
    return NextResponse.json({ error: error.message }, { status: 500 })
  }

  return NextResponse.json({ compTickets: data || [] })
}

export async function POST(
  req: Request,
  { params }: { params: Promise<{ eventId: string }> }
) {
  const { eventId } = await params
  if (!eventId) {
    return NextResponse.json({ error: 'Missing eventId' }, { status: 400 })
  }

  const ctx = await authorize(req, eventId)
  if ('error' in ctx) {
    return ctx.error
  }
  const adminSupabase = ctx.adminSupabase!

  const body = await req.json().catch(() => ({}))
  const planId = String(body.planId || '').trim()
  const quantity = Math.floor(Number(body.quantity))
  const recipientName = typeof body.recipientName === 'string' ? body.recipientName.trim() : ''
  const recipientPhone = typeof body.recipientPhone === 'string' ? body.recipientPhone.trim() : ''
  const recipientEmail = typeof body.recipientEmail === 'string' ? body.recipientEmail.trim() : ''

  if (!planId) {
    return NextResponse.json({ error: 'Missing planId' }, { status: 400 })
  }
  if (!Number.isFinite(quantity) || quantity < 1 || quantity > MAX_COMP_QUANTITY) {
    return NextResponse.json({ error: `Quantity must be between 1 and ${MAX_COMP_QUANTITY}` }, { status: 400 })
  }

  const { data: plan, error: planError } = await adminSupabase
    .from('tickets')
    .select('id, event_id, name, price, admin_fee, quantity, sold_count, reserved_count, ticket_kind, ticket_type')
    .eq('id', planId)
    .maybeSingle()

  if (planError || !plan) {
    return NextResponse.json({ error: 'Ticket plan not found' }, { status: 404 })
  }
  if (String(plan.event_id) !== String(eventId)) {
    return NextResponse.json({ error: 'Plan does not belong to this event' }, { status: 400 })
  }
  if (String(plan.ticket_kind || 'issued') !== 'plan') {
    return NextResponse.json({ error: 'Only ticket plans can issue comp tickets' }, { status: 400 })
  }

  const batchReference = `${COMP_REFERENCE_PREFIX}${Date.now().toString(36).toUpperCase()}-${Math.random().toString(36).slice(2, 6).toUpperCase()}`
  const nowIso = new Date().toISOString()

  // Reserve inventory with an optimistic sold_count bump, retrying on
  // concurrent modifications — same pattern as paid issuance.
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const { data: freshPlan } = await adminSupabase
      .from('tickets')
      .select('quantity, sold_count, reserved_count')
      .eq('id', plan.id)
      .maybeSingle()

    if (!freshPlan) {
      return NextResponse.json({ error: 'Ticket plan not found' }, { status: 404 })
    }

    const totalQuantity = Math.max(1, Number(freshPlan.quantity || 1))
    const soldCount = Math.max(0, Number(freshPlan.sold_count || 0))
    const reservedCount = Math.max(0, Number(freshPlan.reserved_count || 0))
    const available = Math.max(totalQuantity - soldCount - reservedCount, 0)

    if (available < quantity) {
      return NextResponse.json(
        { error: `Only ${available} ticket${available === 1 ? '' : 's'} remaining on this plan` },
        { status: 400 }
      )
    }

    const { data: updatedPlan, error: updateError } = await adminSupabase
      .from('tickets')
      .update({ sold_count: soldCount + quantity, updated_at: nowIso })
      .eq('id', plan.id)
      .eq('sold_count', soldCount)
      .select('id')
      .maybeSingle()

    if (updateError || !updatedPlan) {
      continue
    }

    const issuedRows = Array.from({ length: quantity }, () => ({
      event_id: plan.event_id,
      parent_ticket_id: plan.id,
      ticket_kind: 'issued',
      ticket_type: 'free',
      name: plan.name,
      price: 0,
      quantity: 1,
      admin_fee: 0,
      ticket_code: generateTicketCode(),
      status: 'valid',
      usage_status: 'unused',
      payment_reference: batchReference,
      buyer_name: recipientName || 'Comp guest',
      buyer_email: recipientEmail || null,
      buyer_phone: recipientPhone || null,
      purchased_at: nowIso,
      created_at: nowIso,
      updated_at: nowIso,
    }))

    const { data: issuedTickets, error: issuedError } = await adminSupabase
      .from('tickets')
      .insert(issuedRows)
      .select('id, ticket_code')

    if (issuedError || !issuedTickets || issuedTickets.length !== quantity) {
      // Roll back the inventory bump so sold_count isn't inflated.
      await adminSupabase
        .from('tickets')
        .update({ sold_count: soldCount, updated_at: nowIso })
        .eq('id', plan.id)

      if (attempt === 2) {
        return NextResponse.json(
          { error: issuedError?.message || 'Unable to issue comp tickets' },
          { status: 500 }
        )
      }
      continue
    }

    return NextResponse.json({
      success: true,
      batchReference,
      issuedCount: issuedTickets.length,
      tickets: issuedTickets.map((row) => ({ ticket_id: row.id, ticket_code: row.ticket_code })),
    })
  }

  return NextResponse.json({ error: 'Ticket inventory changed during request. Please retry.' }, { status: 409 })
}
