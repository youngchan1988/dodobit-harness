# harness-backend (Go)

Embed the dodobit harness wasm core in Go backends. The harness foundation is
a MoonBit module compiled to WebAssembly
(`sdk/wasm-core/vendor/harness.nongc.wasm`); this module loads it with pure-Go
[`wazero`](https://github.com/tetratelabs/wazero), implements the blocking host
seams in Go, and drives the `abi_*` exports through a typed facade.

```go
backend, err := harness.Start(ctx, harness.Options{DataDir: "./.dodobit-data"})
if err != nil { return err }
defer backend.Close()

unsubscribe := backend.OnEvent(func(frame harness.EmitFrame) { /* ... */ })
defer unsubscribe()
unsubscribeDecisions := backend.OnDecision(func(request harness.DecisionRequest) harness.DecisionAnswer {
	if request.Kind == "approval" { return harness.Allow() }
	return harness.Cancel()
})
defer unsubscribeDecisions()

session, err := backend.CreateSession(ctx, "/path/to/project")
turn, err := backend.SendMessage(ctx, session.SessionID, "你好 harness") // settles after turn/end
```

## Architecture

```
embedder code ── typed facade (backend.go)
                  │ command channel · event list · decision callback
                  ▼
     wasm host goroutine (runtime.go) ── owns the wazero module
                  │ imports: host seams · time · spectest
                  ▼
     core/harness.wasm ── non-GC core, memory exported
```

One goroutine owns the wasm module; the agent loop blocks it for a whole turn,
so facade calls are serialized through it (a mutex keeps callers ordered).
Events and decision requests are delivered inline from the host seams, so
listeners run on the wasm goroutine and must not call back into the backend.

**String bridge:** MoonBit objects are `[header][length][payload]` and cross the
boundary as payload pointers. `String` payloads are UTF-16LE; host-import stubs
exchange UTF-8 `Bytes`. The core exports `abi_host_alloc_bytes` /
`abi_host_bytes_to_string` so the host can build MoonBit values safely.

## Public interface

`Start(ctx, options)` returns `*Backend`:

| Area | Methods |
|---|---|
| system | `Status`, `LastStatus`, `Config`, `DataDir`, `SetLLMConfig`, `SetApprovalPolicy`, `SetToolMode` |
| sessions | `CreateSession`, `ListSessions`, `GetSessionEvents`, `SendMessage`, `SendMessageParts`, `RenameSession`, `DeleteSession`, `ForkSession`, `CompactSession`, `ListSkills` |
| uploads | `UploadFile`, `GetAttachment`, `ListReferences` |
| live | `OnEvent`, `OnDecision`, `Cancel`, `Close` |

Every call maps 1:1 to a wasm `abi_*` export and fails with `*harness.Error`
on an `{ok:false,error}` envelope (the envelope error string doubles as the
code). `Config` is a dynamic record so unknown fields survive.

## Options

| Option | Meaning |
|---|---|
| `DataDir` | Session JSONL files, attachments and the writable skill root |
| `WasmPath` | Override the bundled core |
| `Config` | mode, provider, model, baseUrl, apiKey, headers, compactionThreshold, plugins, mcp |
| `MockDelay` | Pause before each mock LLM answer |
| `MaxLLMRetries` / `LLMRetryBase` / `LLMTimeout` | OpenAI-mode knobs (`DODOBIT_LLM_*` env fallbacks) |
| `BootTimeout` | Boot deadline (default 30 s) |
| `Logger` | Log sink |

## Behaviour notes

- `Cancel()` sets a flag the LLM seam checks at dispatch and after the mock
  pause; it applies to the turn in flight.
- `Close()` rejects later calls, asks the host goroutine to shut down (reaping
  background jobs), and waits up to 5 s.
- Decision handlers and event listeners must not re-enter the backend (they run
  on the wasm goroutine, inside a call).

## Deviations from the TypeScript backend

- No `plugin_tool` handler registry yet (`no plugin handler for <id>`).
- `glob`/`grep` use Go's `regexp` (RE2, not JavaScript `RegExp`).
- Image uploads are stored as-is; dimensions are sniffed from the header.
- `ptc_run` and `mcp_tool` refuse with clear error envelopes.

## Build & test

```bash
go vet ./... && go test ./...
go run ./cmd/conformance   # full scenario (mock LLM), exit 0 on success
```

The core is embedded with `//go:embed core/harness.wasm`. Network access to
the Go proxy is via `goproxy.cn` on this machine.

## Phase 0 record (2026-12-14)

- **Engine:** `github.com/tetratelabs/wazero` v1.12.0 (pure Go, no cgo).
  `wasmtime-go` v1.0.0 was rejected: it exposes no externref/GC host APIs, so
  it cannot implement the js-string bridge.
- **Core:** `sdk/wasm-core/vendor/harness.nongc.wasm`
  (sha256 `33e698de1585b000d56f199096195061ee2e2cd36007844b933d47822afc601d`).
  Wazero cannot parse wasm-gc modules, so the non-GC variant is required.
- **abi change required:** `abi/host_wasm.mbt` declares the `host` stubs per
  target (`Bytes` + `#borrow`/`#unsafe_skip_stub_check` for `wasm`, unchanged
  `String` externs for `wasm-gc`), and `abi/host_wasm_alloc.mbt` adds the two
  allocation helpers (both `#cfg(target="wasm")`). Native and wasm-gc paths
  were re-verified (1,709 native tests; the TypeScript backend's 55 tests
  against a rebuilt js-string core).
