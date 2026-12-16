// Cross-backend interop: reopen a data dir written by another backend.
// Usage: go run ./cmd/interop <dataDir> <write|check>
package main

import (
	"context"
	"fmt"
	"os"

	harness "dodobit/harness-backend"
)

func main() {
	dataDir, mode := os.Args[1], os.Args[2]
	ctx := context.Background()
	backend, err := harness.Start(ctx, harness.Options{DataDir: dataDir})
	if err != nil {
		panic(err)
	}
	defer backend.Close()
	switch mode {
	case "write":
		session, err := backend.CreateSession(ctx, "")
		if err != nil {
			panic(err)
		}
		if _, err := backend.SendMessage(ctx, session.SessionID, "cross-backend interop"); err != nil {
			panic(err)
		}
		fmt.Println(session.SessionID)
	case "check":
		sessions, err := backend.ListSessions(ctx)
		if err != nil || len(sessions) == 0 {
			panic(fmt.Sprintf("no sessions restored: %v", err))
		}
		events, err := backend.GetSessionEvents(ctx, sessions[0].ID)
		if err != nil {
			panic(err)
		}
		found := false
		for _, event := range events {
			found = found || event.Type == "user/message"
		}
		if !found {
			panic("no user/message restored")
		}
		fmt.Printf("ok: %d sessions, %d events\n", len(sessions), len(events))
	default:
		panic("unknown mode " + mode)
	}
}
