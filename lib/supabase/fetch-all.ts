// PostgREST silently caps responses at ~1000 rows. Any query that can return
// more must page through with .range() or data is silently truncated.
export const POSTGREST_PAGE_SIZE = 1000

export async function fetchAllRows<T = Record<string, unknown>>(
  makeQuery: (from: number, to: number) => PromiseLike<{ data: T[] | null; error: { message?: string } | null }>
): Promise<T[]> {
  const rows: T[] = []
  for (let from = 0; ; from += POSTGREST_PAGE_SIZE) {
    const { data, error } = await makeQuery(from, from + POSTGREST_PAGE_SIZE - 1)
    if (error) {
      throw new Error(error.message || 'Failed to fetch rows')
    }
    const batch = data || []
    rows.push(...batch)
    if (batch.length < POSTGREST_PAGE_SIZE) {
      break
    }
  }
  return rows
}
