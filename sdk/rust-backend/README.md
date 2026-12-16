# harness-backend (Rust)

Embed the dodobit harness wasm core in Rust backends. The harness foundation
is a MoonBit module compiled to WebAssembly
(`sdk/wasm-core/vendor/harness.nongc.wasm`); this crate loads it with
[`wasmtime`](https://crates.io/crates/wasmtime), implements the blocking host
seams in Rust, and drives the `abi_*` exports through a typed, thread-safe
facade.

```rust
use harness_backend::{DecisionAnswer, HarnessBackend, HarnessOptions};

let backend = HarnessBackend::start(HarnessOptions::default())?;

let _events = backend.on_event(|frame| println!("{frame:?}"));
let _decisions = backend.on_decision(|request| {
    if request.kind == "approval" { DecisionAnswer::allow() } else { DecisionAnswer::cancel() }
});

let session = backend.create_session(Some("/path/to/project"))?;
let turn = backend.send_message(&session.session_id, "你好 harness")?; // settles after turn/end
backend.close();
```

## Architecture

```
embedder code ── typed facade (src/backend.rs)
                  │ command channel · event queue · decision callback
                  ▼
     wasm host thread (src/runtime/host.rs) ── owns the wasmtime store
                  │ imports: host seams · time · spectest
                  ▼
     vendor/harness.wasm ── non-GC core, memory exported
```

One dedicated thread owns the wasm store; the agent loop blocks it for a whole
turn, which is why it lives off the caller's thread. Facade calls serialize
through a mutex and are executed on that thread. Events and decision requests
are delivered inline from the host seams, so listeners run on the wasm thread.

**String bridge:** MoonBit objects in the core are
`[header][length][payload]` and cross the boundary as payload pointers.
`String` payloads are UTF-16LE; host-import stubs exchange UTF-8 `Bytes`. The
core exports `abi_host_alloc_bytes` / `abi_host_bytes_to_string` so the host
can build MoonBit values without knowing the allocator.

## Public interface

`HarnessBackend::start(options)` then:

| Area | Methods |
|---|---|
| system | `status`, `last_status`, `config`, `data_dir`, `set_llm_config`, `set_approval_policy`, `set_tool_mode` |
| sessions | `create_session`, `list_sessions`, `get_session_events`, `send_message`, `send_message_parts`, `rename_session`, `delete_session`, `fork_session`, `compact_session`, `list_skills` |
| uploads | `upload_file`, `get_attachment`, `list_references` |
| live | `on_event`, `on_decision`, `cancel`, `close` |

Every call maps 1:1 to a wasm `abi_*` export and fails with
`HarnessError` on an `{ok:false,error}` envelope; the envelope error string
doubles as the code.

## Options

| Option | Meaning |
|---|---|
| `data_dir` | Session JSONL files, attachments and the writable skill root |
| `wasm_path` | Override the bundled core |
| `config` | `HarnessConfig`: mode, provider, model, base URL/key, headers, compaction threshold, plugins, MCP |
| `mock_delay_ms` | Pause before each mock LLM answer (observable mid-turn events) |
| `max_llm_retries` / `llm_retry_base_ms` / `llm_timeout_ms` | OpenAI-mode knobs (env `DODOBIT_LLM_*` fallbacks) |
| `boot_timeout_ms` | Boot deadline (default 30 s) |
| `logger` | Log sink |

## Behaviour notes

- `cancel()` sets a flag the LLM seam checks at dispatch and after the mock
  pause; it applies to the turn in flight.
- `close()` rejects later calls, asks the host thread to shut down (reaping
  background jobs), waits up to 5 s, then detaches the thread if a turn is
  still running.
- Decision handlers and event listeners must not call back into the backend
  (they run on the wasm thread, which is inside a call).

## Deviations from the TypeScript backend

- No `plugin_tool` handler registry yet: the op answers
  `no plugin handler for <id>`.
- `glob`/`grep` use Rust's `regex` crate (not JavaScript `RegExp`).
- Image uploads are stored as-is; dimensions are sniffed from the header.
- `ptc_run` and `mcp_tool` refuse with clear error envelopes.

## Build & test

```bash
cargo test                      # unit + wasm-backed integration + interface parity
cargo run --example conformance # full scenario (mock LLM), exit 0 on success
```

The core artifact is vendored in `vendor/harness.wasm` and embedded with
`include_bytes!`. crates.io is unreachable from this machine; `.cargo/config.toml`
points Cargo at the `rsproxy.cn` mirror.

## Phase 0 record (2026-12-14)

- **Engine:** `wasmtime` 51.0.1.
- **Core:** `sdk/wasm-core/vendor/harness.nongc.wasm`
  (sha256 `33e698de1585b000d56f199096195061ee2e2cd36007844b933d47822afc601d`).
  The js-string wasm-gc artifact was also proven in `spike/`; the three new
  backends standardize on the non-GC artifact because `wasm:js-string` is a
  JavaScript-host convention. The TypeScript backend keeps the js-string core.
- `spike/` is throwaway evidence, not part of the crate.
