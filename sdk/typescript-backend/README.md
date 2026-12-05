# @dodobit/harness-backend

Embed the **dodobit harness wasm core** in any Node.js backend. The harness
foundation is a MoonBit module compiled to WebAssembly (`vendor/harness.wasm`,
built from this repository's `abi` package); this package loads it in a worker
thread, implements the blocking host seams in TypeScript, and exposes the
whole harness through **typed interfaces** — no HTTP service required.

```ts
import { startHarness } from '@dodobit/harness-backend'

const harness = await startHarness({
  dataDir: './.dodobit-data',   // sessions/, attachments/, skills/ live here
  config: { mode: 'mock' },     // or { mode: 'openai', baseUrl, apiKey, model }
})

const { sessionId } = await harness.createSession('/path/to/project')

harness.onEvent((frame) => {
  if (frame.type === 'session-event') console.log(frame.event.type, frame.sessionId)
})

harness.onDecision((request) => {
  // approvals ({kind:'approval', body.toolName}) and questions ({kind:'questions'})
  return { action: 'allow' }
})

const turn = await harness.sendMessage(sessionId, '你好 harness') // settles after turn/end
await harness.close()
```

## Architecture

```
backend code ── typed facade (src/backend.ts)
                 │ worker_threads + MessagePort ({call} → {result|event|log|status})
                 ▼
     harness worker (src/runtime/worker.ts) — owns the wasm instance
                 │ WebAssembly.instantiate — imports: host seams · moonbit time ·
                 │ console · wasm:js-string (+ stringfix helper) · "_" globals
                 ▼
     vendor/harness.wasm — moonc link-core of the abi package
```

The agent loop inside wasm is synchronous: a turn blocks the worker thread for
its whole duration, which is why the module lives on a worker thread while the
embedder's event loop stays responsive. Events emitted mid-turn reach
`onEvent` listeners immediately (the streaming path).

**Host seams** (all synchronous, mirroring `abi/host_wasm.mbt`):

| Seam | Implementation |
|---|---|
| `emit` | `postMessage` → typed `onEvent` frames (`session-event`, `agent-notification`, `warning`) |
| `llm_request` | mock mode: the deterministic mock LLM (`/` command language); openai mode: one-shot `llm-fetch` child, stdout drained synchronously, each NDJSON record fed live back into wasm via `abi_llm_stream_feed`, exponential retry on 408/409/429/5xx |
| `decision_request` | SAB mailbox: the worker parks on `Atomics.wait`; the facade's `onDecision` handler writes the answer into shared memory and notifies (no handler ⇒ cancel) |
| session files | `node:fs` sync JSONL under `<dataDir>/sessions/<id>.jsonl` (line 1 header, then event rows) |
| `now_ms` | `Date.now()` (BigInt across the i64 boundary) |
| `exec` | shell/read/write/edit/glob/grep (with caps, sha256 read-before-write observation policy, result-time diffs), `job_spawn`/`job_read`/`job_kill` (256 KiB live windows), `skill_roots`/`list_dir`/`read_text` |

## Public interface

`startHarness(options)` / `HarnessBackend`:

```ts
// system
status(): Promise<StatusInfo>
lastStatus(): StatusInfo | null
setLlmConfig(patch: HarnessConfig): Promise<{ provider: string; model: string }>
setApprovalPolicy(policy: 'ask' | 'never'): Promise<{ policy: 'ask' | 'never' }>
setToolMode(sessionId: string, mode: 'native' | 'ptc'): Promise<unknown>
// sessions
createSession(cwd?: string): Promise<{ sessionId: string; createdAt: number }>
listSessions(): Promise<SessionMeta[]>
getSessionEvents(sessionId: string): Promise<HarnessEvent[]>
sendMessage(sessionId: string, text: string): Promise<TurnResult>
sendMessageParts(sessionId: string, text: string, parts: SendPart[]): Promise<TurnResult>
renameSession(sessionId: string, title: string): Promise<{ sessionId: string; title: string }>
deleteSession(sessionId: string): Promise<{ deleted: true; sessionId: string }>
forkSession(sessionId: string, boundary?: number | null): Promise<ForkResult>
compactSession(sessionId: string): Promise<unknown>
listSkills(sessionId?: string): Promise<SkillEntry[]>
// uploads
uploadFile(bytes: Uint8Array | ArrayBuffer, name: string, options?: { mediaType?: string }): Promise<UploadResult>
getAttachment(attachmentId: string, name?: string): Uint8Array
listReferences(sessionId?: string, query?: string): Promise<ReferenceCandidate[]>
// live surfaces
onEvent(listener: (frame: EmitFrame) => void): () => void
onDecision(handler: (request: DecisionRequest) => DecisionAnswer | Promise<DecisionAnswer>): () => void
cancel(): void
close(): Promise<void>
```

Every method maps 1:1 to a wasm `abi_*` export and rejects with
`HarnessBackendError` on `{ok:false, error}` envelopes. Upload receipts are
in-memory and resolve to durable `sha256:` attachment refs in
`sendMessageParts`. Turns serialize (the wasm world is single-threaded); a
second `sendMessage` waits for the first.

## Build & test

```bash
npm install
npm run build:wasm   # moon build abi --target wasm-gc + moonc link-core → vendor/ (needs moon on PATH)
npm test             # node --test (unit + worker-backed integration)
npm run check        # tsc --noEmit (the typed-interface gate)
npm run conformance  # full scenario against the wasm core (mock LLM)
```

Requires Node ≥ 22 (raw `.ts` sources run on the native type-stripping
runtime; no build step, no runtime dependencies).

## Deliberate deviations

- **No HTTP/WS layer** — this package is the in-process wasm core; the
  networked service lives in `service/` (native MoonBit) and the desktop host.
- **PTC `run_code` is not executable** and **`mcp_tool` refuses** (no PTC
  sandbox / MCP manager in this embedder); both answer clear error envelopes.
- **Plugin tool handlers** can be pre-imported and dispatched through the
  `exec` seam's `plugin_tool` op (pass a `pluginHandlers` map through
  `HarnessOptions` → worker); npm-domain plugin installation is out of scope.
- **glob/grep** walk the tree with JS RegExp (no bundled ripgrep); the
  read-before-write observation policy, output caps, and result-time diffs
  mirror the desktop host's local-exec seam.
