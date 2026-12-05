// HarnessBackend: the typed facade over the harness wasm core.
//
// Owns the worker thread, the call/result plumbing, the typed event
// subscription, and the shared-memory decision mailbox. Every public method
// maps 1:1 to a wasm `abi_*` export (see `abi/api.mbt`); failures surface as
// HarnessBackendError.

import fs from 'node:fs'
import { Worker } from 'node:worker_threads'
import { HarnessBackendError } from './errors.ts'
import { resolveAttachmentPath, storeFile, storeImage } from './attachments.ts'
import { listReferences } from './runtime/exec.ts'
import { SAB, createMailbox } from './runtime/mailbox.ts'
import type {
  AttachmentRef,
  DecisionAnswer,
  DecisionRequest,
  EmitFrame,
  ForkResult,
  HarnessConfig,
  HarnessEvent,
  ReferenceCandidate,
  SendPart,
  SessionMeta,
  SkillEntry,
  StatusInfo,
  TurnResult,
  UploadResult,
  WorkerInMessage,
  WorkerOutMessage,
} from './types.ts'

const DEFAULT_BOOT_TIMEOUT_MS = 30_000
/** How long a clean shutdown (which reaps background jobs) may take before close() forces it. */
const CLOSE_GRACE_MS = 2_000
/** How long close() waits for a terminated worker to actually stop before giving up on it. */
const CLOSE_FORCE_WAIT_MS = 5_000

type DecisionHandler = (request: DecisionRequest) => DecisionAnswer | Promise<DecisionAnswer>

interface PendingCall {
  promise: Promise<unknown>
  resolve: (value: unknown) => void
  reject: (error: Error) => void
}

const closedError = () => new HarnessBackendError('backend closed', 'backend closed')
const delay = (ms: number) => new Promise<true>((resolve) => setTimeout(() => resolve(true), ms))

export interface HarnessOptions {
  /** Data dir for session JSONL files, attachments, and the writable skill root. Created if missing. */
  dataDir: string
  /** Harness module; defaults to the bundled vendor/harness.wasm. */
  wasmPath?: string
  /** Stringfix helper module; defaults to the bundled vendor/stringfix.wasm. */
  stringFixWasmPath?: string
  /**
   * Initial config: the LLM route (`mode`, `provider`, `model`, `baseUrl`,
   * `apiKey`, `headers`), `compactionThreshold`, and the boot-time `plugins`
   * and `mcp` manifests (mounted by `abi_init`; not hot-reloadable).
   */
  config?: HarnessConfig
  /** Pause before each mock LLM answer, so embedders can observe events mid-turn. */
  mockDelayMs?: number
  /** OpenAI mode: retries after a retryable failure (408/409/429/5xx, transport). Default 3. */
  maxLlmRetries?: number
  /** OpenAI mode: base backoff for the exponential retry delay, in ms. Default 500. */
  llmRetryBaseMs?: number
  /** OpenAI mode: per-request deadline, in ms. Default 300000 (5 min). */
  llmTimeoutMs?: number
  /** How long the wasm core may take to boot before `startHarness` rejects. Default 30000. */
  bootTimeoutMs?: number
  /** Worker log sink (wasm console output + worker lifecycle logs). */
  logger?: (line: string) => void
}

export class HarnessBackend {
  private readonly worker: Worker
  private readonly i32: Int32Array
  private readonly answerBytes: Uint8Array
  private readonly log: ((line: string) => void) | undefined
  private callSeq = 0
  private readonly pendingCalls = new Map<number, PendingCall>()
  private readonly eventListeners = new Set<(frame: EmitFrame) => void>()
  private decisionHandler: DecisionHandler | null = null
  private lastStatusValue: StatusInfo | null = null
  private closed = false
  private configValue: HarnessConfig
  /** The embedder's data dir (session files, attachments, writable skill root). */
  readonly dataDir: string
  private readonly receipts = new Map<string, AttachmentRef>()
  private receiptSeq = 0
  /** Rejects the boot promise; a no-op once boot settled. */
  private readonly rejectReady: (error: Error) => void

  private constructor(
    worker: Worker,
    sab: SharedArrayBuffer,
    config: HarnessConfig,
    dataDir: string,
    log: ((line: string) => void) | undefined,
    rejectReady: (error: Error) => void,
  ) {
    this.worker = worker
    this.i32 = new Int32Array(sab)
    this.answerBytes = new Uint8Array(sab, SAB.headerBytes)
    this.configValue = { ...config }
    this.dataDir = dataDir
    this.log = log
    this.rejectReady = rejectReady
  }

  /** Spawn the worker thread, load the wasm, and wait for the init handshake. */
  static start(options: HarnessOptions): Promise<HarnessBackend> {
    const sab = createMailbox()
    const worker = new Worker(new URL('./runtime/worker.ts', import.meta.url), {
      workerData: {
        dataDir: options.dataDir,
        sab,
        wasmPath: options.wasmPath,
        stringFixWasmPath: options.stringFixWasmPath,
        config: options.config ?? {},
        mockDelayMs: options.mockDelayMs ?? 0,
        maxLlmRetries: options.maxLlmRetries,
        llmRetryBaseMs: options.llmRetryBaseMs,
        llmTimeoutMs: options.llmTimeoutMs,
      },
    })

    let readyResolve!: () => void
    let readyReject!: (error: Error) => void
    const ready = new Promise<void>((resolve, reject) => {
      readyResolve = resolve
      readyReject = reject
    })

    const backend = new HarnessBackend(worker, sab, options.config ?? {}, options.dataDir, options.logger, readyReject)

    worker.on('message', (message: WorkerOutMessage) => {
      switch (message.type) {
        case 'ready': {
          backend.lastStatusValue = message.status
          readyResolve()
          break
        }
        case 'result': {
          const pending = backend.pendingCalls.get(message.id)
          if (!pending) break
          backend.pendingCalls.delete(message.id)
          if (message.ok) pending.resolve(message.data)
          else pending.reject(new HarnessBackendError(message.error))
          break
        }
        case 'status': {
          backend.lastStatusValue = message.status
          break
        }
        case 'event': {
          let frame: EmitFrame
          try {
            frame = JSON.parse(message.json) as EmitFrame
          } catch {
            return
          }
          for (const listener of backend.eventListeners) {
            try {
              listener(frame)
            } catch (error) {
              // A listener bug must not break the event pump.
              backend.log?.(`[event listener error] ${String((error as Error)?.message ?? error)}`)
            }
          }
          break
        }
        case 'log': {
          backend.log?.(message.line)
          break
        }
        case 'decision-request': {
          // Whatever happens here must produce an answer, or the worker stays
          // parked forever: no handler, a throwing handler, or an answer that
          // does not serialize all resolve to cancel.
          const handler = backend.decisionHandler
          if (!handler) {
            backend.writeDecisionAnswer('{"action":"cancel"}')
            break
          }
          void (async () => {
            let text = '{"action":"cancel"}'
            try {
              const answer = (await handler(message.payload)) ?? { action: 'cancel' }
              const serialized = JSON.stringify(answer)
              if (typeof serialized === 'string') text = serialized
            } catch (error) {
              backend.log?.(`[decision handler error] ${String((error as Error)?.message ?? error)}`)
            }
            if (!backend.closed) backend.writeDecisionAnswer(text)
          })()
          break
        }
        case 'fatal': {
          backend.onWorkerGone(new HarnessBackendError(message.error, 'worker fatal'))
          break
        }
      }
    })
    worker.on('error', (error) => {
      backend.onWorkerGone(new HarnessBackendError(`worker crashed: ${String(error?.message ?? error)}`, 'worker crash'))
    })
    worker.on('exit', (code) => {
      backend.onWorkerGone(new HarnessBackendError(`worker exited (code ${code})`, 'worker exit'))
    })

    const bootTimeoutMs = options.bootTimeoutMs ?? DEFAULT_BOOT_TIMEOUT_MS
    const bootTimer = setTimeout(() => {
      backend.onWorkerGone(
        new HarnessBackendError(
          `harness boot timed out after ${bootTimeoutMs}ms: the wasm core never signalled ready`,
          'boot timeout',
        ),
      )
      void worker.terminate()
    }, bootTimeoutMs)
    const stopBootTimer = () => clearTimeout(bootTimer)
    ready.then(stopBootTimer, stopBootTimer)

    return ready.then(() => backend)
  }

  // --- plumbing ----------------------------------------------------------------

  /** The worker is gone (crash, exit, boot timeout): nothing can ever answer again. */
  private onWorkerGone(error: Error): void {
    this.closed = true
    // Rejecting the boot promise is a no-op once boot finished.
    this.rejectReady(error)
    this.failAllPending(error)
  }

  /**
   * Reject everything that can no longer be answered. These rejections are
   * the library's own doing (close, crash, boot timeout) rather than failed
   * calls, so they are also marked handled: an embedder that never awaited a
   * call must not be taken down by an unhandled rejection at teardown.
   */
  private failAllPending(error: Error): void {
    for (const pending of this.pendingCalls.values()) {
      pending.reject(error)
      pending.promise.catch(() => {})
    }
    this.pendingCalls.clear()
  }

  private post<T>(message: WorkerInMessage, id: number): Promise<T> {
    let resolve!: (value: unknown) => void
    let reject!: (error: Error) => void
    const promise = new Promise<T>((res, rej) => {
      resolve = res as (value: unknown) => void
      reject = rej
    })
    if (this.closed) {
      reject(closedError())
      promise.catch(() => {})
      return promise
    }
    this.pendingCalls.set(id, { promise, resolve, reject })
    this.worker.postMessage(message)
    return promise
  }

  private call<T>(fn: string, args: unknown[]): Promise<T> {
    const id = (this.callSeq += 1)
    return this.post<T>({ type: 'call', id, fn, args }, id)
  }

  private writeDecisionAnswer(text: string): void {
    const bytes = new TextEncoder().encode(text)
    const clipped = bytes.length > SAB.payloadBytes ? bytes.subarray(0, SAB.payloadBytes) : bytes
    this.answerBytes.set(clipped)
    Atomics.store(this.i32, SAB.answerLength, clipped.length)
    Atomics.store(this.i32, SAB.decisionState, 2)
    Atomics.notify(this.i32, SAB.decisionState)
  }

  /**
   * The worker publishes the pid of a running LLM dispatch child; killing it
   * closes the pipes the worker blocks on. Safe against pid reuse: the child
   * stays unreaped (so its pid cannot be recycled) until the worker's event
   * loop turns, which happens only after the slot has been cleared.
   */
  private killLlmChild(): void {
    const pid = Atomics.load(this.i32, SAB.llmChildPid)
    if (pid <= 0) return
    try {
      process.kill(pid, 'SIGKILL')
    } catch {
      // already gone
    }
  }

  // --- live surfaces -------------------------------------------------------------

  /** Subscribe to every frame the wasm emits (session events, agent notifications, warnings). */
  onEvent(listener: (frame: EmitFrame) => void): () => void {
    this.eventListeners.add(listener)
    return () => {
      this.eventListeners.delete(listener)
    }
  }

  /**
   * Register the decision answerer. While a turn parks inside an approval or
   * question, the handler receives the request and returns the answer.
   * Without a handler — or when it throws or returns something that does not
   * serialize — the decision answers cancel.
   */
  onDecision(handler: DecisionHandler): () => void {
    this.decisionHandler = handler
    return () => {
      if (this.decisionHandler === handler) this.decisionHandler = null
    }
  }

  /**
   * Ask the running turn to stop: sets the flag the LLM seam checks at its
   * next dispatch boundary (the mock answers immediately; a streaming request
   * is abandoned at the next retry boundary). The worker runs one turn at a
   * time, so the flag applies to whichever turn is in flight.
   */
  cancel(): void {
    Atomics.store(this.i32, SAB.cancelFlag, 1)
  }

  /**
   * Stop the harness. Never waits for a turn: queued and in-flight calls
   * reject with "backend closed". An idle worker shuts down cleanly (and
   * reaps the background jobs it spawned); otherwise it is terminated, after
   * killing a running LLM request so the worker's blocking read ends.
   */
  async close(): Promise<void> {
    if (this.closed) return
    this.closed = true
    // Sampled before the rejection below empties the table.
    const idle = this.pendingCalls.size === 0
    // Reject queued and in-flight calls first, so they settle as "backend
    // closed" rather than with the worker-exited error the teardown causes.
    this.failAllPending(closedError())
    // Stop LLM retries and unblock a parked decision so an in-flight turn can wind down.
    Atomics.store(this.i32, SAB.cancelFlag, 1)
    this.writeDecisionAnswer('{"action":"cancel"}')
    const exited = new Promise<void>((resolve) => this.worker.once('exit', () => resolve()))
    if (idle) {
      this.worker.postMessage({ type: 'shutdown' })
      const forced = await Promise.race([exited.then(() => false), delay(CLOSE_GRACE_MS)])
      if (!forced) return
    }
    this.killLlmChild()
    // A worker blocked in a synchronous shell command cannot be interrupted;
    // stop waiting on it after a bound so close() itself never hangs.
    const stuck = await Promise.race([this.worker.terminate().then(() => false), delay(CLOSE_FORCE_WAIT_MS)])
    if (stuck) {
      this.log?.('[close] worker did not stop within ' + CLOSE_FORCE_WAIT_MS + 'ms (a shell command may still be running); detaching')
      this.worker.unref()
    }
  }

  // --- system ---------------------------------------------------------------------

  /** The config the backend was started with, plus every `setLlmConfig` patch. */
  get config(): HarnessConfig {
    return { ...this.configValue }
  }

  /** The last status snapshot the worker pushed (no wasm round-trip). */
  lastStatus(): StatusInfo | null {
    return this.lastStatusValue
  }

  /** Diagnostics snapshot (`abi_status`). */
  status(): Promise<StatusInfo> {
    return this.call<StatusInfo>('abi_status', [''])
  }

  /** Swap the model route for future turns (`abi_set_llm_config`). */
  async setLlmConfig(patch: HarnessConfig): Promise<{ provider: string; model: string }> {
    if (this.closed) throw closedError()
    const id = (this.callSeq += 1)
    const applied = this.post<{ provider: string; model: string }>(
      { type: 'config', id, config: { ...this.configValue, ...patch } },
      id,
    )
    this.configValue = { ...this.configValue, ...patch }
    return applied
  }

  /** Tool approval policy (`abi_set_approval_policy`). */
  setApprovalPolicy(policy: 'ask' | 'never'): Promise<{ policy: 'ask' | 'never' }> {
    return this.call<{ policy: 'ask' | 'never' }>('abi_set_approval_policy', [JSON.stringify({ policy })])
  }

  /** Per-session tool presentation (`abi_set_tool_mode`); re-declaring a different mode refuses. */
  setToolMode(sessionId: string, mode: 'native' | 'ptc'): Promise<{ mode: 'native' | 'ptc' }> {
    return this.call<{ mode: 'native' | 'ptc' }>('abi_set_tool_mode', [sessionId, mode])
  }

  // --- sessions ---------------------------------------------------------------------

  createSession(cwd = ''): Promise<{ sessionId: string; createdAt: number }> {
    return this.call<{ sessionId: string; createdAt: number }>('abi_create_session', [cwd])
  }

  /** Session metadata, oldest first; deleted sessions are omitted. */
  listSessions(): Promise<SessionMeta[]> {
    return this.call<SessionMeta[]>('abi_list_sessions', [''])
  }

  /** The full durable event log of one session (`abi_get_session`). */
  getSessionEvents(sessionId: string): Promise<HarnessEvent[]> {
    return this.call<HarnessEvent[]>('abi_get_session', [sessionId])
  }

  /** Submit one user message and run the turn to completion; events stream via onEvent meanwhile. */
  sendMessage(sessionId: string, text: string): Promise<TurnResult> {
    return this.call<TurnResult>('abi_send_message', [sessionId, text])
  }

  /**
   * Multi-part entry. Receipt ids resolve into durable attachment refs before
   * the call; `text` rides as the leading text part (inline text parts pass
   * through verbatim).
   */
  async sendMessageParts(sessionId: string, text: string, parts: SendPart[]): Promise<TurnResult> {
    const blocks: unknown[] = []
    if (text !== '') blocks.push({ type: 'text', text })
    for (const part of parts) {
      if (part.type === 'text') {
        blocks.push(part)
        continue
      }
      const receipt = this.receipts.get(part.receiptId)
      if (!receipt) throw new HarnessBackendError(`unknown receipt: ${part.receiptId}`)
      blocks.push({ type: part.type, attachment: receipt })
    }
    if (blocks.length === 0) throw new HarnessBackendError('parts must not be empty')
    return this.call<TurnResult>('abi_send_message_parts', [sessionId, JSON.stringify(blocks)])
  }

  renameSession(sessionId: string, title: string): Promise<{ sessionId: string; title: string }> {
    return this.call<{ sessionId: string; title: string }>('abi_rename_session', [sessionId, title])
  }

  deleteSession(sessionId: string): Promise<{ deleted: true; sessionId: string }> {
    return this.call<{ deleted: true; sessionId: string }>('abi_delete_session', [sessionId])
  }

  /**
   * Fork one session: copy the inclusive log prefix into a fresh child.
   * Without a boundary the prefix runs through the latest completed turn.
   */
  forkSession(sessionId: string, boundary?: number | null): Promise<ForkResult> {
    return this.call<ForkResult>('abi_fork_session', [sessionId, boundary == null ? '' : String(boundary)])
  }

  compactSession(sessionId: string): Promise<unknown> {
    return this.call('abi_compact_session', [sessionId])
  }

  /** User-invocable skill catalog (`abi_list_skills`). */
  listSkills(sessionId = ''): Promise<SkillEntry[]> {
    return this.call<SkillEntry[]>('abi_list_skills', [sessionId])
  }

  // --- uploads ---------------------------------------------------------------------

  /**
   * Store bytes content-addressed under the data dir and register an
   * in-memory receipt (valid until close). `mediaType` stages the upload as
   * an image (dimensions must be sniffable); without it the upload is a
   * verbatim file.
   */
  uploadFile(bytes: Uint8Array | ArrayBuffer, name: string, options: { mediaType?: string } = {}): UploadResult {
    const buffer = bytes instanceof ArrayBuffer ? Buffer.from(new Uint8Array(bytes)) : Buffer.from(bytes)
    this.receiptSeq += 1
    const receiptId = `r${this.receiptSeq}`
    let ref: AttachmentRef
    if (options.mediaType !== undefined) {
      ref = storeImage(this.dataDir, buffer, { name, mediaType: options.mediaType })
    } else {
      const stored = storeFile(this.dataDir, buffer, name)
      ref = { attachmentId: stored.attachmentId, name: stored.name, bytes: stored.bytes }
    }
    this.receipts.set(receiptId, ref)
    return { receiptId, attachment: ref }
  }

  /** Read stored attachment bytes back (`attachmentId`, plus `name` to pick one of several file names). */
  getAttachment(attachmentId: string, name?: string): Uint8Array {
    const filePath = resolveAttachmentPath(this.dataDir, attachmentId, name)
    if (!filePath) throw new HarnessBackendError(`no such attachment: ${attachmentId}`, 'unknown attachment')
    try {
      return new Uint8Array(fs.readFileSync(filePath))
    } catch {
      throw new HarnessBackendError(`no such attachment: ${attachmentId}`, 'unknown attachment')
    }
  }

  /**
   * File-reference candidates for the `@` menu: relative paths under the
   * session cwd (so a session id is required for anything but an empty
   * list), substring-filtered by the query.
   */
  async listReferences(sessionId?: string, query = ''): Promise<ReferenceCandidate[]> {
    let cwd = ''
    if (sessionId) {
      const sessions = await this.listSessions()
      cwd = sessions.find((session) => session.id === sessionId)?.cwd ?? ''
    }
    return listReferences(cwd, query)
  }
}

/** Spawn the harness wasm worker and return the typed facade (see HarnessBackend.start). */
export function startHarness(options: HarnessOptions): Promise<HarnessBackend> {
  return HarnessBackend.start(options)
}
