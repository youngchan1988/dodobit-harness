// The harness worker thread: owns the harness wasm module and every ABI call.
//
// The agent loop inside wasm is synchronous, so a turn blocks this thread for
// its whole duration. Running the module here (instead of on the caller's
// thread) keeps the embedder's event loop responsive and lets `host_emit`
// events reach `onEvent` listeners *while* the turn is still running — the
// streaming path.
//
// Main -> worker:  {type:'call', id, fn, args} | {type:'config', id, config} | {type:'shutdown'}
// Worker -> main:  {type:'ready'|'event'|'log'|'status'|'result'|'decision-request'|'fatal', ...}
//
// Shared memory (workerData.sab) is the decision/cancel mailbox shared with
// the facade; its layout lives in runtime/mailbox.ts.

import { parentPort, workerData } from 'node:worker_threads'
import { spawn } from 'node:child_process'
import { StringDecoder } from 'node:string_decoder'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { loadHarnessWasm, type HarnessExports, type WasmHostSeams } from './wasm-loader.ts'
import { nowMs, parseRecord, sessionFileStore, drainFd, workerSleep, type SessionFileStore } from './seams.ts'
import { mockLlm, cancelledChunks } from './mock-llm.ts'
import { createExecSeam } from './exec.ts'
import { skillRootsFor } from './skill-roots.ts'
import { SAB } from './mailbox.ts'
import { resolveRequestAttachments } from '../attachments.ts'
import type { HarnessConfig, StatusInfo, WorkerInMessage, WorkerOutMessage } from '../types.ts'

const { dataDir, sab, wasmPath, stringFixWasmPath, config: initialConfig, mockDelayMs, maxLlmRetries, llmRetryBaseMs, llmTimeoutMs } =
  workerData as {
    dataDir: string
    sab: SharedArrayBuffer
    wasmPath?: string
    stringFixWasmPath?: string
    config: HarnessConfig
    mockDelayMs: number
    maxLlmRetries?: number
    llmRetryBaseMs?: number
    llmTimeoutMs?: number
  }

const i32 = new Int32Array(sab)
const answerBytes = new Uint8Array(sab, SAB.headerBytes)
const store: SessionFileStore = sessionFileStore(dataDir)
const post = (message: WorkerOutMessage) => parentPort!.postMessage(message)
const log = (...parts: unknown[]) => post({ type: 'log', line: parts.map(String).join(' ') })

let config: HarnessConfig = { ...initialConfig }

function readCancel(): boolean {
  if (Atomics.load(i32, SAB.cancelFlag) === 1) {
    Atomics.store(i32, SAB.cancelFlag, 0)
    return true
  }
  return false
}

// --- llm dispatch -------------------------------------------------------------

// Live stream feed: hand one NDJSON record back into wasm while the
// llm_request import is still running. This is a nested export call — the
// same re-entrancy the PTC pump relies on — and it is what turns the burst
// path into real streaming: the attempt applies the chunk and emits its
// assistant-stream frame while the network response is still arriving.
// Returns false when the record was not applied (a dispatch outside the loop
// like compaction); the caller then relies on the returned array.
function feedStreamRecord(line: string): boolean {
  try {
    if (typeof abi?.abi_llm_stream_feed !== 'function') return false
    const answer = JSON.parse(abi.abi_llm_stream_feed(line) as string) as { ok?: boolean; data?: { fed?: boolean } }
    return answer?.ok === true && answer?.data?.fed === true
  } catch {
    return false
  }
}

// LLM retry policy (reference llm-retry, condensed): transport failures and
// 408/409/429/5xx responses back off exponentially and retry; definitive 4xx
// surfaces immediately. Mock mode never retries (deterministic E2E). Knobs
// come from the embedder's options, else the DODOBIT_LLM_* env vars.
const RETRYABLE_STATUS = new Set([408, 409, 429, 500, 502, 503, 504])
function retryKnob(option: number | undefined, envName: string, fallback: number): number {
  const raw = option ?? Number(process.env[envName] ?? fallback)
  return Math.max(0, Number.isFinite(raw) ? raw : fallback)
}
const LLM_MAX_RETRIES = retryKnob(maxLlmRetries, 'DODOBIT_LLM_MAX_RETRIES', 3)
const LLM_RETRY_BASE_MS = retryKnob(llmRetryBaseMs, 'DODOBIT_LLM_RETRY_BASE_MS', 500)

function isRetryableLlmError(errorText: string): boolean {
  const match = /^HTTP (\d+)/.exec(String(errorText))
  if (match) return RETRYABLE_STATUS.has(Number(match[1]))
  // spawn failures and other non-HTTP transport errors
  return true
}

// One dispatch: llm-fetch prints one NDJSON record per SSE delta and the
// deadline lives inside it, so chunks are fed live as they arrive and also
// collected — the record array is what the seam returns.
function dispatchLlmFetch(requestFile: string, configFile: string): { text: string; fed: number } {
  const child = spawn(
    process.execPath,
    // Worker threads inherit the embedder's node flags; a spawned child does
    // not. Without them a runtime that needs a flag or loader to run `.ts`
    // (e.g. --experimental-strip-types, --import tsx) would fail the child
    // silently and every openai-mode request would come back empty.
    [...process.execArgv, fileURLToPath(new URL('./llm-fetch.ts', import.meta.url)), requestFile, configFile],
    { stdio: ['ignore', 'pipe', 'pipe'] },
  )
  // Publish the child's pid so the facade can kill it on close(): this thread
  // is about to block in readSync on the child's pipes, and a terminated
  // worker cannot be interrupted inside that syscall.
  Atomics.store(i32, SAB.llmChildPid, child.pid ?? 0)
  try {
    const stdoutFd = (child.stdout as { _handle?: { fd?: number } })?._handle?.fd
    const stderrFd = (child.stderr as { _handle?: { fd?: number } })?._handle?.fd
    if (typeof stdoutFd !== 'number' || typeof stderrFd !== 'number') {
      throw new Error('llm child pipe has no fd')
    }
    const records: Record<string, unknown>[] = []
    let fed = 0
    let pending = ''
    const decoder = new StringDecoder('utf8')
    const takeLine = (raw: string) => {
      const line = raw.trim()
      if (!line) return
      const record = parseRecord(line)
      if (!record) return
      records.push(record)
      // Chunk records only: an error record terminates the dispatch and must
      // never enter the attempt.
      if (record.t !== undefined && feedStreamRecord(line)) fed += 1
    }
    drainFd(stdoutFd, (chunk) => {
      pending += decoder.write(chunk)
      let newline: number
      while ((newline = pending.indexOf('\n')) >= 0) {
        takeLine(pending.slice(0, newline))
        pending = pending.slice(newline + 1)
      }
    })
    pending += decoder.end()
    if (pending.trim()) takeLine(pending)
    const stderrParts: Uint8Array[] = []
    drainFd(stderrFd, (chunk) => stderrParts.push(chunk))
    const stderr = Buffer.concat(stderrParts).toString('utf8').trim()
    if (records.length === 0) {
      return {
        text: JSON.stringify({ error: `llm fetch produced no output${stderr ? `: ${stderr.slice(0, 400)}` : ''}` }),
        fed: 0,
      }
    }
    // An error record rides the same protocol; pass it through untouched so the
    // retry policy sees the same shape.
    const failure = records.find((record) => typeof record.error === 'string')
    if (failure) return { text: JSON.stringify(failure), fed }
    return { text: JSON.stringify(records), fed }
  } finally {
    Atomics.store(i32, SAB.llmChildPid, 0)
    // The child exits on its own after the last record; this only matters when
    // the dispatch above was abandoned early.
    if (child.exitCode === null) child.kill('SIGKILL')
  }
}

// Resolve attachments, write the request + dispatch config to temp files
// (long conversations exceed argv limits), dispatch, clean up.
function realLlm(request: string): { text: string; fed: number } {
  const requestFile = path.join(dataDir, `.llm-req-${Date.now()}-${Math.random().toString(36).slice(2)}.json`)
  const configFile = `${requestFile}.cfg`
  fs.writeFileSync(requestFile, resolveRequestAttachments(request, dataDir))
  fs.writeFileSync(
    configFile,
    JSON.stringify({
      baseUrl: config.baseUrl,
      apiKey: config.apiKey,
      model: config.model,
      headers: config.headers,
      sessionId: currentSessionId,
      timeoutMs: llmTimeoutMs,
    }),
  )
  try {
    return dispatchLlmFetch(requestFile, configFile)
  } finally {
    for (const file of [requestFile, configFile]) fs.rmSync(file, { force: true })
  }
}

function llmWithRetry(request: string): string {
  let lastError = 'unknown llm error'
  for (let attempt = 0; attempt <= LLM_MAX_RETRIES; attempt += 1) {
    if (readCancel()) return cancelledChunks()
    let text = ''
    let fed = 0
    try {
      ;({ text, fed } = realLlm(request))
    } catch (error) {
      text = JSON.stringify({ error: `llm dispatch failed: ${String((error as Error)?.message ?? error)}` })
    }
    // Chunks already streamed into the live attempt cannot be replayed: a
    // retry would duplicate the prefix the user watched. Surface the failure.
    if (fed > 0) return text
    let parsed: unknown
    try {
      parsed = JSON.parse(text)
    } catch {
      return text
    }
    if (Array.isArray(parsed)) return text
    lastError = String((parsed as { error?: string })?.error ?? 'unknown llm error')
    if (attempt < LLM_MAX_RETRIES && isRetryableLlmError(lastError)) {
      const delay = LLM_RETRY_BASE_MS * 2 ** attempt
      log(`llm attempt ${attempt + 1} failed (${lastError}); retrying in ${delay}ms`)
      workerSleep(delay)
      continue
    }
    return text
  }
  return JSON.stringify({ error: lastError })
}

// --- decision protocol ---------------------------------------------------------

let decisionSeq = 0

// Parks inside Atomics.wait while the main thread collects the answer (its
// onDecision handler), writes it into shared memory, stores the decision
// state to "answer ready" and notifies. An empty answer degrades to
// `{"action":"cancel"}` inside the seam.
function waitDecision(): string {
  Atomics.wait(i32, SAB.decisionState, 1)
  Atomics.store(i32, SAB.decisionState, 0)
  const length = Atomics.load(i32, SAB.answerLength)
  Atomics.store(i32, SAB.answerLength, 0)
  return length > 0 ? new TextDecoder().decode(answerBytes.subarray(0, length)) : ''
}

// --- host seams ---------------------------------------------------------------

type PluginManifestEntry = { skills?: { path: string }[]; tools?: { handler?: string; entryId?: string }[] }

function pluginManifest(): PluginManifestEntry[] {
  return Array.isArray(config.plugins) ? (config.plugins as PluginManifestEntry[]) : []
}

function pluginSkillDirs(): string[] {
  return pluginManifest().flatMap((plugin) => (plugin.skills ?? []).map((skill) => skill.path))
}

// Pre-import every enabled plugin tool handler so the blocking host_exec
// seam (op "plugin_tool") can dispatch synchronously. Handler contract:
// a default-export function (args) => any JSON value, synchronous. Handlers
// mount at boot only (the import must finish before abi_init).
const pluginHandlers = new Map<string, (args: Record<string, unknown>) => unknown>()
for (const plugin of pluginManifest()) {
  for (const tool of plugin.tools ?? []) {
    if (!tool.handler || !tool.entryId) continue
    try {
      const mod = (await import(pathToFileURL(tool.handler).href)) as { default?: unknown }
      if (typeof mod.default === 'function') {
        pluginHandlers.set(tool.entryId, mod.default as (args: Record<string, unknown>) => unknown)
      } else {
        log(`plugin handler ${tool.entryId} has no default function export`)
      }
    } catch (error) {
      log(`plugin handler ${tool.entryId} failed to import: ${String((error as Error)?.message ?? error)}`)
    }
  }
}

const exec = createExecSeam({
  // Plugin-contributed skill directories rank between the custom and the user
  // roots, in manifest order.
  skillRoots: () => skillRootsFor(dataDir, pluginSkillDirs()),
  pluginHandlers,
  log,
})

const hostSeams: WasmHostSeams = {
  emit: (json) => post({ type: 'event', json }),
  llm_request: (request) => {
    if (readCancel()) {
      return cancelledChunks()
    }
    if (config.mode !== 'openai') {
      return mockLlm(request, {
        delayMs: mockDelayMs,
        cancelled: readCancel,
      })
    }
    return llmWithRetry(request)
  },
  now_ms: () => nowMs(),
  decision_request: (json) => {
    const id = (decisionSeq += 1)
    Atomics.store(i32, SAB.decisionState, 1)
    Atomics.store(i32, SAB.answerLength, 0)
    post({ type: 'decision-request', id, payload: JSON.parse(json) })
    const answer = waitDecision()
    log(`decision #${id} answered with ${answer.length} bytes`)
    return answer === '' ? '{"action":"cancel"}' : answer
  },
  read_session_file: (id) => store.read(id),
  write_session_file: (id, content) => store.write(id, content),
  append_session_file: (id, content) => store.append(id, content),
  list_session_ids: () => JSON.stringify(store.list()),
  remove_session_file: (id) => store.remove(id),
  exec: exec.exec,
}

// --- boot ----------------------------------------------------------------------

const instance = await loadHarnessWasm({ host: hostSeams, logger: log, wasmPath, stringFixWasmPath })
const abi = instance.exports as unknown as HarnessExports
log('wasm loaded:', Object.keys(abi).join(', '))

const init = JSON.parse(abi.abi_init(JSON.stringify({
  provider: config.provider,
  model: config.model,
  compactionThreshold: config.compactionThreshold,
  plugins: config.plugins ?? [],
  mcp: config.mcp ?? [],
})) as string) as { ok: boolean; data?: unknown; error?: string }
if (!init.ok) {
  post({ type: 'fatal', error: `abi_init failed: ${init.error}` })
  process.exit(1)
}
log(`harness initialized (provider=${config.provider ?? 'default'} model=${config.model ?? 'default'})`)

function statusSnapshot(): StatusInfo {
  return (JSON.parse(abi.abi_status('') as string) as { ok: boolean; data: StatusInfo }).data
}
post({ type: 'ready', status: statusSnapshot() })

// --- message loop ---------------------------------------------------------------

// The wasm llm request payload carries no session id, but gateways want a
// stable per-conversation marker. The turn entry points all take the
// sessionId as args[0], so capture it here.
const SESSION_SCOPED_FNS = new Set(['abi_send_message', 'abi_send_message_parts', 'abi_compact_session'])
let currentSessionId = ''

parentPort!.on('message', async (message: WorkerInMessage) => {
  if (message.type === 'shutdown') {
    // Clean shutdown (the facade only asks when no call is in flight): reap
    // the background jobs, then stop this thread.
    try {
      await exec.dispose()
    } finally {
      process.exit(0)
    }
    return
  }
  if (message.type === 'config') {
    try {
      config = { ...config, ...message.config }
      const result = JSON.parse(abi.abi_set_llm_config(JSON.stringify(config)) as string) as {
        ok: boolean
        data?: unknown
        error?: string
      }
      if (result.ok) {
        post({ type: 'result', id: message.id, ok: true, data: result.data })
      } else {
        post({ type: 'result', id: message.id, ok: false, error: result.error ?? 'config failed' })
      }
    } catch (error) {
      post({ type: 'result', id: message.id, ok: false, error: String((error as Error)?.message ?? error) })
    }
    return
  }
  if (message.type === 'call') {
    const { id, fn, args } = message
    try {
      if (SESSION_SCOPED_FNS.has(fn) && typeof args[0] === 'string' && args[0]) {
        currentSessionId = args[0]
      }
      const raw = abi[fn](...args) as string
      const parsed = JSON.parse(raw) as { ok: boolean; data?: unknown; error?: string }
      if (parsed.ok) {
        post({ type: 'result', id, ok: true, data: parsed.data })
      } else {
        post({ type: 'result', id, ok: false, error: parsed.error ?? 'harness call failed' })
      }
    } catch (error) {
      post({ type: 'result', id, ok: false, error: String((error as Error)?.message ?? error) })
    }
    post({ type: 'status', status: statusSnapshot() })
  }
})
