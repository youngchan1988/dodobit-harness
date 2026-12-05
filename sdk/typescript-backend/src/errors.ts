// Error surface: every `{ok:false, error}` envelope becomes a HarnessBackendError.

/** The `error` string doubles as the error code (e.g. `"unknown session: s1"`). */
export class HarnessBackendError extends Error {
  /** The envelope error string, when the failure came from the harness. */
  code?: string

  constructor(message: string, code?: string) {
    super(message)
    this.name = 'HarnessBackendError'
    this.code = code
  }
}

/** Unwrap one parsed ABI envelope, throwing on `{ok:false}`. */
export function unwrapEnvelope<T>(parsed: unknown, fallback = 'harness call failed'): T {
  if (
    parsed === null ||
    typeof parsed !== 'object' ||
    !('ok' in parsed) ||
    (parsed as { ok?: unknown }).ok !== true
  ) {
    const code =
      parsed !== null && typeof parsed === 'object' && 'error' in parsed
        ? String((parsed as { error?: unknown }).error ?? '')
        : undefined
    throw new HarnessBackendError(code && code.length > 0 ? code : fallback, code)
  }
  return (parsed as { data?: T }).data as T
}
