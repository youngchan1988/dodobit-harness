package harness

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"
)

const sseText = `data: {"choices":[{"delta":{"content":"Hello"}}]}

data: {"choices":[{"delta":{"content":" world"}}]}

data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

data: {"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":5,"total_tokens":8}}

data: [DONE]

`

type stubServer struct {
	*httptest.Server
	mu       sync.Mutex
	statuses []int
	bodies   []string
}

func newStub(t *testing.T, statuses ...int) *stubServer {
	t.Helper()
	stub := &stubServer{statuses: statuses}
	stub.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		stub.mu.Lock()
		stub.bodies = append(stub.bodies, string(body))
		status := 200
		if len(stub.statuses) > 0 {
			status = stub.statuses[0]
			stub.statuses = stub.statuses[1:]
		}
		stub.mu.Unlock()
		if status != 200 {
			w.WriteHeader(status)
			_, _ = io.WriteString(w, `{"error":{"message":"boom"}}`)
			return
		}
		w.Header().Set("content-type", "text/event-stream")
		_, _ = io.WriteString(w, sseText)
	}))
	t.Cleanup(stub.Close)
	return stub
}

func (s *stubServer) requestBodies() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.bodies...)
}

func openAIOptions(t *testing.T, url string) Options {
	t.Helper()
	return Options{
		DataDir:      t.TempDir(),
		Config:       Config{"mode": "openai", "baseUrl": url, "apiKey": "test-key", "model": "stub-model"},
		LLMRetryBase: 10 * time.Millisecond,
		LLMTimeout:   10 * time.Second,
	}
}

func TestStreamsProviderText(t *testing.T) {
	ctx := context.Background()
	stub := newStub(t)
	backend := startBackend(t, openAIOptions(t, stub.URL))
	session, err := backend.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := backend.SendMessage(ctx, session.SessionID, "hi"); err != nil {
		t.Fatal(err)
	}
	events, _ := backend.GetSessionEvents(ctx, session.SessionID)
	found := false
	for _, event := range events {
		if contains(string(event.Raw), "Hello world") {
			found = true
		}
	}
	if !found {
		t.Fatal("assistant text not in the durable log")
	}
	bodies := stub.requestBodies()
	if len(bodies) != 1 {
		t.Fatalf("requests = %d", len(bodies))
	}
	if !contains(bodies[0], `"stream":true`) || !contains(bodies[0], `"model":"stub-model"`) {
		t.Fatalf("provider body = %s", bodies[0])
	}
}

func TestRetries5xx(t *testing.T) {
	ctx := context.Background()
	stub := newStub(t, 500, 200)
	backend := startBackend(t, openAIOptions(t, stub.URL))
	session, _ := backend.CreateSession(ctx, "")
	if _, err := backend.SendMessage(ctx, session.SessionID, "hi"); err != nil {
		t.Fatal(err)
	}
	if requests := len(stub.requestBodies()); requests != 2 {
		t.Fatalf("requests = %d, want 2", requests)
	}
}

func TestNoRetry4xx(t *testing.T) {
	ctx := context.Background()
	stub := newStub(t, 400)
	backend := startBackend(t, openAIOptions(t, stub.URL))
	session, _ := backend.CreateSession(ctx, "")
	_, _ = backend.SendMessage(ctx, session.SessionID, "hi")
	if requests := len(stub.requestBodies()); requests != 1 {
		t.Fatalf("requests = %d, want 1", requests)
	}
}

func TestImageAttachmentBecomesImageURL(t *testing.T) {
	ctx := context.Background()
	stub := newStub(t)
	backend := startBackend(t, openAIOptions(t, stub.URL))
	session, _ := backend.CreateSession(ctx, "")
	upload, err := backend.UploadFile(png1x1(), "pixel.png", "image/png")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := backend.SendMessageParts(ctx, session.SessionID, "look", []Part{
		{Type: "image", ReceiptID: upload.ReceiptID},
	}); err != nil {
		t.Fatal(err)
	}
	bodies := stub.requestBodies()
	if len(bodies) == 0 || !contains(bodies[0], "image_url") || !contains(bodies[0], "data:image/png;base64,") {
		t.Fatalf("provider body lacks the image part: %v", bodies)
	}
}
