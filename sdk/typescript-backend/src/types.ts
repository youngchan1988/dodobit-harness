// Typed wire models for the harness wasm core.
//
// Every wasm export takes and returns JSON strings shaped as
// `{ok: boolean, data?: ..., error?: string}` envelopes; these interfaces
// describe the `data` payloads (grounded in `abi/api.mbt` and friends) plus
// the shapes the seams exchange.

// --- envelopes ----------------------------------------------------------------

/** Raw JSON envelope every ABI export returns. */
export interface AbiEnvelope {
  ok: boolean
  data?: unknown
  error?: string
}

/** LLM config the worker keeps for its openai dispatch; `abi_set_llm_config` only sees provider/model. */
export interface HarnessConfig {
  mode?: 'mock' | 'openai'
  provider?: string
  model?: string
  baseUrl?: string
  apiKey?: string
  headers?: Record<string, string>
  compactionThreshold?: number
  /** Plugin runtime manifest (an array; absent = no plugins). */
  plugins?: unknown[]
  /** MCP proxy-tool manifest (ready servers only; absent = none). */
  mcp?: unknown[]
}

export interface InitResult {
  provider: string
  model: string
  restored: number
}

export interface StatusInfo {
  initialized: boolean
  sessions: number
  provider: string
  model: string
  pluginTools: string[]
  pluginPromptSections: string[]
  mcpTools: string[]
}

export interface TurnResult {
  status: string
}

// --- sessions -----------------------------------------------------------------

export interface SessionUsage {
  inputTokens?: number
  outputTokens?: number
}

export interface SessionMeta {
  id: string
  cwd?: string
  title?: string
  createdAt?: number
  updatedAt?: number
  events?: number
  usage?: SessionUsage
  forkedFrom?: string
}

/** One content block inside a HarnessEvent's `data` (assistant messages, tool calls). */
export interface ContentBlock {
  type: string
  text?: string
  id?: string
  name?: string
  arguments?: string
  attachment?: AttachmentRef
}

/** Durable attachment reference (`attachmentId` is `sha256:<hex>`). */
export interface AttachmentRef {
  attachmentId: string
  mediaType?: string
  bytes: number
  width?: number
  height?: number
  name?: string
}

/** Parts accepted by `sendMessageParts`; receipts resolve host-side into attachment refs. */
export type SendPart =
  | { type: 'text'; text: string }
  | { type: 'image'; receiptId: string }
  | { type: 'file'; receiptId: string }

export interface UploadResult {
  receiptId: string
  attachment: AttachmentRef
}

// --- events -------------------------------------------------------------------

/** One durable session event (the JSONL log rows / `session-event` frame payloads). */
export interface HarnessEvent {
  type: string
  seq: number
  time: number
  data?: Record<string, unknown>
  surfaceOp?: string
}

/** Frames the wasm emits through the `host` `emit` import. */
export type EmitFrame =
  | { type: 'session-event'; sessionId: string; event: HarnessEvent }
  | { type: 'agent-notification'; sessionId: string; notification: AgentNotification }
  | { type: 'warning'; text: string }

// --- agent notifications (assistant streaming) ----------------------------------

export interface StreamChunkWire {
  t: 'start' | 'text' | 'reasoning' | 'toolcall' | 'end' | 'usage' | 'finish'
  i?: number
  b?: string
  d?: string
  id?: string
  name?: string
  args?: string
  block?: ContentBlock
  in?: number
  out?: number
  cacheRead?: number
  cacheWrite?: number
  reasoning?: number
  r?: 'stop' | 'tool_calls' | 'max_tokens' | 'aborted' | 'error'
  e?: { message?: string; code?: string }
}

export type StreamFrame =
  | { kind: 'start'; attemptId: string; revision: number; turn: number; step: number }
  | { kind: 'chunk'; attemptId: string; revision: number; index: number; time: number; chunk: StreamChunkWire }
  | {
      kind: 'end'
      attemptId: string
      revision: number
      index: number
      outcome: { committed?: string; seq?: number; abandoned?: boolean }
    }

export interface AgentNotification {
  name:
    | 'disposed'
    | 'status'
    | 'inbox-inserted'
    | 'inbox-claimed'
    | 'inbox-discarded'
    | 'assistant-stream'
    | 'error'
  status?: string
  text?: string
  turn?: number
  step?: number
  frame?: StreamFrame
  count?: number
  message?: unknown
}

// --- decisions -----------------------------------------------------------------

export interface AskQuestion {
  id: string
  question: string
  detail?: string
  header?: string
  options: { label: string; description?: string }[]
  multiSelect?: boolean
}

/** What the worker posts to the facade while parked inside `decision_request`. */
export interface DecisionRequest {
  id: number
  kind: 'approval' | 'questions'
  sessionId: string
  body: {
    toolName?: string
    callId?: string
    reason?: string
    questions?: AskQuestion[]
  }
}

/** Answers the facade handler may return. An empty/cancelled answer degrades to `{"action":"cancel"}`. */
export type DecisionAnswer =
  | { action: 'allow' | 'reject' | 'cancel' }
  | { answers: { id: string; selected: string[]; custom?: string }[] }
  | Record<string, unknown>

// --- skills / fork ---------------------------------------------------------------

export interface SkillEntry {
  name: string
  description: string
  whenToUse?: string
  modelInvocable: boolean
  path?: string
}

export interface ForkResult {
  sessionId: string
  title: string
  forkedFrom: string
  inheritedEvents: number
}

/** One file-reference candidate from the composer `@` menu. */
export interface ReferenceCandidate {
  path: string
  kind: 'file' | 'folder'
}

// --- worker protocol (internal) ---------------------------------------------------

/** Messages the facade sends to the worker. */
export type WorkerInMessage =
  | { type: 'call'; id: number; fn: string; args: unknown[] }
  | { type: 'config'; id: number; config: HarnessConfig }
  /** Clean-stop request; the worker reaps its background jobs and exits. */
  | { type: 'shutdown' }

/** Messages the worker sends back. */
export type WorkerOutMessage =
  | { type: 'ready'; status: StatusInfo }
  | { type: 'result'; id: number; ok: true; data: unknown }
  | { type: 'result'; id: number; ok: false; error: string }
  | { type: 'status'; status: StatusInfo }
  | { type: 'event'; json: string }
  | { type: 'log'; line: string }
  | { type: 'decision-request'; id: number; payload: DecisionRequest }
  | { type: 'fatal'; error: string }
