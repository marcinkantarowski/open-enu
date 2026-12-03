import { useAuthStore } from '../stores/auth'

/**
 * The single entry point for every HTTP call. Nothing calls $fetch directly
 * (ESLint-enforced), because four behaviours have to be identical everywhere:
 *
 *  1. **The access token lives in memory** and is attached here. It is never in
 *     localStorage - an XSS in any dependency could then steal a credential that
 *     outlives the tab (ADR-0006).
 *  2. **401 triggers exactly one silent refresh**, then a retry. Concurrent
 *     calls share that refresh rather than each starting their own, which would
 *     rotate the token N times and invalidate N-1 of them - and the other TABS
 *     wait their turn (`oneTabAtATime`), for the same reason.
 *  3. **409 becomes a typed ConflictError** carrying both versions, so the
 *     conflict bar can offer reload / overwrite / diff instead of "your work is
 *     gone".
 *  4. **Cookies are always sent** (`credentials: 'include'`), because the
 *     refresh token is an httpOnly cookie on the API host.
 */

export interface ApiErrorBody {
  error: {
    code: string
    message: string
    details?: Record<string, unknown>
    requestId?: string
  }
}

export class ApiError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
    readonly details?: Record<string, unknown>,
    /** Quote this when reporting a problem: it ties the UI to the server log. */
    readonly requestId?: string,
  ) {
    super(message)
    this.name = 'ApiError'
  }
}

/** Someone else changed the record first. Carries enough to offer a real choice. */
export class ConflictError extends ApiError {
  readonly yourVersion: number | string | null
  readonly currentVersion: number | string | null
  readonly current: Record<string, unknown> | null

  constructor(body: ApiErrorBody) {
    super(409, body.error.code, body.error.message, body.error.details, body.error.requestId)
    this.name = 'ConflictError'

    const d = (body.error.details ?? {}) as Record<string, unknown>
    this.yourVersion = (d.yourVersion as number | string | null) ?? null
    this.currentVersion = (d.currentVersion as number | string | null) ?? null
    this.current = (d.current as Record<string, unknown> | null) ?? null
  }
}

export interface ApiOptions {
  method?: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE'
  body?: unknown
  query?: Record<string, string | number | boolean | undefined>
  headers?: Record<string, string>
  /** The version this write is based on. Sent as If-Match; a mismatch is a 409. */
  ifMatch?: number | string
  /** Set for the auth endpoints themselves, so a failed refresh cannot recurse. */
  skipAuthRetry?: boolean
}

/**
 * Shared across every caller in the tab, deliberately.
 *
 * Without it, five components hitting a stale token would each start a refresh;
 * the server rotates on use, so four of the five would present an
 * already-consumed token - which reuse detection correctly treats as theft and
 * revokes the whole session.
 */
let refreshInFlight: Promise<boolean> | null = null

/**
 * Whatever spends the refresh cookie - a refresh, a restore on boot, a switch -
 * runs in one tab at a time.
 *
 * `refreshInFlight` only reaches the callers in its own tab, and the cookie is
 * shared by all of them. Two tabs refreshing at the same moment present the same
 * token twice; the server rotates on use, sees the second as a replay and
 * revokes the whole session - every tab back on the login screen, with nothing
 * stolen. That is ordinary use: several people opened from a list in new tabs,
 * or a browser restoring its tabs. Behind the lock the second tab sends the
 * cookie the first one has just been given, and reuse detection stays as
 * strict as it was.
 *
 * Web Locks are per origin, which is the scope that matters: each app has its
 * own cookie path to the API. Without the API (an old browser, the server
 * render) there is nothing to share a lock with, and the call runs as before.
 */
export function oneTabAtATime<T>(work: () => Promise<T>): Promise<T> {
  const locks = typeof navigator === 'undefined' ? undefined : navigator.locks
  return locks ? locks.request('auth:refresh-cookie', work) : work()
}

export function useApi() {
  const config = useRuntimeConfig()
  const auth = useAuthStore()
  const base = String(config.public.apiBase ?? '')

  async function refreshOnce(): Promise<boolean> {
    refreshInFlight ??= (async () => {
      try {
        const res = await oneTabAtATime(() => fetch(`${base}/api/auth/refresh`, {
          method: 'POST',
          credentials: 'include',
          headers: { 'Content-Type': 'application/json' },
        }))
        if (!res.ok) return false

        const data = await res.json()
        auth.setSession(data)
        return true
      } catch {
        return false
      } finally {
        // Cleared only after everyone waiting has resolved, so the next 401
        // starts a genuinely new attempt.
        refreshInFlight = null
      }
    })()

    return refreshInFlight
  }

  async function request<T>(path: string, options: ApiOptions = {}): Promise<T> {
    const url = new URL(base + path)

    for (const [key, value] of Object.entries(options.query ?? {})) {
      if (value !== undefined) url.searchParams.set(key, String(value))
    }

    const send = async (): Promise<Response> => {
      const headers: Record<string, string> = {
        Accept: 'application/json',
        ...options.headers,
      }

      if (options.body !== undefined) headers['Content-Type'] = 'application/json'
      if (auth.token) headers.Authorization = `Bearer ${auth.token}`
      // Quoted, per RFC 7232. The server tolerates both forms, but sending a
      // well-formed validator is free.
      if (options.ifMatch !== undefined) headers['If-Match'] = `"${options.ifMatch}"`

      return fetch(url.toString(), {
        method: options.method ?? 'GET',
        headers,
        // The refresh token is an httpOnly cookie; without this it is never sent.
        credentials: 'include',
        body: options.body !== undefined ? JSON.stringify(options.body) : undefined,
      })
    }

    let response = await send()

    if (response.status === 401 && !options.skipAuthRetry) {
      // Exactly one retry. A second 401 means the session is genuinely gone, and
      // looping would turn an expired login into a request storm.
      if (await refreshOnce()) {
        response = await send()
      } else {
        auth.clear()
      }
    }

    if (response.status === 204) return undefined as T
    if (response.ok) return (await response.json()) as T

    const body = await response.json().catch(() => null) as ApiErrorBody | null

    if (!body?.error) {
      throw new ApiError(response.status, 'unexpected', `Request failed (${response.status}).`)
    }

    if (response.status === 409) throw new ConflictError(body)

    throw new ApiError(
      response.status,
      body.error.code,
      body.error.message,
      body.error.details,
      body.error.requestId,
    )
  }

  return {
    request,
    get: <T>(path: string, o: Omit<ApiOptions, 'method' | 'body'> = {}) =>
      request<T>(path, { ...o, method: 'GET' }),
    post: <T>(path: string, body?: unknown, o: Omit<ApiOptions, 'method' | 'body'> = {}) =>
      request<T>(path, { ...o, method: 'POST', body }),
    put: <T>(path: string, body?: unknown, o: Omit<ApiOptions, 'method' | 'body'> = {}) =>
      request<T>(path, { ...o, method: 'PUT', body }),
    patch: <T>(path: string, body?: unknown, o: Omit<ApiOptions, 'method' | 'body'> = {}) =>
      request<T>(path, { ...o, method: 'PATCH', body }),
    del: <T>(path: string, o: Omit<ApiOptions, 'method' | 'body'> = {}) =>
      request<T>(path, { ...o, method: 'DELETE' }),
  }
}
