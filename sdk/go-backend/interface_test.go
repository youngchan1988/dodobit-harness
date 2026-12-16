package harness

import (
	"context"
	"testing"
)

// Interface parity: every public operation is callable with its documented
// shape. Removing or changing a facade method breaks this file.
func TestFacadeExposesAllOperations(t *testing.T) {
	ctx := context.Background()
	backend := startBackend(t, Options{DataDir: t.TempDir()})

	// system
	_, _ = backend.Status(ctx)
	_ = backend.LastStatus()
	_ = backend.Config()
	_ = backend.DataDir()
	_, _ = backend.SetLLMConfig(ctx, Config{"model": "mock-chat"})
	_, _ = backend.SetApprovalPolicy(ctx, "never")

	// sessions
	session, err := backend.CreateSession(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = backend.SetToolMode(ctx, session.SessionID, "native")
	_, _ = backend.ListSessions(ctx)
	_, _ = backend.GetSessionEvents(ctx, session.SessionID)
	_, _ = backend.SendMessage(ctx, session.SessionID, "hello")
	_, _ = backend.SendMessageParts(ctx, session.SessionID, "text", []Part{{Type: "text", Text: "inline"}})
	_, _ = backend.RenameSession(ctx, session.SessionID, "title")
	_, _ = backend.ForkSession(ctx, session.SessionID, nil)
	_, _ = backend.CompactSession(ctx, session.SessionID)
	_, _ = backend.ListSkills(ctx, "")

	// uploads / references
	upload, err := backend.UploadFile([]byte("data"), "f.txt", "")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = backend.GetAttachment(upload.Attachment.AttachmentID, "f.txt")
	_, _ = backend.ListReferences(ctx, session.SessionID, "")

	// live surfaces
	unsubscribeEvents := backend.OnEvent(func(EmitFrame) {})
	unsubscribeDecisions := backend.OnDecision(func(DecisionRequest) DecisionAnswer { return Cancel() })
	backend.Cancel()
	unsubscribeEvents()
	unsubscribeDecisions()

	_, _ = backend.DeleteSession(ctx, session.SessionID)
	if err := backend.Close(); err != nil {
		t.Fatal(err)
	}
}
