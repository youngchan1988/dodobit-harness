# harness-client (Rust)

Interface adapter for the dodobit harness host service — see
[`../CONTRACT.md`](../CONTRACT.md) for the shared surface and semantics.
Blocking client over `ureq` (no TLS — the service is localhost) +
`tungstenite`; payloads stay JSON-native (`serde_json::Value`).

```rust
use harness_client::{HarnessClient, HarnessStream};

let client = HarnessClient::new("http://127.0.0.1:31080", None);
let created = client.create_session("/path/to/project", None)?;
client.send_message(created["sessionId"].as_str().unwrap(), "你好", None)?;

let stream = HarnessStream::connect("ws://127.0.0.1:31080/ws", Duration::from_secs(10))?;
let frame = stream.wait_for(&|f| f["type"] == "decision-request", Duration::from_secs(10), 0)?;
```

Every method returns `Result<T, HarnessError>` (`status: Option<u16>`,
`code: Option<String>`) — envelope `ok:false`, non-2xx responses, and
transport errors alike.

## Test

```bash
cargo test
HARNESS_SERVICE_URL=http://127.0.0.1:<port> cargo run --example conformance
```

Layout: `src/lib.rs` (client + stream + errors), `tests/unit.rs`
(std-lib TCP mock), `examples/conformance.rs` (live-service scenario).
