import { NextResponse } from "next/server"
import { createClient } from "@supabase/supabase-js"
import { createClient as createServerClient } from "@/lib/supabase/server"
import { requireRole } from "@/lib/api-auth"
import { fetchAllRows } from "@/lib/supabase/fetch-all"

type EventRow = {
  id: string
  organizer_id?: string | null
}

type UserRow = {
  id: string
  first_name?: string | null
  last_name?: string | null
  email?: string | null
  full_name?: string | null
}

type OrganizerRow = {
  id: string
  user_id?: string | null
}

type EventEarningsRow = {
  event_id: string
  total_revenue?: number | string | null
  net_earnings?: number | string | null
  platform_fee_deducted?: number | string | null
  provider_fee_deducted?: number | string | null
  withdrawn_vote_revenue?: number | string | null
  withdrawn_ticket_revenue?: number | string | null
  updated_at?: string | null
}

function toNumber(value: unknown) {
  const numberValue = Number(value)
  return Number.isFinite(numberValue) ? numberValue : 0
}

function getAdminSupabase() {
  const supabaseUrl = process.env.SUPABASE_URL || process.env.NEXT_PUBLIC_SUPABASE_URL
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY || process.env.SUPABASE_SECRET_KEY

  if (!supabaseUrl || !serviceRoleKey) {
    return null
  }

  return createClient(supabaseUrl, serviceRoleKey)
}

function splitFullName(fullName: string | null | undefined) {
  const trimmed = String(fullName || "").trim()
  if (!trimmed) {
    return { first_name: null, last_name: null }
  }

  const parts = trimmed.split(/\s+/)
  const firstName = parts.shift() || null
  const lastName = parts.length > 0 ? parts.join(" ") : null

  return { first_name: firstName, last_name: lastName }
}

export async function GET() {
  const sessionClient = await createServerClient()
  const auth = await requireRole(sessionClient, ["admin"])
  if (!auth.ok) {
    return auth.response
  }

  const adminSupabase = getAdminSupabase()
  if (!adminSupabase) {
    return NextResponse.json({ error: "Supabase admin credentials are not configured" }, { status: 500 })
  }

  const { data: eventRows, error: eventsError } = await adminSupabase
    .from("events")
    .select("*")
    .neq("status", "deleted")
    .order("created_at", { ascending: false })

  if (eventsError) {
    return NextResponse.json({ error: eventsError.message }, { status: 500 })
  }

  const events = (eventRows || []) as EventRow[]
  const eventIds = events.map((event) => event.id).filter(Boolean)
  const organizerRefs = Array.from(new Set(events.map((event) => event.organizer_id).filter((id): id is string => Boolean(id))))

  const eventEarningsByEventId = new Map<string, EventEarningsRow>()
  if (eventIds.length > 0) {
    const { data: earningsRows, error: earningsError } = await adminSupabase
      .from('organizer_event_earnings')
      .select('event_id,total_revenue,net_earnings,platform_fee_deducted,provider_fee_deducted,withdrawn_vote_revenue,withdrawn_ticket_revenue,updated_at')
      .in('event_id', eventIds)

    if (!earningsError) {
      // Duplicate rows can exist per event_id; keep the most recently updated.
      for (const row of (earningsRows || []) as EventEarningsRow[]) {
        const key = String(row.event_id)
        const existing = eventEarningsByEventId.get(key)
        if (!existing || String(row.updated_at || '') > String(existing.updated_at || '')) {
          eventEarningsByEventId.set(key, row)
        }
      }
    }
  }

  // Per-plan ticket breakdown: sold (paid) vs comp (guest list) counts.
  const ticketBreakdownByEventId = new Map<string, Array<{ name: string; sold: number; comp: number }>>()
  const ticketPlanCountByEventId = new Map<string, number>()
  if (eventIds.length > 0) {
    const planRows = await fetchAllRows((from, to) =>
      adminSupabase
        .from('tickets')
        .select('id, event_id, name, sold_count')
        .in('event_id', eventIds)
        .eq('ticket_kind', 'plan')
        .range(from, to)
    )

    const compRows = await fetchAllRows((from, to) =>
      adminSupabase
        .from('tickets')
        .select('event_id, parent_ticket_id')
        .in('event_id', eventIds)
        .eq('ticket_kind', 'issued')
        .like('payment_reference', 'COMP-%')
        .range(from, to)
    )

    const compCountByPlanId = new Map<string, number>()
    const generalCompCountByEventId = new Map<string, number>()
    for (const row of (compRows || []) as Array<{ event_id?: string | null; parent_ticket_id?: string | null }>) {
      const planKey = String(row.parent_ticket_id || '')
      if (planKey) {
        compCountByPlanId.set(planKey, (compCountByPlanId.get(planKey) ?? 0) + 1)
      } else {
        const eventKey = String(row.event_id || '')
        if (eventKey) generalCompCountByEventId.set(eventKey, (generalCompCountByEventId.get(eventKey) ?? 0) + 1)
      }
    }

    for (const eventId of eventIds.map(String)) {
      const generalCount = generalCompCountByEventId.get(eventId) ?? 0
      if (generalCount > 0) {
        const list = ticketBreakdownByEventId.get(eventId) || []
        list.push({ name: 'Comp Pass', sold: 0, comp: generalCount })
        ticketBreakdownByEventId.set(eventId, list)
      }
    }

    for (const plan of (planRows || []) as Array<{ id: string; event_id: string; name?: string | null; sold_count?: number | null }>) {
      const eventKey = String(plan.event_id)
      ticketPlanCountByEventId.set(eventKey, (ticketPlanCountByEventId.get(eventKey) ?? 0) + 1)
      const list = ticketBreakdownByEventId.get(eventKey) || []
      list.push({
        name: String(plan.name || 'Ticket'),
        sold: toNumber(plan.sold_count),
        comp: compCountByPlanId.get(String(plan.id)) ?? 0,
      })
      ticketBreakdownByEventId.set(eventKey, list)
    }
  }

  const userMap = new Map<string, UserRow>()
  const organizerToUserMap = new Map<string, string>()

  if (organizerRefs.length > 0) {
    const [{ data: usersById, error: usersByIdError }, { data: organizersById, error: organizersByIdError }, { data: organizersByUser, error: organizersByUserError }] = await Promise.all([
      adminSupabase
        .from("users")
        .select("id,first_name,last_name,email,full_name")
        .in("id", organizerRefs),
      adminSupabase
        .from("organizers")
        .select("id,user_id")
        .in("id", organizerRefs),
      adminSupabase
        .from("organizers")
        .select("id,user_id")
        .in("user_id", organizerRefs),
    ])

    if (usersByIdError || organizersByIdError || organizersByUserError) {
      const details = usersByIdError?.message || organizersByIdError?.message || organizersByUserError?.message
      return NextResponse.json({ error: details || "Failed to resolve organizer profiles" }, { status: 500 })
    }

    for (const user of (usersById || []) as UserRow[]) {
      userMap.set(user.id, user)
    }

    for (const row of (organizersById || []) as OrganizerRow[]) {
      if (row.id && row.user_id) {
        organizerToUserMap.set(row.id, row.user_id)
      }
    }

    for (const row of (organizersByUser || []) as OrganizerRow[]) {
      if (row.id && row.user_id) {
        organizerToUserMap.set(row.id, row.user_id)
      }
    }

    const mappedUserIds = Array.from(new Set(Array.from(organizerToUserMap.values()).filter((id) => !userMap.has(id))))

    if (mappedUserIds.length > 0) {
      const { data: mappedUsers, error: mappedUsersError } = await adminSupabase
        .from("users")
        .select("id,first_name,last_name,email,full_name")
        .in("id", mappedUserIds)

      if (mappedUsersError) {
        return NextResponse.json({ error: mappedUsersError.message }, { status: 500 })
      }

      for (const user of (mappedUsers || []) as UserRow[]) {
        userMap.set(user.id, user)
      }
    }
  }

  const enrichedEvents = (eventRows || []).map((event: Record<string, unknown>) => {
    const organizerRef = String(event.organizer_id || "")
    const mappedUserId = organizerRef ? organizerToUserMap.get(organizerRef) : undefined
    const profile = (organizerRef && userMap.get(organizerRef)) || (mappedUserId ? userMap.get(mappedUserId) : undefined)
    const fallbackNames = splitFullName(profile?.full_name)

    const earnings = eventEarningsByEventId.get(String(event.id))
    const totalRevenue = toNumber(earnings?.total_revenue ?? event.total_revenue)
    const totalWithdrawn = toNumber(earnings?.withdrawn_vote_revenue) + toNumber(earnings?.withdrawn_ticket_revenue)
    const availableWithdrawalBalance = Math.max(toNumber(earnings?.net_earnings) - totalWithdrawn, 0)
    const platformFeeDeducted = toNumber(earnings?.platform_fee_deducted)
    const providerFeeDeducted = toNumber(earnings?.provider_fee_deducted)
    const adminProfit = Math.max(platformFeeDeducted - providerFeeDeducted, 0)

    return {
      ...event,
      total_revenue: totalRevenue,
      total_withdrawn: totalWithdrawn,
      available_withdrawal_balance: availableWithdrawalBalance,
      ticket_breakdown: ticketBreakdownByEventId.get(String(event.id)) || [],
      ticket_plan_count: ticketPlanCountByEventId.get(String(event.id)) ?? 0,
      admin_profit: adminProfit,
      profiles: profile
        ? {
            first_name: profile.first_name ?? fallbackNames.first_name,
            last_name: profile.last_name ?? fallbackNames.last_name,
            email: profile.email ?? null,
          }
        : null,
    }
  })

  return NextResponse.json({ events: enrichedEvents })
}