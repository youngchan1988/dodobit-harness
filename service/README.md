# dodobit native service (MoonBit, native target)

The backend service for dodobit, ported from dodobit-desktop's Node.js
service layer (`service/host.mjs` + `harness-worker.mjs` + companions) into
**two MoonBit native binaries** in this repository:

```
cmd/service   host process  (async MoonBit on moonbitlang/async)
cmd/worker    worker process (sync MoonBit linking the harness `abi`)
```

The host implements the adapter contract in [`sdk/CONTRACT.md`](../sdk/CONTRACT.md):
an HTTP + WebSocket JSON API bound to `127.0.0.1` with the
`{ok, data | error}` envelope — the same surface the six client SDKs
(TypeScript / Go / Rust / Dart / Python / MoonBit) target.

## Architecture

The JS reference ran the agent harness in a worker thread and parked it on
`Atomics`. The native port keeps the same topology with processes instead of
threads (`moonbitlang/async` is a single-threaded cooperative runtime, so a
blocking turn must live outside the event loop):

```
HTTP/WS clients (SDKs)
   │ http://127.0.0.1:<port>, ws://…/ws
┌──┴──────────────────────────── host (cmd/service, async) ──────────────┐
│ route table · envelope · config · workspaces.json · attachments store  │
│ skills manage · plugin registry · plugin market · MCP manager          │
│ mock LLM + endpoint probe · decisions · event bus (WS fan-out)         │
│ exec ops: shell/read/write/edit/glob/grep/jobs (async fs + processes)  │
└──┬──────────────────────────────────────────────────┬──────────────────┘
   │ control channel: worker stdin/stdout, NDJSON      │ seam socket: one
   │ (init / call / config → ready / result / event)   │ loopback TCP, the
   │                                                   │ worker blocks on it
┌──┴──────────────────── worker (cmd/worker, sync) ───┴──────────────────┐
│ harness `abi` world booted via abi_init_with_io(HostIo, config)        │
│ every seam crossing (fs / exec / llm / decision) rides the socket;     │
│ the LLM seam feeds streamed chunks re-entrantly via                    │
│ abi_llm_stream_feed while the request is parked (llm-fetch parity)     │
└────────────────────────────────────────────────────────────────────────┘
```

Supporting packages: `service/proto` (wire codecs, pure), `service/shim`
(the worker's C stubs: wall-clock + blocking TCP line reader), `service/host`
(everything above). `service/dev/` holds the development drivers
(`drive-worker.mjs`, `e2e-conformance.mjs`).

## Build & run

```bash
moon build cmd/service cmd/worker --target native

DODOBIT_WORKER_PATH=$PWD/_build/native/debug/build/cmd/worker/worker.exe \
DODOBIT_SERVICE_PORT=31080 \
DODOBIT_DATA_DIR=$HOME/.dodobit-harness \
  ./_build/native/debug/build/cmd/service/service.exe
# → HOST_READY port=31080 (stderr)
```

Environment: `DODOBIT_SERVICE_PORT` (default 31080, `0` = ephemeral),
`DODOBIT_DATA_DIR` (default `~/.dodobit-harness`),
`DODOBIT_WORKER_PATH` (required — the worker binary),
`DODOBIT_MOCK_DELAY_MS` (mock LLM streaming pause, used by the E2E).

Data dir layout mirrors the reference: `sessions/<id>.jsonl` (JSONL logs),
`config.json`, `workspaces.json`, `skills/` (writable skill root),
`attachments/v1/{objects,files}` (content-addressed).

## Tests

- Package unit tests: `moon test --target native` (proto codecs, mock LLM
  command language, regex engine, diff, exec ops against temp dirs,
  background jobs, plus two live integration tests — set
  `DODOBIT_TEST_WORKER=<worker binary>` to enable those).
- **E2E gate**: `node service/dev/e2e-conformance.mjs` boots the native
  service and runs the six SDK conformance runners against it. All six pass
  (TypeScript / Python / Go / Rust / Dart / MoonBit — 47 assertions each).

## Deliberate deviations from the JS reference

- **Two processes, not threads + SAB**: the SAB decision mailbox became the
  seam socket (one NDJSON loopback connection; the worker blocks on it).
  Same request/response semantics, including cancel-mid-stream (`abort`
  frames → the worker returns the `cancelled` chunk records) and decision
  abandonment (`{"action":"cancel"}`).
- **PTC `run_code` is not executable**: the JS sandbox evals TypeScript in a
  Node sub-worker. The native service has no JS engine; `ptc_run` returns a
  clear error. `setToolMode("ptc")` works (the conformance exercises it);
  programs themselves are not run.
- **Plugin handlers are MoonBit, statically linked**: builtin plugin bundles
  are projected from a MoonBit registry (`plugins_bundles`), with
  `dodobit-time` as the reference bundle. npm-domain operations
  (registry/git/tarball install, update) are refused with the reference's
  error codes (`plugin/not-removable`, …); the install-job routes exist and
  answer, so SDK request shapes stay compatible.
- **Plugin market indexes** are fetched/validated over HTTP and persisted in
  `config.json`; npm-registry detail fallbacks (unpkg/npmmirror) are not
  implemented — detail answers from the index document only.
- **OpenAI provider mode** accepts config (`mode`/`baseUrl`/`apiKey`) and the
  `/api/endpoint/models` probe performs real HTTPS GETs; the streaming
  chat-completions dispatch for `mode:"openai"` turns is the remaining gap —
  mock mode drives everything (and is what the conformance suite uses).
- **grep regexes** run on the port's own compact engine (see
  `service/host/regex.mbt`): literals, classes, anchors, quantifiers,
  alternation, groups — the JS host used JS RegExp; ripgrep-only constructs
  were already a documented deviation there.
- Session-file writes use append-with-`OpenOrCreate` (libuv's append mode
  otherwise truncates), keeping the JSONL log shape byte-identical.
