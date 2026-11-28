// Adapter error type (sdk/CONTRACT.md §1).

export class HarnessError extends Error {
  /// HTTP status when the failure came from a completed response.
  status?: number
  /// The envelope `error` code when the service answered with one.
  code?: string

  constructor(message: string, status?: number, code?: string) {
    super(message)
    this.name = 'HarnessError'
    this.status = status
    this.code = code
  }
}
