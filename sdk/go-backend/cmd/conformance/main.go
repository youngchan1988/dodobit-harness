// Full scenario against the wasm core (mock LLM), mirroring
// sdk/typescript-backend/conformance.ts.
//
// Run: go run ./cmd/conformance
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"

	harness "dodobit/harness-backend"
)

type checks struct {
	count    int
	failures []string
}

func (c *checks) check(ok bool, label string) {
	if ok {
		c.count++
	} else {
		c.failures = append(c.failures, label)
	}
}

type collector struct {
	mu          sync.Mutex
	frames      []harness.EmitFrame
	unsubscribe func()
}

func newCollector(backend *harness.Backend) *collector {
	c := &collector{}
	c.unsubscribe = backend.OnEvent(func(frame harness.EmitFrame) {
		c.mu.Lock()
		c.frames = append(c.frames, frame)
		c.mu.Unlock()
	})
	return c
}

func (c *collector) events(sessionID string) []harness.Event {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := []harness.Event{}
	for _, frame := range c.frames {
		if frame.SessionID == sessionID && frame.Event != nil {
			out = append(out, *frame.Event)
		}
	}
	return out
}

func (c *collector) clear() {
	c.mu.Lock()
	c.frames = nil
	c.mu.Unlock()
}

func png1x1() []byte {
	hex := "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489" +
		"0000000d49444154789c62000100000500010d0a2db40000000049454e44ae426082"
	out := make([]byte, 0, len(hex)/2)
	for i := 0; i < len(hex); i += 2 {
		var value byte
		for _, c := range hex[i : i+2] {
			value <<= 4
			if c >= '0' && c <= '9' {
				value |= byte(c - '0')
			} else {
				value |= byte(c-'a') + 10
			}
		}
		out = append(out, value)
	}
	return out
}

func main() {
	ctx := context.Background()
	root, _ := os.MkdirTemp("", "dodobit-go-conformance-")
	defer os.RemoveAll(root)
	c := &checks{}

	backend, err := harness.Start(ctx, harness.Options{DataDir: root, MockDelay: 300 * time.Millisecond})
	if err != nil {
		fmt.Println("boot failed:", err)
		os.Exit(1)
	}
	events := newCollector(backend)

	// 1. boot
	status, err := backend.Status(ctx)
	c.check(err == nil && status.Initialized, "boot: initialized")
	c.check(status.Sessions == 0, "boot: no sessions")

	// 2. policy
	_, err = backend.SetApprovalPolicy(ctx, "never")
	c.check(err == nil, "policy: never")
	_, err = backend.SetApprovalPolicy(ctx, "ask")
	c.check(err == nil, "policy: ask")

	// 3. config
	_, err = backend.SetLLMConfig(ctx, harness.Config{"provider": "mock", "model": "mock-chat-2"})
	status, _ = backend.Status(ctx)
	c.check(err == nil && status.Model == "mock-chat-2", "config: model swap")
	c.check(backend.Config().Model() == "mock-chat-2", "config: getter")

	// 4. session with a seeded cwd
	project := filepath.Join(root, "project")
	_ = os.MkdirAll(project, 0o755)
	_ = os.WriteFile(filepath.Join(project, "notes.txt"), []byte("alpha\nbeta\n"), 0o644)
	session, err := backend.CreateSession(ctx, project)
	c.check(err == nil && session.SessionID != "", "session: created")
	sessionID := session.SessionID

	// 5. echo turn
	_, _ = backend.SetApprovalPolicy(ctx, "never")
	events.clear()
	_, err = backend.SendMessage(ctx, sessionID, "你好 conformance")
	c.check(err == nil, "turn: completed")
	durable, _ := backend.GetSessionEvents(ctx, sessionID)
	kinds := map[string]bool{}
	for _, event := range durable {
		kinds[event.Type] = true
	}
	for _, expected := range []string{"turn/start", "user/message", "assistant/message", "turn/end"} {
		c.check(kinds[expected], "turn: "+expected)
	}
	c.check(containsRaw(durable, "echo: 你好 conformance"), "turn: assistant echo text")
	streamed := false
	for _, frame := range events.frames {
		if frame.Notification != nil && frame.Notification.Name == "assistant-stream" {
			streamed = true
		}
	}
	c.check(streamed, "turn: assistant-stream notifications")

	// 6. uploads + parts
	png := png1x1()
	image, err := backend.UploadFile(png, "pixel.png", "image/png")
	c.check(err == nil, "uploads: image stored")
	file, err := backend.UploadFile([]byte("attachment body"), "notes.txt", "")
	c.check(err == nil, "uploads: file stored")
	_, err = backend.SendMessageParts(ctx, sessionID, "look", []harness.Part{
		{Type: "image", ReceiptID: image.ReceiptID},
		{Type: "file", ReceiptID: file.ReceiptID},
	})
	c.check(err == nil, "uploads: parts turn")
	durable, _ = backend.GetSessionEvents(ctx, sessionID)
	c.check(containsRaw(durable, "sha256:"), "uploads: durable refs")
	back, err := backend.GetAttachment(image.Attachment.AttachmentID, "")
	c.check(err == nil && string(back) == string(png), "uploads: image bytes round-trip")

	// 7. rename
	_, err = backend.RenameSession(ctx, sessionID, "conformance title")
	sessions, _ := backend.ListSessions(ctx)
	found := false
	for _, meta := range sessions {
		found = found || meta.Title == "conformance title"
	}
	c.check(err == nil && found, "session: rename")

	// 8. tool modes
	other, _ := backend.CreateSession(ctx, "")
	_, err = backend.SetToolMode(ctx, sessionID, "ptc")
	c.check(err == nil, "tool mode: ptc accepted")
	_, err = backend.SetToolMode(ctx, other.SessionID, "native")
	c.check(err == nil, "tool mode: native on a fresh session")
	_, err = backend.SetToolMode(ctx, sessionID, "native")
	c.check(err != nil, "tool mode: re-declaring refuses")

	// 9. references
	references, _ := backend.ListReferences(ctx, sessionID, "")
	hasNotes := false
	for _, reference := range references {
		hasNotes = hasNotes || reference.Path == "notes.txt"
	}
	c.check(hasNotes, "references: seeded file")
	narrowed, _ := backend.ListReferences(ctx, sessionID, "notes")
	c.check(len(narrowed) == 1, "references: query narrows")

	// 10. skill fixture (asserted after reboot)
	skillDir := filepath.Join(root, "skills", "greeter")
	_ = os.MkdirAll(skillDir, 0o755)
	_ = os.WriteFile(filepath.Join(skillDir, "SKILL.md"),
		[]byte("---\nname: greeter\ndescription: Says hello\n---\nSay hello.\n"), 0o644)

	// 11. fork
	child, err := backend.ForkSession(ctx, sessionID, nil)
	c.check(err == nil && child.SessionID != sessionID, "fork: child differs")
	c.check(child.ForkedFrom == sessionID, "fork: references source")
	c.check(child.InheritedEvents > 0, "fork: inherited prefix")

	// 12. decisions: allow
	unsubscribe := backend.OnDecision(func(request harness.DecisionRequest) harness.DecisionAnswer {
		if request.Kind == "approval" {
			return harness.Allow()
		}
		return harness.Cancel()
	})
	_, _ = backend.SendMessage(ctx, sessionID, "/run 你好 decision")
	durable, _ = backend.GetSessionEvents(ctx, sessionID)
	c.check(hasKind(durable, "tool/call"), "decision: tool/call")
	c.check(hasKind(durable, "tool/result"), "decision: tool/result")
	unsubscribe()

	// 13. questions
	unsubscribe = backend.OnDecision(func(request harness.DecisionRequest) harness.DecisionAnswer {
		if request.Kind == "questions" {
			return harness.Answers([]map[string]any{{"id": "q1", "selected": []string{"选项A"}}})
		}
		return harness.Cancel()
	})
	_, _ = backend.SendMessage(ctx, sessionID, "/ask 你更喜欢哪个选项")
	durable, _ = backend.GetSessionEvents(ctx, sessionID)
	c.check(containsRaw(durable, "选项A"), "questions: answer reached the tool")
	unsubscribe()

	// 14. cancel mid-turn
	events.clear()
	go func() {
		time.Sleep(100 * time.Millisecond)
		backend.Cancel()
	}()
	_, _ = backend.SendMessage(ctx, sessionID, "cancel me")
	lastTurnEnd := ""
	for _, event := range events.events(sessionID) {
		if event.Type == "turn/end" {
			lastTurnEnd = string(event.Raw)
		}
	}
	c.check(containsRawString(lastTurnEnd, "cancelled"), "cancel: turn/end mentions cancelled")

	// 15. delete
	_, _ = backend.DeleteSession(ctx, other.SessionID)
	sessions, _ = backend.ListSessions(ctx)
	deleted := true
	for _, meta := range sessions {
		deleted = deleted && meta.ID != other.SessionID
	}
	c.check(deleted, "session: delete")

	// 16. compact
	_, err = backend.CompactSession(ctx, sessionID)
	c.check(err == nil, "session: compact")

	// 17. close + reopen
	_ = backend.Close()
	reopened, err := harness.Start(ctx, harness.Options{DataDir: root})
	if err != nil {
		fmt.Println("reopen failed:", err)
		os.Exit(1)
	}
	status, _ = reopened.Status(ctx)
	c.check(status.Sessions >= 2, "persistence: sessions restored")
	skills, _ := reopened.ListSkills(ctx, "")
	hasGreeter := false
	for _, skill := range skills {
		hasGreeter = hasGreeter || skill.Name == "greeter"
	}
	c.check(hasGreeter, "persistence: skill catalog")
	restored, _ := reopened.GetSessionEvents(ctx, sessionID)
	c.check(len(restored) > 0, "persistence: events intact")
	_ = reopened.Close()

	fmt.Printf("[conformance] %d checks, %d failures\n", c.count, len(c.failures))
	for _, failure := range c.failures {
		fmt.Println("  FAILED:", failure)
	}
	if len(c.failures) > 0 {
		os.Exit(1)
	}
}

func containsRaw(events []harness.Event, needle string) bool {
	for _, event := range events {
		if containsRawString(string(event.Raw), needle) {
			return true
		}
	}
	return false
}

func containsRawString(haystack, needle string) bool {
	return len(needle) == 0 || (len(haystack) >= len(needle) && indexOf(haystack, needle) >= 0)
}

func indexOf(haystack, needle string) int {
	for i := 0; i+len(needle) <= len(haystack); i++ {
		if haystack[i:i+len(needle)] == needle {
			return i
		}
	}
	return -1
}

func hasKind(events []harness.Event, kind string) bool {
	for _, event := range events {
		if event.Type == kind {
			return true
		}
	}
	return false
}

var _ = json.Marshal
