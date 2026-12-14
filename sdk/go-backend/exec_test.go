package harness

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type toolFixture struct {
	backend   *Backend
	collector *frameCollector
	sessionID string
	cwd       string
}

func newToolFixture(t *testing.T) *toolFixture {
	t.Helper()
	workDir := filepath.Join(t.TempDir(), "work")
	if err := os.MkdirAll(workDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(workDir, "notes.txt"), []byte("alpha\nbeta\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	if _, err := backend.SetApprovalPolicy(context.Background(), "never"); err != nil {
		t.Fatal(err)
	}
	collector := collect(t, backend)
	session, err := backend.CreateSession(context.Background(), workDir)
	if err != nil {
		t.Fatal(err)
	}
	return &toolFixture{backend: backend, collector: collector, sessionID: session.SessionID, cwd: workDir}
}

func (f *toolFixture) turn(t *testing.T, text string) []string {
	t.Helper()
	before := len(toolTexts(f.collector.snapshot()))
	if _, err := f.backend.SendMessage(context.Background(), f.sessionID, text); err != nil {
		t.Fatalf("%s: %v", text, err)
	}
	return toolTexts(f.collector.snapshot())[before:]
}

func toolTexts(frames []EmitFrame) []string {
	texts := []string{}
	for _, frame := range frames {
		if frame.Type != "session-event" || frame.Event == nil || frame.Event.Type != "tool/result" {
			continue
		}
		var data struct {
			Message struct {
				Content []struct {
					Text string `json:"text"`
				} `json:"content"`
			} `json:"message"`
		}
		if err := json.Unmarshal(frame.Event.Data, &data); err != nil {
			continue
		}
		var text strings.Builder
		for _, block := range data.Message.Content {
			text.WriteString(block.Text)
		}
		texts = append(texts, text.String())
	}
	return texts
}

func join(texts []string) string { return strings.Join(texts, "\n") }

func TestShellRunsCommand(t *testing.T) {
	fixture := newToolFixture(t)
	if text := join(fixture.turn(t, "/sh echo hi")); !strings.Contains(text, "hi") {
		t.Fatalf("shell output = %q", text)
	}
}

func TestReadReturnsLines(t *testing.T) {
	fixture := newToolFixture(t)
	text := join(fixture.turn(t, "/read notes.txt"))
	if !strings.Contains(text, "alpha") || !strings.Contains(text, "beta") {
		t.Fatalf("read output = %q", text)
	}
}

func TestWriteEditObservationPolicy(t *testing.T) {
	fixture := newToolFixture(t)
	fixture.turn(t, "/write fresh.txt :: hello world")
	if raw, _ := os.ReadFile(filepath.Join(fixture.cwd, "fresh.txt")); string(raw) != "hello world" {
		t.Fatalf("written = %q", raw)
	}
	fixture.turn(t, "/read fresh.txt")
	fixture.turn(t, "/edit fresh.txt :: hello :: goodbye")
	if raw, _ := os.ReadFile(filepath.Join(fixture.cwd, "fresh.txt")); string(raw) != "goodbye world" {
		t.Fatalf("edited = %q", raw)
	}

	if err := os.WriteFile(filepath.Join(fixture.cwd, "existing.txt"), []byte("old\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	refused := join(fixture.turn(t, "/write existing.txt :: new"))
	if !strings.Contains(refused, "read before writing") && !strings.Contains(refused, "must be read") {
		t.Fatalf("unread write should be refused: %q", refused)
	}
	fixture.turn(t, "/read existing.txt")
	fixture.turn(t, "/write existing.txt :: new")
	if raw, _ := os.ReadFile(filepath.Join(fixture.cwd, "existing.txt")); string(raw) != "new" {
		t.Fatalf("updated = %q", raw)
	}
}

func TestGlobAndGrep(t *testing.T) {
	fixture := newToolFixture(t)
	if text := join(fixture.turn(t, "/glob *.txt")); !strings.Contains(text, "notes.txt") {
		t.Fatalf("glob = %q", text)
	}
	if text := join(fixture.turn(t, "/grep alpha")); !strings.Contains(text, "notes.txt") || !strings.Contains(text, "alpha") {
		t.Fatalf("grep = %q", text)
	}
}

func TestBackgroundJobs(t *testing.T) {
	fixture := newToolFixture(t)
	spawned := join(fixture.turn(t, "/shb sleep 5"))
	fields := strings.Fields(spawned)
	if len(fields) == 0 {
		t.Fatalf("no job output: %q", spawned)
	}
	jobID := fields[len(fields)-1]
	if listing := join(fixture.turn(t, "/joblist")); !strings.Contains(listing, jobID) {
		t.Fatalf("joblist = %q (want %s)", listing, jobID)
	}
	if killed := join(fixture.turn(t, "/jobkill "+jobID)); !strings.Contains(killed, jobID) {
		t.Fatalf("jobkill = %q", killed)
	}
}

func TestSkillsDiscovered(t *testing.T) {
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	skillDir := filepath.Join(backend.DataDir(), "skills", "greeter")
	if err := os.MkdirAll(skillDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(skillDir, "SKILL.md"),
		[]byte("---\nname: greeter\ndescription: Says hello\n---\nSay hello.\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	skills, err := backend.ListSkills(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	found := false
	for _, skill := range skills {
		found = found || skill.Name == "greeter"
	}
	if !found {
		t.Fatalf("skills = %+v", skills)
	}
}
