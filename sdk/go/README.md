# dodobit/harness-client (Go)

Interface adapter for the dodobit harness host service — see
[`../CONTRACT.md`](../CONTRACT.md) for the shared surface and semantics.
Package `harness`, single dependency `github.com/gorilla/websocket`; payloads
stay JSON-native (`map[string]any` / `[]any` / `[]byte`).

```go
import harness "dodobit/harness-client"

client := harness.NewClient("http://127.0.0.1:31080", nil)
created, _ := client.CreateSession("/path/to/project", nil)
client.SendMessage(created["sessionId"].(string), "你好", nil)

stream, _ := harness.Connect("ws://127.0.0.1:31080/ws", 10*time.Second)
frame, _ := stream.WaitFor(func(f harness.Frame) bool { return f["type"] == "decision-request" }, 10*time.Second)
```

Every failure is `*HarnessError` (`Status`, `Code`, `Message`) — envelope
`ok:false`, non-2xx responses, and transport errors alike.

## Test

```bash
go vet ./... && go test ./...
HARNESS_SERVICE_URL=http://127.0.0.1:<port> go run ./cmd/conformance
```

Layout: `client.go` (HTTP), `stream.go` (WS), `errors.go`, `client_test.go`
+ `stream_test.go` (httptest mock), `cmd/conformance/main.go` (live-service
scenario).
