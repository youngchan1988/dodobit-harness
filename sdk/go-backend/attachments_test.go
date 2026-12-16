package harness

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func png1x1() []byte {
	hex := "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489" +
		"0000000d49444154789c62000100000500010d0a2db40000000049454e44ae426082"
	out := make([]byte, 0, len(hex)/2)
	for i := 0; i < len(hex); i += 2 {
		var value byte
		for _, c := range hex[i : i+2] {
			value <<= 4
			switch {
			case c >= '0' && c <= '9':
				value |= byte(c - '0')
			case c >= 'a' && c <= 'f':
				value |= byte(c-'a') + 10
			}
		}
		out = append(out, value)
	}
	return out
}

func TestUploadImagePartTurnAndReadBack(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	png := png1x1()
	upload, err := backend.UploadFile(png, "pixel.png", "image/png")
	if err != nil {
		t.Fatal(err)
	}
	if upload.ReceiptID != "r1" || upload.Attachment.Width != 1 || upload.Attachment.Height != 1 {
		t.Fatalf("upload = %+v", upload)
	}
	session, err := backend.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := backend.SendMessageParts(ctx, session.SessionID, "look", []Part{
		{Type: "image", ReceiptID: upload.ReceiptID},
	}); err != nil {
		t.Fatal(err)
	}
	events, err := backend.GetSessionEvents(ctx, session.SessionID)
	if err != nil {
		t.Fatal(err)
	}
	durable := false
	for _, event := range events {
		if contains(string(event.Raw), "sha256:") {
			durable = true
		}
	}
	if !durable {
		t.Fatal("durable log lacks the attachment ref")
	}
	back, err := backend.GetAttachment(upload.Attachment.AttachmentID, "")
	if err != nil {
		t.Fatal(err)
	}
	if string(back) != string(png) {
		t.Fatal("attachment bytes differ")
	}
}

func TestUploadFileByLeafAndAlone(t *testing.T) {
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	upload, err := backend.UploadFile([]byte("hello file"), "dir/notes.txt", "")
	if err != nil {
		t.Fatal(err)
	}
	if upload.Attachment.Name != "notes.txt" {
		t.Fatalf("leaf = %q", upload.Attachment.Name)
	}
	byName, err := backend.GetAttachment(upload.Attachment.AttachmentID, "notes.txt")
	if err != nil || string(byName) != "hello file" {
		t.Fatalf("by name = %q, err = %v", byName, err)
	}
	nameless, err := backend.GetAttachment(upload.Attachment.AttachmentID, "")
	if err != nil || string(nameless) != "hello file" {
		t.Fatalf("nameless = %q, err = %v", nameless, err)
	}
}

func TestUnknownReceiptRejected(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	session, _ := backend.CreateSession(ctx, "")
	_, err := backend.SendMessageParts(ctx, session.SessionID, "", []Part{{Type: "image", ReceiptID: "r99"}})
	if err == nil {
		t.Fatal("expected unknown receipt error")
	}
}

func TestReferences(t *testing.T) {
	ctx := context.Background()
	project := filepath.Join(t.TempDir(), "project")
	if err := os.MkdirAll(filepath.Join(project, "src"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(project, "README.md"), []byte("docs"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(project, "src", "main.go"), []byte("package main"), 0o644); err != nil {
		t.Fatal(err)
	}
	backend := startBackend(t, Options{DataDir: t.TempDir()})
	session, err := backend.CreateSession(ctx, project)
	if err != nil {
		t.Fatal(err)
	}
	all, err := backend.ListReferences(ctx, session.SessionID, "")
	if err != nil {
		t.Fatal(err)
	}
	paths := map[string]bool{}
	for _, candidate := range all {
		paths[candidate.Path] = true
	}
	if !paths["README.md"] || !paths["src/main.go"] {
		t.Fatalf("references = %+v", all)
	}
	narrowed, _ := backend.ListReferences(ctx, session.SessionID, "main")
	if len(narrowed) != 1 || narrowed[0].Path != "src/main.go" {
		t.Fatalf("narrowed = %+v", narrowed)
	}
}

func contains(haystack, needle string) bool {
	return len(haystack) >= len(needle) && (func() bool {
		for i := 0; i+len(needle) <= len(haystack); i++ {
			if haystack[i:i+len(needle)] == needle {
				return true
			}
		}
		return false
	})()
}
