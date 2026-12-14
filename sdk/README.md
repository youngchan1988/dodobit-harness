# Language interface adapters (client SDKs)

Interface adapters for the dodobit harness host service
(`dodobit-desktop/service/host.mjs` — HTTP + WebSocket JSON API), one per
language, all exposing the **same surface**:

| Directory | Language | Package | Runtime deps |
|---|---|---|---|
| [`typescript/`](typescript/) | TypeScript | `@dodobit/harness-client` | none (fetch + native WebSocket, Node ≥22) |
| [`go/`](go/) | Go | `dodobit/harness-client` | `github.com/gorilla/websocket` |
| [`rust/`](rust/) | Rust | `harness-client` crate | `ureq`, `tungstenite`, `serde_json` |
| [`dart/`](dart/) | Dart | `dodobit_harness_client` | none (`dart:io`) |
| [`python/`](python/) | Python | `dodobit-harness-client` | `websocket-client` (HTTP via stdlib) |
| [`moonbit/`](moonbit/) | MoonBit | `dodobit/harness-client` | none (`moon --target js` + Worker/SAB glue) |

[`CONTRACT.md`](CONTRACT.md) is the single source of truth for the shared
adapter surface: envelope/error semantics (§1), every service route mapped to
an adapter method (§2), the WebSocket frame vocabulary (§3), and the
conformance scenario every adapter must pass against a live host (§4).
The TypeScript adapter is the reference implementation.

[`typescript-backend/`](typescript-backend/) is **not** one of the language
adapters: it is an in-process embedder for Node.js backends that loads the
harness `.wasm` core directly (`@dodobit/harness-backend`, typed interfaces
over the `abi_*` exports — no HTTP service). See its README for the API.

The same in-process embedding exists for three more languages:
[`rust-backend/`](rust-backend/) (crate `harness-backend`, wasmtime),
[`go-backend/`](go-backend/) (module `dodobit/harness-backend`, wazero) and
[`dart-backend/`](dart-backend/) (package `dodobit_harness_backend`,
`wasm_run`). They are not HTTP adapters and ignore `HARNESS_SERVICE_URL`; each
loads the core from [`wasm-core/`](wasm-core/) and exposes the same facade
(24 operations).

Each SDK ships:

- **Client** — one method per service route (system, sessions, messages +
  parts, uploads, references, skills, workspaces, plugins + install jobs, MCP,
  plugin market, providers, config, policy, decisions).
- **Stream client** — WebSocket frames (`hello`, `session-event`,
  `agent-notification`, `decision-request`, broadcasts, ping/pong) with a
  `waitFor(predicate, timeout)` helper.
- **Unit tests** — envelope handling, error mapping, and per-method HTTP
  shapes against an in-process mock service.
- **Conformance runner** — the §4 scenario driven against a live service
  (mock LLM), selected via `HARNESS_SERVICE_URL`.

## Running the tests

```bash
# TypeScript (unit + conformance)
cd sdk/typescript && node --test test/*.test.ts
node /tmp/boot-host.mjs &   # or sdk/verify-all.mjs, which boots one for you
HARNESS_SERVICE_URL=http://127.0.0.1:<port> node conformance.ts

# Go
cd sdk/go && go vet ./... && go test ./...
HARNESS_SERVICE_URL=http://127.0.0.1:<port> go run ./cmd/conformance

# Rust
cd sdk/rust && cargo test
HARNESS_SERVICE_URL=http://127.0.0.1:<port> cargo run --example conformance

# Dart
cd sdk/dart && dart pub get && dart test
HARNESS_SERVICE_URL=http://127.0.0.1:<port> dart run example/conformance.dart

# Python
cd sdk/python && python3 -m unittest discover -s tests
HARNESS_SERVICE_URL=http://127.0.0.1:<port> python3 conformance.py

# MoonBit (js target; the glue preload provides the sync transport)
cd sdk/moonbit && moon test
HARNESS_SERVICE_URL=http://127.0.0.1:<port> \
NODE_OPTIONS="--require $PWD/glue.cjs" moon run --target js conformance
```

## One-shot cross-language verification

`verify-all.mjs` boots **one** harness host (scratch port + data dir, mock
LLM) and runs all four conformance runners against it sequentially:

```bash
node sdk/verify-all.mjs            # full run, builds each adapter first
node sdk/verify-all.mjs --skip-build
node sdk/verify-all.mjs --only ts,go
```

Exit code 0 means every adapter passed every check against the same live
service instance.
