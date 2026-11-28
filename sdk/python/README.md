# dodobit-harness-client (Python)

Interface adapter for the dodobit harness host service — see
[`../CONTRACT.md`](../CONTRACT.md) for the shared surface and semantics.
HTTP uses the stdlib (`http.client`); the WebSocket uses `websocket-client`
(the only runtime dependency). Payloads stay JSON-native
(`dict` / `list` / `bytes`).

```python
from dodobit_harness_client import HarnessClient, HarnessStream

client = HarnessClient("http://127.0.0.1:31080")
created = client.create_session("/path/to/project")
client.send_message(created["sessionId"], "你好")

stream = HarnessStream.connect("ws://127.0.0.1:31080/ws")
frame = stream.wait_for(lambda f: f["type"] == "decision-request", timeout_ms=10000)
```

Every failure is a `HarnessError` (`message`, `status`, `code`) — envelope
`ok:false`, non-2xx responses, and transport errors alike.

## Test

```bash
cd sdk/python && python3 -m unittest discover -s tests
HARNESS_SERVICE_URL=http://127.0.0.1:<port> python3 conformance.py
```

Layout: `src/dodobit_harness_client/` (client.py, stream.py, errors.py),
`tests/` (threading `http.server` mock), `conformance.py` (live-service
scenario).
