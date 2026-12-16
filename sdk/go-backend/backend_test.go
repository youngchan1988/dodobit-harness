package harness

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"
)

func startBackend(t *testing.T, options Options) *Backend {
	t.Helper()
	backend, err := Start(context.Background(), options)
	if err != nil {
		t.Fatalf("boot: %v", err)
	}
	t.Cleanup(func() { _ = backend.Close() })
	return backend
}

type frameCollector struct {
	mu     sync.Mutex
	frames []EmitFrame
}

func collect(t *testing.T, backend *Backend) *frameCollector {
	t.Helper()
	collector := &frameCollector{}
	unsubscribe := backend.OnEvent(func(frame EmitFrame) {
		collector.mu.Lock()
		collector.frames = append(collector.frames, frame)
		collector.mu.Unlock()
	})
	t.Cleanup(unsubscribe)
	return collector
}

func (c *frameCollector) snapshot() []EmitFrame {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([]EmitFrame(nil), c.frames...)
}

func TestBootAndStatus(t *testing.T) {
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	status, err := backend.Status(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !status.Initialized || status.Sessions != 0 {
		t.Fatalf("unexpected status: %+v", status)
	}
	if backend.LastStatus() == nil {
		t.Fatal("last status not pushed")
	}
}

func TestEchoTurnStreamsEvents(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir(), MockDelay: 20 * time.Millisecond})
	collector := collect(t, backend)

	session, err := backend.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	turn, err := backend.SendMessage(ctx, session.SessionID, "你好 harness")
	if err != nil {
		t.Fatal(err)
	}
	if turn.Status != "idle" {
		t.Fatalf("turn status = %q", turn.Status)
	}
	events, err := backend.GetSessionEvents(ctx, session.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	kinds := map[string]bool{}
	for _, event := range events {
		kinds[event.Type] = true
	}
	for _, expected := range []string{"turn/start", "user/message", "assistant/message", "turn/end"} {
		if !kinds[expected] {
			t.Fatalf("missing %s in session events", expected)
		}
	}
	streamed := false
	for _, frame := range collector.snapshot() {
		if frame.Type == "agent-notification" && frame.Notification != nil && frame.Notification.Name == "assistant-stream" {
			streamed = true
		}
	}
	if !streamed {
		t.Fatal("assistant-stream notifications missing")
	}
}

func TestApprovalDecisionCompletesTurn(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	unsubscribe := backend.OnDecision(func(request DecisionRequest) DecisionAnswer {
		if request.Kind == "approval" {
			return Allow()
		}
		return Cancel()
	})
	defer unsubscribe()

	session, err := backend.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := backend.SendMessage(ctx, session.SessionID, "/run 你好 decision"); err != nil {
		t.Fatal(err)
	}
	events, err := backend.GetSessionEvents(ctx, session.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	hasCall, hasResult := false, false
	for _, event := range events {
		hasCall = hasCall || event.Type == "tool/call"
		hasResult = hasResult || event.Type == "tool/result"
	}
	if !hasCall || !hasResult {
		t.Fatalf("tool call/result missing (call=%v result=%v)", hasCall, hasResult)
	}
}

func TestSessionsListRenameDelete(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	session, err := backend.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := backend.SendMessage(ctx, session.SessionID, "first message"); err != nil {
		t.Fatal(err)
	}
	sessions, err := backend.ListSessions(ctx)
	if err != nil || len(sessions) != 1 {
		t.Fatalf("sessions = %v, err = %v", sessions, err)
	}
	if _, err := backend.RenameSession(ctx, session.SessionID, "标题"); err != nil {
		t.Fatal(err)
	}
	sessions, _ = backend.ListSessions(ctx)
	if sessions[0].Title != "标题" {
		t.Fatalf("title = %q", sessions[0].Title)
	}
	if _, err := backend.DeleteSession(ctx, session.SessionID); err != nil {
		t.Fatal(err)
	}
	sessions, _ = backend.ListSessions(ctx)
	if len(sessions) != 0 {
		t.Fatalf("sessions after delete = %v", sessions)
	}
}

func TestPersistenceReopen(t *testing.T) {
	ctx := context.Background()
	dataDir := t.TempDir()
	first := startBackend(t, Options{DataDir: dataDir})
	session, err := first.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := first.SendMessage(ctx, session.SessionID, "durable"); err != nil {
		t.Fatal(err)
	}
	if err := first.Close(); err != nil {
		t.Fatal(err)
	}
	second := startBackend(t, Options{DataDir: dataDir})
	sessions, err := second.ListSessions(ctx)
	if err != nil || len(sessions) != 1 || sessions[0].ID != session.SessionID {
		t.Fatalf("restored sessions = %v, err = %v", sessions, err)
	}
}

func TestCancelMidTurn(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir(), MockDelay: 300 * time.Millisecond})
	session, err := backend.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		time.Sleep(100 * time.Millisecond)
		backend.Cancel()
	}()
	if _, err := backend.SendMessage(ctx, session.SessionID, "cancel me"); err != nil {
		t.Fatal(err)
	}
	events, err := backend.GetSessionEvents(ctx, session.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	var lastTurnEnd string
	for _, event := range events {
		if event.Type == "turn/end" {
			lastTurnEnd = string(event.Raw)
		}
	}
	if !strings.Contains(lastTurnEnd, "cancelled") {
		t.Fatalf("turn/end lacks a cancelled reason: %s", lastTurnEnd)
	}
}

func TestCloseRejectsLaterCalls(t *testing.T) {
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	if err := backend.Close(); err != nil {
		t.Fatal(err)
	}
	if err := backend.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := backend.Status(context.Background()); err == nil {
		t.Fatal("status after close should fail")
	}
}

func TestSetLLMConfig(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	applied, err := backend.SetLLMConfig(ctx, Config{"provider": "deepseek", "model": "mock-chat-2"})
	if err != nil {
		t.Fatal(err)
	}
	if applied["model"] != "mock-chat-2" {
		t.Fatalf("applied = %v", applied)
	}
	status, _ := backend.Status(ctx)
	if status.Model != "mock-chat-2" {
		t.Fatalf("status model = %q", status.Model)
	}
	if backend.Config().Model() != "mock-chat-2" {
		t.Fatal("config getter not updated")
	}
}

func TestForkAndCompact(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	session, err := backend.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := backend.SendMessage(ctx, session.SessionID, "parent turn"); err != nil {
		t.Fatal(err)
	}
	child, err := backend.ForkSession(ctx, session.SessionID, nil)
	if err != nil {
		t.Fatal(err)
	}
	if child.SessionID == session.SessionID || child.ForkedFrom != session.SessionID || child.InheritedEvents == 0 {
		t.Fatalf("fork result = %+v", child)
	}
	if _, err := backend.CompactSession(ctx, session.SessionID); err != nil {
		t.Fatal(err)
	}
}

func TestEnvelopeErrorCode(t *testing.T) {
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	_, err := backend.SendMessage(context.Background(), "nope", "hi")
	if err == nil {
		t.Fatal("expected an error")
	}
	harnessErr, ok := err.(*Error)
	if !ok {
		t.Fatalf("error type = %T", err)
	}
	var parsed map[string]any
	_ = json.Unmarshal([]byte(`{"ok":false,"error":"boom"}`), &parsed)
	_ = parsed
	if harnessErr.Code() == "" {
		t.Fatal("empty code")
	}
}
