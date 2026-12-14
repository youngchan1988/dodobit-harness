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
                 │ worker_threads + MessagePort ({call|config|shutdown} → {result|event|log|status})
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
`onEvent` listeners immediately (the streaming path), and by the time
`sendMessage` resolves the turn's event stream — including `turn/end` — has
already been delivered.

**Host seams** (all synchronous, mirroring `abi/host_wasm.mbt`):

| Seam | Implementation |
|---|---|
| `emit` | `postMessage` → typed `onEvent` frames (`session-event`, `agent-notification`, `warning`) |
| `llm_request` | mock mode: the deterministic mock LLM (`/` command language); openai mode: one-shot `llm-fetch` child, stdout drained synchronously, each NDJSON record fed live back into wasm via `abi_llm_stream_feed`, exponential retry on 408/409/429/5xx |
| `decision_request` | shared-memory mailbox: the worker parks on `Atomics.wait`; the facade's `onDecision` handler writes the answer into shared memory and notifies (no handler ⇒ cancel) |
| session files | `node:fs` sync JSONL under `<dataDir>/sessions/<id>.jsonl` (line 1 header, then event rows) |
| `now_ms` | `Date.now()` (BigInt across the i64 boundary) |
| `exec` | shell/read/write/edit/glob/grep (with caps, sha256 read-before-write observation policy, result-time diffs), `job_spawn`/`job_read`/`job_kill` (256 KiB live windows, process-group signals), `skill_roots`/`list_dir`/`read_text`, `plugin_tool` |

## Public interface

`startHarness(options)` / `HarnessBackend`:

```ts
// system
status(): Promise<StatusInfo>
lastStatus(): StatusInfo | null                 // last pushed snapshot, no round-trip
get config(): HarnessConfig                    // start config + every setLlmConfig patch
readonly dataDir: string
setLlmConfig(patch: HarnessConfig): Promise<{ provider: string; model: string }>
setApprovalPolicy(policy: 'ask' | 'never'): Promise<{ policy: 'ask' | 'never' }>
setToolMode(sessionId: string, mode: 'native' | 'ptc'): Promise<{ mode: 'native' | 'ptc' }>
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
// uploads (synchronous: local content-addressed storage)
uploadFile(bytes: Uint8Array | ArrayBuffer, name: string, options?: { mediaType?: string }): UploadResult
getAttachment(attachmentId: string, name?: string): Uint8Array
listReferences(sessionId?: string, query?: string): Promise<ReferenceCandidate[]>
// live surfaces
onEvent(listener: (frame: EmitFrame) => void): () => void
onDecision(handler: (request: DecisionRequest) => DecisionAnswer | Promise<DecisionAnswer>): () => void
cancel(): void
close(): Promise<void>
```

Every RPC method maps 1:1 to a wasm `abi_*` export and rejects with
`HarnessBackendError` on `{ok:false, error}` envelopes; the `error` string
doubles as the code (e.g. `"unknown session: s1"`). Turns serialize (the wasm
world is single-threaded): a second `sendMessage` waits for the first.

### Options

| Option | Meaning |
|---|---|
| `dataDir` | Session JSONL files, attachments, and the writable skill root; created if missing |
| `config` | `{ mode, provider, model, baseUrl, apiKey, headers, compactionThreshold, plugins, mcp }` — `plugins` / `mcp` are boot-time manifests mounted by `abi_init` (not hot-reloadable) |
| `wasmPath` / `stringFixWasmPath` | Override the bundled `vendor/*.wasm` |
| `mockDelayMs` | Pause before each mock LLM answer, so embedders can observe events mid-turn |
| `maxLlmRetries` / `llmRetryBaseMs` / `llmTimeoutMs` | OpenAI mode retry and deadline knobs (default 3 / 500 ms / 300 000 ms; `DODOBIT_LLM_*` env vars are the fallback) |
| `bootTimeoutMs` | How long boot may take before `startHarness` rejects (default 30 000) |
| `logger` | Worker log sink (wasm console output + lifecycle logs) |

### Lifecycle & teardown

- **`close()` never waits for a turn.** Queued and in-flight calls reject with
  `backend closed`; those rejections are marked handled, so an un-awaited call
  cannot take the embedder's process down at teardown. An idle worker shuts
  down cleanly and reaps the background jobs it spawned (SIGTERM, then SIGKILL
  to the whole process group). A running turn is terminated — a running LLM
  request's child is killed first so the worker's blocking read ends — and a
  worker stuck inside a synchronous shell command is detached after 5 s (that
  command may outlive `close()`; it is bounded by its own timeout).
- **`cancel()`** sets the flag the LLM seam checks at its next dispatch
  boundary; the worker runs one turn at a time, so it applies to whichever
  turn is in flight. The mock answers immediately; an openai request is
  abandoned at the next retry boundary.
- **Decisions**: `onDecision` handlers may be async. A missing handler, a
  throwing handler, or an answer that does not serialize all degrade to
  `{"action":"cancel"}` rather than leaving the turn parked.
- **Crashes**: if the worker dies or boot times out, pending and later calls
  reject (`worker exited …`, `boot timeout`) instead of hanging.

### Attachments

`uploadFile` stores bytes content-addressed under
`<dataDir>/attachments/v1/{objects,files}` and returns an in-memory receipt
(valid until `close`) plus the durable `sha256:<hex>` ref.
`sendMessageParts` resolves receipts into those refs before the ABI call.
`getAttachment` reads bytes back: images by id, files by `name` (or without
one when exactly one leaf is stored under the digest).

## Build & test

```bash
npm install
npm run build:wasm   # moon build abi --target wasm-gc + moonc link-core → vendor/
npm test             # node --test (unit + worker-backed integration)
npm run check        # tsc --noEmit (the typed-interface gate)
npm run conformance  # full scenario against the wasm core (mock LLM)
```

`build:wasm` needs the MoonBit toolchain (`moon`/`moonc`) and runs
`moon clean` in the repository root, which clears the shared `_build` cache.

### Runtime requirement & distribution

The package ships raw `.ts` sources (`exports` → `src/index.ts`); it needs
Node's built-in type stripping, **Node ≥ 22.18** (or ≥ 23.6; on 22.6–22.17 run
the embedder with `--experimental-strip-types` — the worker and the spawned
`llm-fetch` child inherit `process.execArgv`, so one flag covers both).

Node does **not** strip types for files inside `node_modules`, so install this
package through a **symlinked path** — npm workspaces, a `file:` dependency, or
`npm link` — rather than a registry tarball. For a regular tarball install,
build the package to JavaScript first (the `tsc` setup is already here; compile
`src/` with your own `outDir` and point `exports` at the output).

## Deliberate deviations

- **No HTTP/WS layer** — this package is the in-process wasm core; the
  networked service lives in `service/` (native MoonBit) and the desktop host.
- **PTC `run_code` is not executable** and **`mcp_tool` refuses** (no PTC
  sandbox / MCP manager in this embedder); both answer clear error envelopes.
  `setToolMode('ptc')` still applies (the conformance exercises the mode).
- **Plugin tool handlers** ride the boot-time manifest: each entry may carry
  `{ entryId, handler: '<module path>' }`; the worker pre-imports each module's
  default-export `(args) => json` function at boot and dispatches it through
  the `exec` seam's `plugin_tool` op. Plugin-contributed skill directories are
  read from `plugins[].skills[].path`. npm-domain plugin installation is out of
  scope.
- **glob/grep** walk the tree with JS RegExp (no bundled ripgrep); the
  read-before-write observation policy, output caps, and result-time diffs
  mirror the desktop host's local-exec seam.
