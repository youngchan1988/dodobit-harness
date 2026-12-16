# harness-backend (Dart)

Embed the dodobit harness wasm core in Dart backends. The harness foundation is
a MoonBit module compiled to WebAssembly
(`sdk/wasm-core/vendor/harness.nongc.wasm`); this package loads it through
[`wasm_run`](https://pub.dev/packages/wasm_run), implements the host seams in
Dart, and drives the `abi_*` exports through a typed facade.

```dart
import 'package:dodobit_harness_backend/dodobit_harness_backend.dart';

await initHarnessRuntime(); // once per process (wasm_run native bindings)

final backend = HarnessBackend.start(const HarnessOptions(dataDir: './.dodobit-data'));
final unsubscribe = backend.onEvent((frame) => print(frame));
final decisions = backend.onDecision(
  (request) => request.kind == 'approval' ? DecisionAnswer.allow() : DecisionAnswer.cancel(),
);

final session = backend.createSession(cwd: '/path/to/project');
final turn = backend.sendMessage(session.sessionId, '你好 harness'); // settles after turn/end
backend.close();
```

## Architecture

```
embedder code ── typed facade (lib/src/backend.dart)
                  │ listeners · decision callback
                  ▼
     wasm_run host (lib/src/runtime.dart) ── one synchronous wasm instance
                  │ imports: host seams · time · spectest
                  ▼
     core/harness.wasm ── non-GC core, memory exported
```

`wasm_run` executes wasm synchronously on the calling isolate, so the whole
facade is **synchronous**: a turn blocks until it settles, and host callbacks
run inline (they must not re-enter the backend).

**String bridge:** MoonBit objects are `[header][length][payload]` and cross the
boundary as payload pointers. `String` payloads are UTF-16LE; host-import stubs
exchange UTF-8 `Bytes`. The core exports `abi_host_alloc_bytes` /
`abi_host_bytes_to_string` so the host can build MoonBit values safely.

## Public interface

`HarnessBackend.start(options)` then:

| Area | Methods |
|---|---|
| system | `status`, `lastStatus`, `config`, `setLlmConfig`, `setApprovalPolicy`, `setToolMode` |
| sessions | `createSession`, `listSessions`, `getSessionEvents`, `sendMessage`, `sendMessageParts`, `renameSession`, `deleteSession`, `forkSession`, `compactSession`, `listSkills` |
| uploads | `uploadFile`, `getAttachment`, `listReferences` |
| live | `onEvent`, `onDecision`, `cancel`, `close` |

Failures throw `HarnessError`; the envelope error string doubles as the code.
`config` is a dynamic record so unknown fields survive.

## Options

`dataDir`, `wasmPath` (default `core/harness.wasm`), `config`, `mockDelayMs`,
`maxLlmRetries` / `llmRetryBaseMs` / `llmTimeoutMs`, plus `initHarnessRuntime`.

## Deviations from the TypeScript backend

- **Synchronous API.** No worker thread: `wasm_run` runs wasm on the calling
  isolate, so calls block and `cancel()` takes effect at the next dispatch.
- **No live chunk feed.** Calling `abi_llm_stream_feed` re-entrantly from a host
  callback deadlocks under `wasm_run`; the returned record array is fed by the
  harness itself.
- **Decision handlers are synchronous.** An answer must be produced
  immediately on the wasm call stack.
- **OpenAI mode** shells out to `curl` (`Process.runSync`) and parses the SSE
  body after completion; chunks are not delivered live.
- **Background jobs** are detached bash children with file-redirected output,
  read and killed by pid (no live pipe windows).
- No `plugin_tool` handler registry yet; `glob`/`grep` use Dart's `RegExp`;
  `ptc_run` and `mcp_tool` refuse.

## Native library

`wasm_run` needs its native dylib. GitHub release downloads are blocked on
this machine, so build it from the package's Rust sources:

```bash
dart pub get
scripts/build-native.sh   # cargo build --release into native-build/
```

`pubspec.yaml` points the wasm_run build hook at that dylib
(`hooks: user_defines: wasm_run: {buildMode: local, localPath: ...}`) and pins
`flutter_rust_bridge: 2.12.0` to match the package's codegen version.

## Build & test

```bash
dart analyze
dart test                 # unit + wasm-backed integration
dart run example/conformance.dart   # full scenario (mock LLM), exit 0 on success
```

## Phase 0 record (2026-12-14)

- **Engine:** `wasm_run` 0.2.0+2 (wasmtime 14 / wasmi via flutter_rust_bridge).
  Dart has no wasm engine in its SDK, so this external runtime is required.
- **Core:** `sdk/wasm-core/vendor/harness.nongc.wasm`
  (sha256 `33e698de1585b000d56f199096195061ee2e2cd36007844b933d47822afc601d`).
- The smoke test (boot, status, create session, echo turn, approval decision)
  passes with the locally built dylib.
