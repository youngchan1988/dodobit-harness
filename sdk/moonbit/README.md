# dodobit/harness-client (MoonBit)

Interface adapter for the dodobit harness host service — see
[`../CONTRACT.md`](../CONTRACT.md) for the shared surface and semantics.
MoonBit compiles to plain JavaScript here (`moon --target js`); since the
toolchain has no `await` yet, the transport is fully synchronous over
`extern "js"` bindings backed by `glue.cjs`:

- **HTTP** — a pre-booted Worker owns the async `fetch`; the calling thread
  parks in `Atomics.wait` while the worker writes the reply into a
  SharedArrayBuffer mailbox (the harness-worker/host house pattern).
- **WebSocket** — a pre-booted Worker owns the socket and writes frames into a
  SAB ring buffer; `wait_for` drains the ring and parks on the write counter.
- **Background turns** — the conformance's floating `sendMessage` runs in a
  pre-booted turn worker with a SAB result slot.

**All workers spawn at glue load time** — once MoonBit's `main()` starts, the
host event loop never gets a turn, so mid-run `new Worker(...)` would never
boot.

```moonbit
// one-time: NODE_OPTIONS="--require <abs>/sdk/moonbit/glue.cjs"
let client : @lib.HarnessClient[@nodejs.NodeTransport] =
  @lib.HarnessClient::new("http://127.0.0.1:31080", @nodejs.NodeTransport::new())
let created = client.create_session(cwd="/path/to/project")
client.send_message(@lib.json_string(@lib.json_get(created, "sessionId")), "你好")

let stream = @nodejs.HarnessStream::connect("ws://127.0.0.1:31080/ws")
let frame = stream.wait_for(frame => @nodejs.frame_type(frame) == "decision-request", 10000)
```

Failures are `@lib.HarnessError` (a `suberror` carrying `HarnessFailure` with
`message` / `status` / `code`) — envelope `ok:false`, non-2xx responses, and
transport errors alike.

## Test

```bash
cd sdk/moonbit
moon test                                  # 15 unit tests (js target)
HARNESS_SERVICE_URL=http://127.0.0.1:<port> \
NODE_OPTIONS="--require $PWD/glue.cjs" moon run --target js conformance
```

Layout: `lib/` (target-agnostic client + MockTransport + unit tests),
`nodejs/` (Node bindings + stream), `conformance/` (live-service runner),
`glue.cjs` (Node preload: Worker bridges).

> Note: `moon test` (no target) uses the module's preferred target `js`. The
> pure `lib/` logic is target-agnostic; only `nodejs/` + `conformance/` bind
> to Node.
