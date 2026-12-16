import { getSupabaseAdminClient } from '@/lib/server-security'

type SupabaseLike = {
  from: (table: string) => any
  rpc: (name: string, args?: Record<string, unknown>) => Promise<{ data: unknown; error: { message?: string } | null }>
}

async function fetchGlobalFeeDefaults(supabase: SupabaseLike) {
  const { data } = await supabase
    .from('platform_settings')
    .select('platform_fee_percent, ticketing_commission_percent')
    .limit(1)
    .maybeSingle()

  const rawVote = data?.platform_fee_percent
  const rawTicket = data?.ticketing_commission_percent

  // Use null-check BEFORE Number() conversion: Number(null) === 0 which is
  // finite and would be treated as an explicit 0% fee — incorrect behaviour.
  const voteDefault = rawVote != null && Number.isFinite(Number(rawVote)) ? Number(rawVote) : 10
  const ticketingDefault =
    rawTicket != null && Number.isFinite(Number(rawTicket))
      ? Number(rawTicket)
      : voteDefault

  return { voteDefault, ticketingDefault }
}

export async function getEffectiveVotePlatformFeePercent(
  supabase: SupabaseLike,
  organizerRef: string | null
) {
  if (organizerRef) {
    try {
      const { data: rpcFee, error: rpcError } = await supabase.rpc('get_effective_platform_fee_percent', {
        p_organizer_ref: organizerRef,
      })

      // Guard: null means RPC failed/returned nothing — do NOT treat as 0%.
      if (!rpcError && rpcFee != null && Number.isFinite(Number(rpcFee))) {
        return Number(rpcFee)
      }
    } catch {
      // Fall through to direct reads.
    }

    const { data: override } = await supabase
      .from('organizer_fee_overrides')
      .select('platform_fee_percent')
      .eq('organizer_user_id', organizerRef)
      .maybeSingle()

    if (override?.platform_fee_percent != null && Number.isFinite(Number(override.platform_fee_percent))) {
      return Number(override.platform_fee_percent)
    }
  }

  const defaults = await fetchGlobalFeeDefaults(supabase)
  return defaults.voteDefault
}

export async function getEffectiveTicketingFeePercent(
  supabase: SupabaseLike,
  organizerRef: string | null
) {
  if (organizerRef) {
    try {
      const { data: rpcFee, error: rpcError } = await supabase.rpc('get_effective_ticketing_fee_percent', {
        p_organizer_ref: organizerRef,
      })

      // Guard: null means RPC failed/returned nothing — do NOT treat as 0%.
      if (!rpcError && rpcFee != null && Number.isFinite(Number(rpcFee))) {
        return Number(rpcFee)
      }
    } catch {
      // Fall through to direct reads.
    }

    const { data: override } = await supabase
      .from('organizer_fee_overrides')
      .select('ticketing_fee_percent')
      .eq('organizer_user_id', organizerRef)
      .maybeSingle()

    if (override?.ticketing_fee_percent != null && Number.isFinite(Number(override.ticketing_fee_percent))) {
      return Number(override.ticketing_fee_percent)
    }
  }

  const defaults = await fetchGlobalFeeDefaults(supabase)
  return defaults.ticketingDefault
}

// events.organizer_id can reference either auth.users.id or organizers.id
// depending on how the event was created. Wallets, event earnings and fee
// overrides are all keyed by the user id, so normalize before writing.
export async function resolveOrganizerUserId(
  supabase: { from: (table: string) => any },
  organizerRef: string | null | undefined
) {
  const ref = String(organizerRef || '').trim()
  if (!ref) {
    return null
  }

  const { data } = await supabase
    .from('organizers')
    .select('id,user_id')
    .or(`id.eq.${ref},user_id.eq.${ref}`)
    .maybeSingle()

  return data?.user_id ? String(data.user_id) : ref
}

export async function getGlobalFeeDefaults() {
  const supabase = getSupabaseAdminClient()
  return fetchGlobalFeeDefaults(supabase)
}

export async function getPaymentProviderFeePercent(supabase: SupabaseLike, provider: string) {
  const normalized = String(provider || '').trim().toLowerCase()

  if (normalized === 'paystack') {
    const { data } = await supabase
      .from('platform_settings')
      .select('paystack_fee_percent')
      .limit(1)
      .maybeSingle()
    const value = data?.paystack_fee_percent
    return value != null && Number.isFinite(Number(value)) ? Number(value) : 1.95
  }

  if (normalized === 'nalo') {
    const { data } = await supabase
      .from('platform_settings')
      .select('nalo_fee_percent')
      .limit(1)
      .maybeSingle()
    const value = data?.nalo_fee_percent
    return value != null && Number.isFinite(Number(value)) ? Number(value) : 2.0
  }

  return 0
}

export function applyProviderFeeDeduction(platformFeePercent: number, providerFeePercent: number) {
  return Math.max(platformFeePercent - providerFeePercent, 0)
}
