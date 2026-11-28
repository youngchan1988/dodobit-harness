// Shared types for the harness service adapter (TypeScript reference
// implementation of sdk/CONTRACT.md).

/// The standard service envelope around every JSON response.
export type Envelope = {
  ok: boolean
  data?: unknown
  error?: string
}

/// Any JSON value; adapter payloads stay JSON-native by contract.
export type JsonValue =
  | null
  | boolean
  | number
  | string
  | JsonValue[]
  | { [key: string]: JsonValue }

/// A websocket frame: a JSON object discriminated by its `type` field.
export type HarnessFrame = { type: string } & Record<string, unknown>

export type SessionLedgerOp = 'archive' | 'unarchive' | 'pin' | 'unpin'

export type MessagePart =
  | { type: 'text'; text: string }
  | { type: 'image' | 'file'; receiptId: string }

export type UploadOptions = {
  sessionId?: string
  mediaType?: string
}

export type ProviderOp =
  | { op: 'set'; route: string; profile: Record<string, unknown> }
  | { op: 'unset'; route: string }
  | { op: 'set-key'; route: string; apiKey: string }
  | { op: 'unset-key'; route: string }

export type EndpointProbe = {
  baseURL?: string
  apiKey?: string
  route?: string
  headers?: Record<string, string>
}

export type SkillDraft = {
  name: string
  description: string
  whenToUse?: string
  body?: string
}

export type McpServerDraft = {
  name: string
  command: string
  args?: string[]
  env?: Record<string, string>
  cwd?: string
  enabled?: boolean
}

export type ClientOptions = {
  /// Per-request timeout in milliseconds (default 120000 — a turn can run long).
  timeoutMs?: number
  /// Fetch implementation override (tests / custom agents).
  fetchImpl?: typeof fetch
}
