// Conformance runner (sdk/CONTRACT.md §4): drives a live harness host
// (mock LLM) through the shared scenario. Env: HARNESS_SERVICE_URL.

package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	harness "dodobit/harness-client"
)

var (
	failures []string
	stream   *harness.Stream
)

func assert(condition bool, message string) {
	if condition {
		fmt.Printf("ok: %s\n", message)
	} else {
		failures = append(failures, message)
		fmt.Printf("FAIL: %s\n", message)
	}
}

func fail(message string) { assert(false, message) }

// step runs one scenario stage; an unexpected error or panic becomes a
// recorded failure instead of a crash, so the failure list stays complete.
func step(name string, fn func()) {
	defer func() {
		if r := recover(); r != nil {
			fail(fmt.Sprintf("%s crashed: %v", name, r))
		}
	}()
	fn()
}

func frameText(frame harness.Frame) string {
	if frame == nil {
		return ""
	}
	encoded, err := json.Marshal(frame)
	if err != nil {
		return ""
	}
	return string(encoded)
}

func jsonText(value any) string {
	encoded, err := json.Marshal(value)
	if err != nil {
		return ""
	}
	return string(encoded)
}

func str(value any) string {
	s, _ := value.(string)
	return s
}

// text renders a scalar JSON value the way the TS runner's String() does —
// decision ids arrive as JSON numbers ({"id":1}), so str() alone is not enough.
func text(value any) string {
	switch v := value.(type) {
	case string:
		return v
	case float64:
		return strconv.FormatFloat(v, 'f', -1, 64)
	default:
		return fmt.Sprint(v)
	}
}

// awaitSend consumes a background sendMessage result, bounded so a broken
// earlier step cannot stall the whole runner.
func awaitSend(label string, run <-chan sendResult, timeout time.Duration) (sendResult, bool) {
	select {
	case result := <-run:
		return result, true
	case <-time.After(timeout):
		fail(label + ": turn did not resolve within " + fmt.Sprint(timeout))
		return sendResult{}, false
	}
}

func num(value any) float64 {
	f, _ := value.(float64)
	return f
}

func eventType(frame harness.Frame) string {
	event, _ := frame["event"].(map[string]any)
	if t, ok := event["type"].(string); ok {
		return t
	}
	t, _ := event["eventType"].(string)
	return t
}

// durableEventType reads the type of a durable session event (map).
func durableEventType(event map[string]any) string {
	if t, ok := event["type"].(string); ok {
		return t
	}
	t, _ := event["eventType"].(string)
	return t
}

// isSessionEvent matches a live session-event frame by session and event type.
func isSessionEvent(sessionID, want string) func(harness.Frame) bool {
	return func(frame harness.Frame) bool {
		return harness.FrameType(frame) == "session-event" &&
			str(frame["sessionId"]) == sessionID &&
			eventType(frame) == want
	}
}

// dataOK mirrors the TS `result['ok'] !== false` checks on envelope data.
func dataOK(data any) bool {
	m, ok := data.(map[string]any)
	if !ok {
		return true // nil / non-object data has no ok:false
	}
	flag, isBool := m["ok"].(bool)
	return !isBool || flag
}

type sendResult struct {
	data any
	err  error
}

func main() {
	baseURL := os.Getenv("HARNESS_SERVICE_URL")
	if baseURL == "" {
		fmt.Fprintln(os.Stderr, "HARNESS_SERVICE_URL is required (e.g. http://127.0.0.1:31080)")
		os.Exit(2)
	}

	client := harness.NewClient(baseURL)

	// 1. health + status (health() returns the unwrapped status fields)
	step("health+status", func() {
		health, err := client.Health()
		if err != nil {
			fail("health: " + err.Error())
			return
		}
		assert(health["initialized"] == true && num(health["sessions"]) >= 0,
			fmt.Sprintf("health reports the harness status (%s)", jsonText(health)))
		status, err := client.Status()
		if err != nil {
			fail("status: " + err.Error())
			return
		}
		assert(len(jsonText(status)) > 0, "status answers with payload")
	})

	// 2. config + policy
	step("config+policy", func() {
		config, err := client.GetConfig()
		if err != nil {
			fail("getConfig: " + err.Error())
			return
		}
		assert(config["mode"] == "mock", fmt.Sprintf("config reports mock mode (%v)", config["mode"]))
		// Toggle the policy and land on "ask" — the decision steps below rely
		// on the approval gate being active.
		for _, policy := range []string{"ask", "never", "ask"} {
			if _, err := client.SetPolicy(policy); err != nil {
				fail("setPolicy(" + policy + "): " + err.Error())
				return
			}
		}
		fmt.Println("ok: policy toggled ask → never → ask")
	})

	// 3. websocket: hello + ping/pong
	step("websocket", func() {
		wsURL := strings.Replace(baseURL, "http", "ws", 1) + "/ws"
		opened, err := harness.Connect(wsURL, 10*time.Second)
		if err != nil {
			fail("websocket connect: " + err.Error())
			return
		}
		stream = opened
		hello, err := stream.WaitFor(func(frame harness.Frame) bool {
			return harness.FrameType(frame) == "hello"
		}, 5*time.Second)
		if err != nil {
			fail("hello frame: " + err.Error())
			return
		}
		assert(str(hello["mode"]) == "mock", fmt.Sprintf("hello frame received (%s)", frameText(hello)))
		if err := stream.Ping(5 * time.Second); err != nil {
			fail("ping answered with pong: " + err.Error())
			return
		}
		fmt.Println("ok: ping answered with pong")
	})

	if stream != nil {
		defer stream.Close()
	}
	if stream == nil {
		finish()
		return
	}

	// 4. session on a seeded workspace
	var sessionID, workspace string
	step("session", func() {
		dir, err := os.MkdirTemp("", "dodobit-sdk-")
		if err != nil {
			fail("workspace temp dir: " + err.Error())
			return
		}
		workspace = dir
		if err := os.WriteFile(filepath.Join(workspace, "notes.txt"), []byte("hello world\nsecond line\n"), 0o644); err != nil {
			fail("seed notes.txt: " + err.Error())
			return
		}
		created, err := client.CreateSession(workspace)
		if err != nil {
			fail("createSession: " + err.Error())
			return
		}
		sessionID = str(created["sessionId"])
		assert(sessionID != "", fmt.Sprintf("session created (%s)", sessionID))
	})

	// 5. message turn with live WS streaming
	step("message turn", func() {
		if sessionID == "" {
			fail("message turn skipped: no session")
			return
		}
		if _, err := client.SendMessage(sessionID, "你好 adapter"); err != nil {
			fail("sendMessage: " + err.Error())
			return
		}
		if _, err := stream.WaitFor(isSessionEvent(sessionID, "turn/start"), 8*time.Second); err != nil {
			fail("turn/start frame: " + err.Error())
			return
		}
		assistant, err := stream.WaitFor(func(frame harness.Frame) bool {
			return isSessionEvent(sessionID, "assistant/message")(frame) &&
				strings.Contains(frameText(frame), "echo: 你好 adapter")
		}, 8*time.Second)
		if err != nil {
			fail("assistant echo frame: " + err.Error())
		} else {
			assert(strings.Contains(frameText(assistant), "你好 adapter"), "assistant echo streamed over WS")
		}
		if _, err := stream.WaitFor(isSessionEvent(sessionID, "turn/end"), 8*time.Second); err != nil {
			fail("turn/end frame: " + err.Error())
		} else {
			fmt.Println("ok: turn lifecycle streamed (turn/start → assistant/message → turn/end)")
		}
		events, err := client.GetSessionEvents(sessionID)
		if err != nil {
			fail("getSessionEvents: " + err.Error())
			return
		}
		eventTypes := []string{}
		for _, item := range events {
			event, _ := item.(map[string]any)
			if event != nil {
				eventTypes = append(eventTypes, durableEventType(event))
			}
		}
		has := func(want string) bool {
			for _, t := range eventTypes {
				if t == want {
					return true
				}
			}
			return false
		}
		assert(has("user/message") && has("assistant/message"),
			fmt.Sprintf("durable events recorded (%s)", strings.Join(eventTypes, ",")))
	})

	// 6. uploads + parts + attachment read-back
	step("uploads", func() {
		if sessionID == "" {
			fail("uploads skipped: no session")
			return
		}
		tinyPng, err := base64.StdEncoding.DecodeString(
			"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
		if err != nil {
			fail("decode tiny png: " + err.Error())
			return
		}
		fileReceipt, err := client.UploadFile([]byte("attachment file body"), "notes-upload.txt",
			harness.UploadOptions{SessionID: sessionID})
		if err != nil {
			fail("file upload: " + err.Error())
			return
		}
		imageReceipt, err := client.UploadFile(tinyPng, "pixel.png",
			harness.UploadOptions{SessionID: sessionID, MediaType: "image/png"})
		if err != nil {
			fail("image upload: " + err.Error())
			return
		}
		fileRef, _ := fileReceipt["attachment"].(map[string]any)
		imageRef, _ := imageReceipt["attachment"].(map[string]any)
		assert(str(fileReceipt["receiptId"]) != "" && str(fileRef["name"]) == "notes-upload.txt",
			fmt.Sprintf("file upload receipt (%s)", jsonText(fileReceipt)))
		assert(str(imageRef["mediaType"]) == "image/png",
			fmt.Sprintf("image upload staged as png (%s)", jsonText(imageReceipt)))
		parts := []any{
			map[string]any{"type": "text", "text": "看这张图"},
			map[string]any{"type": "image", "receiptId": str(imageReceipt["receiptId"])},
			map[string]any{"type": "file", "receiptId": str(fileReceipt["receiptId"])},
		}
		if _, err := client.SendMessageParts(sessionID, "看这张图", parts); err != nil {
			fail("sendMessageParts: " + err.Error())
			return
		}
		if _, err := stream.WaitFor(isSessionEvent(sessionID, "turn/end"), 8*time.Second); err != nil {
			fail("parts turn/end frame: " + err.Error())
		}
		partsEvents, err := client.GetSessionEvents(sessionID)
		if err != nil {
			fail("parts getSessionEvents: " + err.Error())
			return
		}
		imageID := str(imageRef["attachmentId"])
		var userParts map[string]any
		for _, item := range partsEvents {
			event, _ := item.(map[string]any)
			if event == nil {
				continue
			}
			if str(event["type"]) == "user/message" && strings.Contains(jsonText(event), imageID) {
				userParts = event
				break
			}
		}
		assert(userParts != nil && strings.Contains(jsonText(userParts), "notes-upload.txt"),
			"durable parts event carries both attachment refs")
		roundTrip, err := client.GetAttachment(imageID)
		if err != nil {
			fail("getAttachment: " + err.Error())
			return
		}
		assert(bytes.Equal(roundTrip, tinyPng), "attachment read-back round-trips the bytes")
	})

	// 7. rename reflected in the listing + session/title frame
	step("rename", func() {
		if sessionID == "" {
			fail("rename skipped: no session")
			return
		}
		if _, err := client.RenameSession(sessionID, "适配器会话"); err != nil {
			fail("renameSession: " + err.Error())
			return
		}
		listed, err := client.ListSessions()
		if err != nil {
			fail("listSessions: " + err.Error())
			return
		}
		var renamedRow map[string]any
		for _, item := range listed {
			row, _ := item.(map[string]any)
			if row != nil && str(row["id"]) == sessionID {
				renamedRow = row
			}
		}
		assert(renamedRow != nil && str(renamedRow["title"]) == "适配器会话",
			fmt.Sprintf("listing shows the renamed title (%s)", jsonText(renamedRow)))
		if _, err := stream.WaitFor(func(frame harness.Frame) bool {
			return harness.FrameType(frame) == "session-event" && eventType(frame) == "session/title"
		}, 8*time.Second); err != nil {
			fail("session/title frame: " + err.Error())
			return
		}
		fmt.Println("ok: rename streamed as session/title")
	})

	// 8. tool mode — the presentation is a per-session composition choice, so
	// switching back on the same session refuses; a fresh session takes native.
	step("tool mode", func() {
		if sessionID == "" {
			fail("tool mode skipped: no session")
			return
		}
		if _, err := client.SetToolMode(sessionID, "ptc"); err != nil {
			fail("setToolMode(ptc): " + err.Error())
			return
		}
		nativeSession, err := client.CreateSession("")
		if err != nil {
			fail("native createSession: " + err.Error())
			return
		}
		if _, err := client.SetToolMode(str(nativeSession["sessionId"]), "native"); err != nil {
			fail("setToolMode(native): " + err.Error())
			return
		}
		fmt.Println("ok: tool-mode ptc set; a fresh session takes native")
	})

	// 9. references
	step("references", func() {
		if sessionID == "" {
			fail("references skipped: no session")
			return
		}
		allRefs, err := client.ListReferences(sessionID, "")
		if err != nil {
			fail("listReferences: " + err.Error())
			return
		}
		refPaths := []string{}
		for _, item := range allRefs {
			ref, _ := item.(map[string]any)
			refPaths = append(refPaths, str(ref["path"]))
		}
		seeded := false
		for _, p := range refPaths {
			if p == "notes.txt" {
				seeded = true
			}
		}
		assert(seeded, fmt.Sprintf("references list the seeded file (%s)", strings.Join(refPaths, ",")))
		filtered, err := client.ListReferences(sessionID, "notes")
		if err != nil {
			fail("listReferences(notes): " + err.Error())
			return
		}
		allMatch := len(filtered) >= 1
		for _, item := range filtered {
			ref, _ := item.(map[string]any)
			if !strings.Contains(str(ref["path"]), "notes") {
				allMatch = false
			}
		}
		assert(allMatch, fmt.Sprintf("reference query filters (%s)", jsonText(filtered)))
	})

	// 10. skills: create → catalog → delete
	step("skills", func() {
		if sessionID == "" {
			fail("skills skipped: no session")
			return
		}
		createdSkill, err := client.CreateSkill(map[string]any{
			"name":        "sdk-greeter",
			"description": "Says hello from the sdk conformance run",
		})
		if err != nil {
			fail("createSkill: " + err.Error())
		} else {
			assert(dataOK(createdSkill), fmt.Sprintf("skill created (%s)", jsonText(createdSkill)))
		}
		catalog, err := client.ListSkills(sessionID)
		if err != nil {
			fail("listSkills: " + err.Error())
			return
		}
		inCatalog := func(skills []any) bool {
			for _, item := range skills {
				skill, _ := item.(map[string]any)
				if skill != nil && str(skill["name"]) == "sdk-greeter" {
					return true
				}
			}
			return false
		}
		assert(inCatalog(catalog), "created skill appears in the catalog")
		managed, err := client.ListManagedSkills()
		if err != nil {
			fail("listManagedSkills: " + err.Error())
			return
		}
		assert(strings.Contains(jsonText(managed), "sdk-greeter"), "managed browse list sees the skill")
		if _, err := client.DeleteSkill("sdk-greeter"); err != nil {
			fail("deleteSkill: " + err.Error())
			return
		}
		catalogAfter, err := client.ListSkills(sessionID)
		if err != nil {
			fail("listSkills after delete: " + err.Error())
			return
		}
		assert(!inCatalog(catalogAfter), "deleted skill leaves the catalog")
	})

	// 11. workspaces — a session joins a workspace account at creation time
	// (same cwd), so the workspace must exist before the member session.
	step("workspaces", func() {
		if workspace == "" {
			fail("workspaces skipped: no workspace dir")
			return
		}
		workspaceCreated, err := client.CreateWorkspace(workspace)
		if err != nil {
			fail("createWorkspace: " + err.Error())
			return
		}
		workspaceRow, _ := workspaceCreated["workspace"].(map[string]any)
		workspaceID := str(workspaceRow["id"])
		assert(workspaceID != "", fmt.Sprintf("workspace created (%s)", jsonText(workspaceCreated)))
		if workspaceID == "" {
			return
		}
		if _, err := client.RenameWorkspace(workspaceID, "SDK 工作区"); err != nil {
			fail("renameWorkspace: " + err.Error())
		}
		memberSession, err := client.CreateSession(workspace)
		if err != nil {
			fail("member createSession: " + err.Error())
			return
		}
		memberSessionID := str(memberSession["sessionId"])
		if _, err := client.InsertSessionBefore(workspaceID, memberSessionID, ""); err != nil {
			fail("insertSessionBefore: " + err.Error())
		}
		if _, err := client.ReorderWorkspace(workspaceID, ""); err != nil {
			fail("reorderWorkspace: " + err.Error())
		}
		workspaces, err := client.ListWorkspaces()
		if err != nil {
			fail("listWorkspaces: " + err.Error())
			return
		}
		workspacesJSON := jsonText(workspaces)
		assert(strings.Contains(workspacesJSON, "SDK 工作区") && strings.Contains(workspacesJSON, memberSessionID),
			"workspace rename + session membership visible in the listing")
		if _, err := client.DeleteWorkspace(workspaceID); err != nil {
			fail("deleteWorkspace: " + err.Error())
			return
		}
		fmt.Println("ok: workspace lifecycle complete")
	})

	// 12. fork
	step("fork", func() {
		if sessionID == "" {
			fail("fork skipped: no session")
			return
		}
		forked, err := client.ForkSession(sessionID, nil)
		if err != nil {
			fail("forkSession: " + err.Error())
			return
		}
		childID := str(forked["sessionId"])
		assert(childID != "" && childID != sessionID, fmt.Sprintf("session forked (%s)", childID))
		childEvents, err := client.GetSessionEvents(childID)
		if err != nil {
			fail("child getSessionEvents: " + err.Error())
			return
		}
		inherits := false
		for _, item := range childEvents {
			event, _ := item.(map[string]any)
			if event != nil && str(event["type"]) == "user/message" {
				inherits = true
			}
		}
		assert(inherits, "forked child inherits the conversation prefix")
	})

	// 13. decisions: approval allow + reject. Runs on a fresh native-mode
	// session (the ptc presentation from step 8 never reaches host_echo). Note
	// decision-request frames carry no usable sessionId (""), so no filtering.
	var decisionID string
	step("decisions", func() {
		decisionSession, err := client.CreateSession("")
		if err != nil {
			fail("decision createSession: " + err.Error())
			return
		}
		decisionID = str(decisionSession["sessionId"])
		isDecisionRequest := func(frame harness.Frame) bool {
			return harness.FrameType(frame) == "decision-request"
		}
		cursor := len(stream.Frames())
		allowRun := make(chan sendResult, 1)
		go func() {
			data, err := client.SendMessage(decisionID, "/run 审批回声")
			allowRun <- sendResult{data, err}
		}()
		approval, err := stream.WaitForFrom(isDecisionRequest, 15*time.Second, cursor)
		if err != nil {
			fail("approval decision requested: " + err.Error())
			return
		}
		approvalBody, _ := approval["body"].(map[string]any)
		assert(str(approval["kind"]) == "approval" && str(approvalBody["toolName"]) == "host_echo",
			fmt.Sprintf("approval decision requested (%s)", frameText(approval)))
		if _, err := client.AnswerDecision(text(approval["id"]), map[string]any{"action": "allow"}); err != nil {
			fail("answerDecision(allow): " + err.Error())
		}
		allowResult, ok := awaitSend("approved turn completed", allowRun, 60*time.Second)
		if !ok {
			return
		}
		assert(allowResult.err == nil && dataOK(allowResult.data),
			fmt.Sprintf("approved turn completed (%s)", jsonText(allowResult.data)))
		if _, err := stream.WaitFor(func(frame harness.Frame) bool {
			return isSessionEvent(decisionID, "assistant/message")(frame) &&
				strings.Contains(frameText(frame), "审批回声")
		}, 8*time.Second); err != nil {
			fail("approved assistant echo: " + err.Error())
			return
		}
		fmt.Println("ok: approval allow flow completed")

		cursor = len(stream.Frames())
		rejectRun := make(chan sendResult, 1)
		go func() {
			data, err := client.SendMessage(decisionID, "/run 不要通过")
			rejectRun <- sendResult{data, err}
		}()
		rejection, err := stream.WaitForFrom(isDecisionRequest, 15*time.Second, cursor)
		if err != nil {
			fail("second approval requested: " + err.Error())
			return
		}
		assert(str(rejection["kind"]) == "approval", "second approval requested")
		if _, err := client.AnswerDecision(text(rejection["id"]), map[string]any{"action": "reject"}); err != nil {
			fail("answerDecision(reject): " + err.Error())
		}
		rejectResult, ok := awaitSend("rejected turn still completes", rejectRun, 60*time.Second)
		if !ok {
			return
		}
		assert(rejectResult.err == nil && dataOK(rejectResult.data), "rejected turn still completes")
		if _, err := stream.WaitFor(func(frame harness.Frame) bool {
			return isSessionEvent(decisionID, "assistant/message")(frame) &&
				strings.Contains(frameText(frame), "tool:")
		}, 8*time.Second); err != nil {
			fail("rejected assistant message: " + err.Error())
			return
		}
		fmt.Println("ok: approval reject flow completed")
	})

	// 14. cancel mid-turn
	step("cancel", func() {
		if decisionID == "" {
			fail("cancel skipped: no decision session")
			return
		}
		cancelledRun := make(chan sendResult, 1)
		go func() {
			data, err := client.SendMessage(decisionID, "别跑完")
			cancelledRun <- sendResult{data, err}
		}()
		if _, err := stream.WaitFor(isSessionEvent(decisionID, "turn/start"), 8*time.Second); err != nil {
			fail("cancel turn/start frame: " + err.Error())
			return
		}
		if _, err := client.CancelSession(decisionID); err != nil {
			fail("cancelSession: " + err.Error())
		}
		cancelResult, ok := awaitSend("cancelled call returns ok", cancelledRun, 60*time.Second)
		if !ok {
			return
		}
		assert(cancelResult.err == nil && dataOK(cancelResult.data), "cancelled call returns ok")
		cancelEvents, err := client.GetSessionEvents(decisionID)
		if err != nil {
			fail("cancel getSessionEvents: " + err.Error())
			return
		}
		var lastTurnEnd map[string]any
		for i := len(cancelEvents) - 1; i >= 0; i-- {
			event, _ := cancelEvents[i].(map[string]any)
			if event != nil && durableEventType(event) == "turn/end" {
				lastTurnEnd = event
				break
			}
		}
		assert(lastTurnEnd != nil && strings.Contains(jsonText(lastTurnEnd), "cancelled"),
			fmt.Sprintf("cancelled turn surfaces the abort (%s)", jsonText(lastTurnEnd)))
	})

	// 15. delete
	step("delete", func() {
		if sessionID == "" {
			fail("delete skipped: no session")
			return
		}
		if _, err := client.DeleteSession(sessionID); err != nil {
			fail("deleteSession: " + err.Error())
			return
		}
		listedAfterDelete, err := client.ListSessions()
		if err != nil {
			fail("listSessions after delete: " + err.Error())
			return
		}
		gone := true
		for _, item := range listedAfterDelete {
			row, _ := item.(map[string]any)
			if row != nil && str(row["id"]) == sessionID {
				gone = false
			}
		}
		assert(gone, "deleted session gone from the listing")
		if _, err := stream.WaitFor(func(frame harness.Frame) bool {
			return harness.FrameType(frame) == "session-deleted" && str(frame["sessionId"]) == sessionID
		}, 5*time.Second); err != nil {
			fail("session-deleted broadcast: " + err.Error())
			return
		}
		fmt.Println("ok: delete broadcast received")
	})

	// 16. remaining listings
	step("listings", func() {
		plugins, err := client.ListPlugins("")
		if err != nil {
			fail("listPlugins: " + err.Error())
		} else {
			assert(plugins != nil, "plugins listing ok")
		}
		mcp, err := client.ListMcpServers()
		if err != nil {
			fail("listMcpServers: " + err.Error())
		} else {
			servers, _ := mcp["servers"].([]any)
			assert(servers != nil, "mcp listing ok")
		}
		market, err := client.ListMarketIndexes("")
		if err != nil {
			fail("listMarketIndexes: " + err.Error())
		} else {
			indexes, _ := market["indexes"].([]any)
			assert(indexes != nil, "market indexes listing ok")
		}
		fmt.Println("ok: plugin/mcp/market listings answer")
	})

	// 17. providers + endpoint probe failure path
	step("providers", func() {
		providers, err := client.ListProviders()
		if err != nil {
			fail("listProviders: " + err.Error())
		} else {
			providerList, _ := providers["providers"].([]any)
			assert(providerList != nil, "providers listing ok")
		}
		if _, err := client.UpdateProviders([]any{
			map[string]any{"op": "set", "route": "sdk-conformance", "profile": map[string]any{"baseUrl": "https://sdk.example/v1"}},
		}); err != nil {
			fail("updateProviders(set): " + err.Error())
		}
		providersAfterSet, err := client.ListProviders()
		if err != nil {
			fail("listProviders after set: " + err.Error())
		} else {
			assert(strings.Contains(jsonText(providersAfterSet), "sdk-conformance"), "provider profile stored")
		}
		if _, err := client.UpdateProviders([]any{
			map[string]any{"op": "unset", "route": "sdk-conformance"},
		}); err != nil {
			fail("updateProviders(unset): " + err.Error())
		}
		providersAfterUnset, err := client.ListProviders()
		if err != nil {
			fail("listProviders after unset: " + err.Error())
		} else {
			assert(!strings.Contains(jsonText(providersAfterUnset), "sdk-conformance"), "provider profile removed")
		}
		probeError := ""
		if _, err := client.EndpointModels(harness.EndpointProbe{BaseURL: "http://127.0.0.1:1"}); err != nil {
			probeError = err.Error()
		}
		assert(strings.Contains(probeError, "could not reach"),
			fmt.Sprintf("unreachable endpoint probe fails (%s)", probeError))
		fmt.Println("ok: providers + endpoint probe behavior verified")
	})

	finish()
}

func finish() {
	if len(failures) > 0 {
		fmt.Fprintf(os.Stderr, "\n%d conformance failure(s):\n", len(failures))
		for _, failure := range failures {
			fmt.Fprintf(os.Stderr, " - %s\n", failure)
		}
		os.Exit(1)
	}
	fmt.Println("\nconformance: all checks passed")
}
