// Adapter unit tests: envelope handling, error mapping, and per-method HTTP
// shapes against an in-process mock (sdk/CONTRACT.md §1–2), mirroring
// sdk/typescript/test/unit.test.ts.

package harness

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"sync"
	"testing"
)

type mockReply struct {
	status int
	json   any    // marshaled as the response body when raw == nil
	raw    []byte // raw byte body (wins over json when non-nil)
}

type recordedRequest struct {
	method string
	path   string // escaped path (as on the wire)
	query  url.Values
	header http.Header
	body   []byte
}

type mockServer struct {
	*httptest.Server

	mu       sync.Mutex
	requests []recordedRequest
}

// startMock boots an in-process harness-host mock. route maps a request to a
// canned reply; unmatched requests answer 404 with the standard no-route
// envelope.
func startMock(t *testing.T, route func(recordedRequest) *mockReply) *mockServer {
	t.Helper()
	m := &mockServer{}
	m.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			body = nil
		}
		rec := recordedRequest{
			method: r.Method,
			path:   r.URL.EscapedPath(),
			query:  r.URL.Query(),
			header: r.Header,
			body:   body,
		}
		m.mu.Lock()
		m.requests = append(m.requests, rec)
		m.mu.Unlock()
		reply := route(rec)
		if reply == nil {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusNotFound)
			fmt.Fprintf(w, `{"ok":false,"error":"no route: %s %s"}`, rec.method, rec.path)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(reply.status)
		if reply.raw != nil {
			_, _ = w.Write(reply.raw)
			return
		}
		encoded, err := json.Marshal(reply.json)
		if err != nil {
			encoded = []byte("null")
		}
		_, _ = w.Write(encoded)
	}))
	t.Cleanup(m.Close)
	return m
}

func (m *mockServer) last(t *testing.T) recordedRequest {
	t.Helper()
	m.mu.Lock()
	defer m.mu.Unlock()
	if len(m.requests) == 0 {
		t.Fatal("no requests recorded")
	}
	return m.requests[len(m.requests)-1]
}

func okEnvelope(data any) *mockReply {
	return &mockReply{status: 200, json: map[string]any{"ok": true, "data": data}}
}

func jsonBody(t *testing.T, req recordedRequest) map[string]any {
	t.Helper()
	var parsed map[string]any
	if err := json.Unmarshal(req.body, &parsed); err != nil {
		t.Fatalf("request body is not a JSON object: %v (%s)", err, req.body)
	}
	return parsed
}

func harnessErr(t *testing.T, err error) *HarnessError {
	t.Helper()
	if err == nil {
		t.Fatal("expected an error, got nil")
	}
	var target *HarnessError
	if !errors.As(err, &target) {
		t.Fatalf("expected *HarnessError, got %T: %v", err, err)
	}
	return target
}

func assertDeepEqual(t *testing.T, got, want any) {
	t.Helper()
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("payload mismatch:\n got: %#v\nwant: %#v", got, want)
	}
}

func boolPtr(v bool) *bool { return &v }
func intPtr(v int) *int    { return &v }

func TestHealthReturnsDataAndSurfaces503NotReady(t *testing.T) {
	healthCalls := 0
	m := startMock(t, func(req recordedRequest) *mockReply {
		if req.method == http.MethodGet && req.path == "/healthz" {
			healthCalls++
			if healthCalls == 1 {
				return okEnvelope(map[string]any{"uptime_s": float64(3), "mode": "mock"})
			}
			return &mockReply{status: 503, json: map[string]any{"ok": false, "error": "harness worker not ready"}}
		}
		return nil
	})
	client := NewClient(m.URL)

	health, err := client.Health()
	if err != nil {
		t.Fatalf("health: %v", err)
	}
	assertDeepEqual(t, health["mode"], "mock")

	_, err = client.Health()
	hErr := harnessErr(t, err)
	if hErr.Status != 503 {
		t.Fatalf("status = %d, want 503", hErr.Status)
	}
	if hErr.Code != "harness worker not ready" {
		t.Fatalf("code = %q, want %q", hErr.Code, "harness worker not ready")
	}
}

func TestOkFalseWithHTTP200MapsToAdapterError(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		if req.method == http.MethodGet && req.path == "/api/sessions" {
			return &mockReply{status: 200, json: map[string]any{"ok": false, "error": "session/unknown"}}
		}
		return nil
	})
	client := NewClient(m.URL)

	_, err := client.ListSessions()
	hErr := harnessErr(t, err)
	if hErr.Status != 200 {
		t.Fatalf("status = %d, want 200", hErr.Status)
	}
	if hErr.Code != "session/unknown" {
		t.Fatalf("code = %q, want %q", hErr.Code, "session/unknown")
	}
}

func TestNonEnvelope500BodyFallsBackToStatusLine(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		return &mockReply{status: 500, json: map[string]any{"dead": "beef"}}
	})
	client := NewClient(m.URL)

	_, err := client.Status()
	hErr := harnessErr(t, err)
	if hErr.Status != 500 {
		t.Fatalf("status = %d, want 500", hErr.Status)
	}
	if !strings.Contains(hErr.Message, "http 500") {
		t.Fatalf("message = %q, want it to contain %q", hErr.Message, "http 500")
	}
}

func TestTransportFailureIsItsOwnError(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply { return nil })
	baseURL := m.URL
	m.Close() // kill the listener before the call

	client := NewClient(baseURL)
	_, err := client.Status()
	hErr := harnessErr(t, err)
	if hErr.Status != 0 || hErr.Code != "" {
		t.Fatalf("status/code = %d/%q, want 0/\"\"", hErr.Status, hErr.Code)
	}
	if !strings.HasPrefix(hErr.Message, "transport error:") {
		t.Fatalf("message = %q, want the transport error prefix", hErr.Message)
	}
}

func TestSessionMethodsHitTheirRoutesWithTheRightBodies(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		switch {
		case req.method == http.MethodGet && req.path == "/api/sessions":
			return okEnvelope([]any{map[string]any{"id": "s1"}})
		case req.method == http.MethodPost && req.path == "/api/sessions":
			return okEnvelope(map[string]any{"sessionId": "s-new"})
		case req.method == http.MethodGet && req.path == "/api/sessions/a%20b%2Fc/events":
			return okEnvelope([]any{})
		case req.method == http.MethodPost && req.path == "/api/sessions/s1/messages":
			return okEnvelope(map[string]any{"status": "completed"})
		case req.method == http.MethodPost && req.path == "/api/sessions/s1/rename":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPost && req.path == "/api/sessions/s1/fork":
			return okEnvelope(map[string]any{"sessionId": "s-child"})
		case req.method == http.MethodPost && req.path == "/api/sessions/s1/tool-mode":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPost && req.path == "/api/sessions/s1/cancel":
			return okEnvelope(map[string]any{"cancelling": true})
		case req.method == http.MethodPost && req.path == "/api/sessions/s1/pin":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodDelete && req.path == "/api/sessions/s1":
			return okEnvelope(map[string]any{})
		}
		return nil
	})
	client := NewClient(m.URL)

	listed, err := client.ListSessions()
	if err != nil {
		t.Fatalf("listSessions: %v", err)
	}
	assertDeepEqual(t, listed, []any{map[string]any{"id": "s1"}})

	created, err := client.CreateSession("/tmp/w")
	if err != nil {
		t.Fatalf("createSession: %v", err)
	}
	assertDeepEqual(t, created, map[string]any{"sessionId": "s-new"})
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"cwd": "/tmp/w"})

	events, err := client.GetSessionEvents("a b/c")
	if err != nil {
		t.Fatalf("getSessionEvents: %v", err)
	}
	assertDeepEqual(t, events, []any{})
	if got := m.last(t).path; got != "/api/sessions/a%20b%2Fc/events" {
		t.Fatalf("events path = %q", got)
	}

	sent, err := client.SendMessage("s1", "你好")
	if err != nil {
		t.Fatalf("sendMessage: %v", err)
	}
	assertDeepEqual(t, sent, map[string]any{"status": "completed"})
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"text": "你好"})

	if _, err := client.RenameSession("s1", "标题"); err != nil {
		t.Fatalf("renameSession: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"title": "标题"})

	forked, err := client.ForkSession("s1", nil)
	if err != nil {
		t.Fatalf("forkSession: %v", err)
	}
	assertDeepEqual(t, forked, map[string]any{"sessionId": "s-child"})
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{})

	if _, err := client.ForkSession("s1", intPtr(7)); err != nil {
		t.Fatalf("forkSession(7): %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"atSeq": float64(7)})

	if _, err := client.SetToolMode("s1", "ptc"); err != nil {
		t.Fatalf("setToolMode: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"mode": "ptc"})

	cancelled, err := client.CancelSession("s1")
	if err != nil {
		t.Fatalf("cancelSession: %v", err)
	}
	assertDeepEqual(t, cancelled, map[string]any{"cancelling": true})

	if _, err := client.SessionLedgerOp("s1", "pin"); err != nil {
		t.Fatalf("sessionLedgerOp: %v", err)
	}
	if got := m.last(t).path; got != "/api/sessions/s1/pin" {
		t.Fatalf("ledger path = %q", got)
	}

	if _, err := client.DeleteSession("s1"); err != nil {
		t.Fatalf("deleteSession: %v", err)
	}
	if got := m.last(t).method; got != http.MethodDelete {
		t.Fatalf("delete method = %q", got)
	}
}

func TestSendMessagePartsPostsTheResolvedPartList(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		if req.method == http.MethodPost && req.path == "/api/sessions/s1/messages" {
			return okEnvelope(map[string]any{"status": "completed"})
		}
		return nil
	})
	client := NewClient(m.URL)

	_, err := client.SendMessageParts("s1", "看图", []any{
		map[string]any{"type": "text", "text": "看图"},
		map[string]any{"type": "image", "receiptId": "r1"},
		map[string]any{"type": "file", "receiptId": "r2"},
	})
	if err != nil {
		t.Fatalf("sendMessageParts: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{
		"text": "看图",
		"parts": []any{
			map[string]any{"type": "text", "text": "看图"},
			map[string]any{"type": "image", "receiptId": "r1"},
			map[string]any{"type": "file", "receiptId": "r2"},
		},
	})
}

func TestUploadFilePostsRawBytesWithQueryParamsAndReturnsReceipt(t *testing.T) {
	payload := []byte("attachment file body")
	m := startMock(t, func(req recordedRequest) *mockReply {
		if req.method == http.MethodPost && req.path == "/api/session/uploadFileBinary" {
			return okEnvelope(map[string]any{
				"receiptId":  "r9",
				"attachment": map[string]any{"name": "notes.txt", "bytes": float64(20)},
			})
		}
		return nil
	})
	client := NewClient(m.URL)

	receipt, err := client.UploadFile(payload, "notes.txt", UploadOptions{SessionID: "s1", MediaType: "text/plain"})
	if err != nil {
		t.Fatalf("uploadFile: %v", err)
	}
	assertDeepEqual(t, receipt, map[string]any{
		"receiptId":  "r9",
		"attachment": map[string]any{"name": "notes.txt", "bytes": float64(20)},
	})
	req := m.last(t)
	if got := req.query.Get("name"); got != "notes.txt" {
		t.Fatalf("name query = %q", got)
	}
	if got := req.query.Get("sessionId"); got != "s1" {
		t.Fatalf("sessionId query = %q", got)
	}
	if got := req.query.Get("mediaType"); got != "text/plain" {
		t.Fatalf("mediaType query = %q", got)
	}
	if got := req.header.Get("Content-Type"); got != "application/octet-stream" {
		t.Fatalf("content-type = %q", got)
	}
	if string(req.body) != "attachment file body" {
		t.Fatalf("body = %q", req.body)
	}
}

func TestGetAttachmentReturnsRawBytesAndRefuses404(t *testing.T) {
	png := []byte{0x89, 0x50, 0x4e, 0x47}
	m := startMock(t, func(req recordedRequest) *mockReply {
		switch {
		case req.method == http.MethodGet && req.path == "/api/attachments/a1":
			return &mockReply{status: 200, raw: png}
		case req.method == http.MethodGet && req.path == "/api/attachments/nope":
			return &mockReply{status: 404, json: map[string]any{"ok": false, "error": "no such attachment"}}
		}
		return nil
	})
	client := NewClient(m.URL)

	raw, err := client.GetAttachment("a1")
	if err != nil {
		t.Fatalf("getAttachment: %v", err)
	}
	if string(raw) != string(png) {
		t.Fatalf("bytes = %v, want %v", raw, png)
	}

	_, err = client.GetAttachment("nope")
	hErr := harnessErr(t, err)
	if hErr.Status != 404 {
		t.Fatalf("status = %d, want 404", hErr.Status)
	}
}

func TestReferencesAndSkillsShapeTheirQueriesAndBodies(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		switch {
		case req.method == http.MethodGet && req.path == "/api/references":
			return okEnvelope([]any{map[string]any{"path": "a.ts", "kind": "file"}})
		case req.method == http.MethodGet && req.path == "/api/skills":
			return okEnvelope([]any{})
		case req.method == http.MethodGet && req.path == "/api/skills/manage":
			return okEnvelope(map[string]any{"roots": []any{}, "skills": []any{}})
		case req.method == http.MethodPost && req.path == "/api/skills/manage":
			return okEnvelope(map[string]any{"name": "greeter"})
		case req.method == http.MethodPost && req.path == "/api/skills/manage/import":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodDelete && req.path == "/api/skills/manage/greeter":
			return okEnvelope(map[string]any{})
		}
		return nil
	})
	client := NewClient(m.URL)

	if _, err := client.ListReferences("s1", "nested"); err != nil {
		t.Fatalf("listReferences: %v", err)
	}
	req := m.last(t)
	if got := req.query.Get("sessionId"); got != "s1" {
		t.Fatalf("sessionId query = %q", got)
	}
	if got := req.query.Get("q"); got != "nested" {
		t.Fatalf("q query = %q", got)
	}

	if _, err := client.ListSkills("s2"); err != nil {
		t.Fatalf("listSkills: %v", err)
	}
	if got := m.last(t).query.Get("sessionId"); got != "s2" {
		t.Fatalf("skills sessionId query = %q", got)
	}

	if _, err := client.ListManagedSkills(); err != nil {
		t.Fatalf("listManagedSkills: %v", err)
	}
	if _, err := client.CreateSkill(map[string]any{"name": "greeter", "description": "Says hello", "body": "# Greeter"}); err != nil {
		t.Fatalf("createSkill: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"name": "greeter", "description": "Says hello", "body": "# Greeter"})

	if _, err := client.ImportSkill("/tmp/skill"); err != nil {
		t.Fatalf("importSkill: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"path": "/tmp/skill"})

	if _, err := client.DeleteSkill("greeter"); err != nil {
		t.Fatalf("deleteSkill: %v", err)
	}
	if got := m.last(t).method; got != http.MethodDelete {
		t.Fatalf("deleteSkill method = %q", got)
	}
}

func TestWorkspaceMethodsCoverCreateRenameInsertReorderDelete(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		switch {
		case req.method == http.MethodGet && req.path == "/api/workspaces":
			return okEnvelope(map[string]any{"accounts": []any{}, "archived": []any{}, "pinned": []any{}})
		case req.method == http.MethodPost && req.path == "/api/workspaces":
			return okEnvelope(map[string]any{"workspace": map[string]any{"id": "w1"}, "created": true})
		case req.method == http.MethodPost && req.path == "/api/workspaces/initialize-default":
			return okEnvelope(map[string]any{"created": false})
		case req.method == http.MethodPost && req.path == "/api/workspaces/reorder":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPost && req.path == "/api/workspaces/w1/rename":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPost && req.path == "/api/workspaces/w1/insert-session":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodDelete && req.path == "/api/workspaces/w1":
			return okEnvelope(map[string]any{})
		}
		return nil
	})
	client := NewClient(m.URL)

	if _, err := client.ListWorkspaces(); err != nil {
		t.Fatalf("listWorkspaces: %v", err)
	}
	if _, err := client.CreateWorkspace("/tmp/proj"); err != nil {
		t.Fatalf("createWorkspace: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"path": "/tmp/proj"})

	if _, err := client.InitializeDefaultWorkspaces(); err != nil {
		t.Fatalf("initializeDefaultWorkspaces: %v", err)
	}
	if _, err := client.ReorderWorkspace("w1", "w0"); err != nil {
		t.Fatalf("reorderWorkspace(before): %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"id": "w1", "beforeId": "w0"})

	if _, err := client.ReorderWorkspace("w1", ""); err != nil {
		t.Fatalf("reorderWorkspace: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"id": "w1"})

	if _, err := client.RenameWorkspace("w1", "项目"); err != nil {
		t.Fatalf("renameWorkspace: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"title": "项目"})

	if _, err := client.InsertSessionBefore("w1", "s2", "s1"); err != nil {
		t.Fatalf("insertSessionBefore(before): %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"sessionId": "s2", "beforeSessionId": "s1"})

	if _, err := client.InsertSessionBefore("w1", "s2", ""); err != nil {
		t.Fatalf("insertSessionBefore: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"sessionId": "s2"})

	if _, err := client.DeleteWorkspace("w1"); err != nil {
		t.Fatalf("deleteWorkspace: %v", err)
	}
	if got := m.last(t).method; got != http.MethodDelete {
		t.Fatalf("deleteWorkspace method = %q", got)
	}
}

func TestPluginSurfacesInstallJobTogglesDetailUpdateRemove(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		switch {
		case req.method == http.MethodGet && req.path == "/api/plugins":
			return okEnvelope([]any{})
		case req.method == http.MethodPost && req.path == "/api/plugins/install":
			return okEnvelope(map[string]any{"requestId": "pi-1", "started": true})
		case req.method == http.MethodGet && req.path == "/api/plugins/install/pi-1":
			return okEnvelope(map[string]any{"status": "done"})
		case req.method == http.MethodPost && req.path == "/api/plugins/install/cancel":
			return okEnvelope(map[string]any{"status": "not-running"})
		case req.method == http.MethodPost && req.path == "/api/plugins/install/inspect":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodGet && req.path == "/api/plugins/versions":
			return okEnvelope(map[string]any{"versions": []any{"1.0.0"}})
		case req.method == http.MethodPost && req.path == "/api/plugins/pack/enable":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPost && req.path == "/api/plugins/pack/entries/e1/disable":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodGet && req.path == "/api/plugins/pack/detail":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPost && req.path == "/api/plugins/pack/update":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodDelete && req.path == "/api/plugins/pack":
			return okEnvelope(map[string]any{})
		}
		return nil
	})
	client := NewClient(m.URL)

	if _, err := client.ListPlugins("go"); err != nil {
		t.Fatalf("listPlugins: %v", err)
	}
	if got := m.last(t).query.Get("language"); got != "go" {
		t.Fatalf("language query = %q", got)
	}

	installed, err := client.InstallPlugin("npm:dodobit-time", InstallOptions{Enabled: boolPtr(true), RequestID: "pi-1"})
	if err != nil {
		t.Fatalf("installPlugin: %v", err)
	}
	assertDeepEqual(t, installed, map[string]any{"requestId": "pi-1", "started": true})
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"spec": "npm:dodobit-time", "enabled": true, "requestId": "pi-1"})

	if _, err := client.InstallStatus("pi-1"); err != nil {
		t.Fatalf("installStatus: %v", err)
	}
	if _, err := client.CancelInstall("pi-1"); err != nil {
		t.Fatalf("cancelInstall: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"requestId": "pi-1"})

	if _, err := client.InspectPlugin("npm:dodobit-time"); err != nil {
		t.Fatalf("inspectPlugin: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"spec": "npm:dodobit-time"})

	versions, err := client.ListPluginVersions("pack")
	if err != nil {
		t.Fatalf("listPluginVersions: %v", err)
	}
	assertDeepEqual(t, versions, []any{"1.0.0"})
	if got := m.last(t).query.Get("name"); got != "pack" {
		t.Fatalf("versions name query = %q", got)
	}

	if _, err := client.SetPluginEnabled("pack", true); err != nil {
		t.Fatalf("setPluginEnabled: %v", err)
	}
	if _, err := client.SetPluginEntryEnabled("pack", "e1", false); err != nil {
		t.Fatalf("setPluginEntryEnabled: %v", err)
	}
	if got := m.last(t).path; got != "/api/plugins/pack/entries/e1/disable" {
		t.Fatalf("entry toggle path = %q", got)
	}

	if _, err := client.PluginDetail("pack", "rust"); err != nil {
		t.Fatalf("pluginDetail: %v", err)
	}
	if got := m.last(t).query.Get("language"); got != "rust" {
		t.Fatalf("detail language query = %q", got)
	}

	if _, err := client.UpdatePlugin("pack", "1.1.0"); err != nil {
		t.Fatalf("updatePlugin(version): %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"version": "1.1.0"})

	if _, err := client.UpdatePlugin("pack", ""); err != nil {
		t.Fatalf("updatePlugin: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{})

	if _, err := client.RemovePlugin("pack"); err != nil {
		t.Fatalf("removePlugin: %v", err)
	}
	if got := m.last(t).method; got != http.MethodDelete {
		t.Fatalf("removePlugin method = %q", got)
	}
}

func TestMcpAndPluginMarketMethodsBuildTheirRequests(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		switch {
		case req.method == http.MethodGet && req.path == "/api/mcp":
			return okEnvelope(map[string]any{"servers": []any{}})
		case req.method == http.MethodPost && req.path == "/api/mcp":
			return okEnvelope(map[string]any{"name": "fs", "connected": false})
		case req.method == http.MethodPost && req.path == "/api/mcp/fs/reconnect":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodDelete && req.path == "/api/mcp/fs":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodGet && req.path == "/api/plugin-market/indexes":
			return okEnvelope(map[string]any{"indexes": []any{}})
		case req.method == http.MethodPost && req.path == "/api/plugin-market/indexes":
			return okEnvelope(map[string]any{"indexes": []any{}})
		case req.method == http.MethodPost && req.path == "/api/plugin-market/search":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodGet && req.path == "/api/plugin-market/detail":
			return okEnvelope(map[string]any{})
		}
		return nil
	})
	client := NewClient(m.URL)

	if _, err := client.ListMcpServers(); err != nil {
		t.Fatalf("listMcpServers: %v", err)
	}
	if _, err := client.AddMcpServer(map[string]any{
		"name": "fs", "command": "npx", "args": []any{"-y", "fs-mcp"}, "enabled": false,
	}); err != nil {
		t.Fatalf("addMcpServer: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{
		"name":    "fs",
		"command": "npx",
		"args":    []any{"-y", "fs-mcp"},
		"enabled": false,
	})

	if _, err := client.ReconnectMcpServer("fs"); err != nil {
		t.Fatalf("reconnectMcpServer: %v", err)
	}
	if _, err := client.RemoveMcpServer("fs"); err != nil {
		t.Fatalf("removeMcpServer: %v", err)
	}
	if got := m.last(t).method; got != http.MethodDelete {
		t.Fatalf("removeMcpServer method = %q", got)
	}

	if _, err := client.ListMarketIndexes(""); err != nil {
		t.Fatalf("listMarketIndexes: %v", err)
	}
	if _, err := client.SetMarketIndexes([]string{"https://example/index.json"}); err != nil {
		t.Fatalf("setMarketIndexes: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"urls": []any{"https://example/index.json"}})

	if _, err := client.SearchMarket("https://example/index.json", "time", "go"); err != nil {
		t.Fatalf("searchMarket: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"url": "https://example/index.json", "query": "time", "language": "go"})

	if _, err := client.MarketEntryDetail("https://example/index.json", "time", "1.2.0", "dart"); err != nil {
		t.Fatalf("marketEntryDetail: %v", err)
	}
	req := m.last(t)
	if got := req.query.Get("url"); got != "https://example/index.json" {
		t.Fatalf("detail url query = %q", got)
	}
	if got := req.query.Get("version"); got != "1.2.0" {
		t.Fatalf("detail version query = %q", got)
	}
	if got := req.query.Get("language"); got != "dart" {
		t.Fatalf("detail language query = %q", got)
	}
}

func TestProvidersEndpointProbeConfigAndPolicyBuildTheirPayloads(t *testing.T) {
	m := startMock(t, func(req recordedRequest) *mockReply {
		switch {
		case req.method == http.MethodGet && req.path == "/api/providers":
			return okEnvelope(map[string]any{"providers": []any{}, "activeProvider": nil})
		case req.method == http.MethodPut && req.path == "/api/providers":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPost && req.path == "/api/providers/activate":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodGet && req.path == "/api/endpoint/models":
			return okEnvelope(map[string]any{"url": "http://x/models", "models": []any{}})
		case req.method == http.MethodGet && req.path == "/api/config":
			return okEnvelope(map[string]any{"mode": "mock", "hasApiKey": false})
		case req.method == http.MethodPut && req.path == "/api/config":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPut && req.path == "/api/policy":
			return okEnvelope(map[string]any{})
		case req.method == http.MethodPost && req.path == "/api/decisions/d1":
			return okEnvelope(map[string]any{"delivered": true})
		case req.method == http.MethodPost && req.path == "/api/service/restart":
			return okEnvelope(map[string]any{"restarted": true})
		}
		return nil
	})
	client := NewClient(m.URL)

	if _, err := client.ListProviders(); err != nil {
		t.Fatalf("listProviders: %v", err)
	}
	if _, err := client.UpdateProviders([]any{
		map[string]any{"op": "set", "route": "starter", "profile": map[string]any{"baseUrl": "https://starter.example/v1"}},
		map[string]any{"op": "set-key", "route": "starter", "apiKey": "sk-1"},
		map[string]any{"op": "unset-key", "route": "starter"},
		map[string]any{"op": "unset", "route": "starter"},
	}); err != nil {
		t.Fatalf("updateProviders: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{
		"ops": []any{
			map[string]any{"op": "set", "route": "starter", "profile": map[string]any{"baseUrl": "https://starter.example/v1"}},
			map[string]any{"op": "set-key", "route": "starter", "apiKey": "sk-1"},
			map[string]any{"op": "unset-key", "route": "starter"},
			map[string]any{"op": "unset", "route": "starter"},
		},
	})

	if _, err := client.ActivateProvider("starter", "starter-chat"); err != nil {
		t.Fatalf("activateProvider: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"route": "starter", "model": "starter-chat"})

	if _, err := client.EndpointModels(EndpointProbe{
		BaseURL: "http://x/v1",
		APIKey:  "k",
		Headers: map[string]string{"X-Lab": "1"},
	}); err != nil {
		t.Fatalf("endpointModels: %v", err)
	}
	probe := m.last(t)
	if got := probe.query.Get("baseURL"); got != "http://x/v1" {
		t.Fatalf("probe baseURL query = %q", got)
	}
	if got := probe.query.Get("apiKey"); got != "k" {
		t.Fatalf("probe apiKey query = %q", got)
	}
	var headers map[string]any
	if err := json.Unmarshal([]byte(probe.query.Get("headers")), &headers); err != nil {
		t.Fatalf("probe headers query is not JSON: %v", err)
	}
	assertDeepEqual(t, headers, map[string]any{"X-Lab": "1"})

	config, err := client.GetConfig()
	if err != nil {
		t.Fatalf("getConfig: %v", err)
	}
	assertDeepEqual(t, config["mode"], "mock")

	if _, err := client.UpdateConfig(map[string]any{"mode": "openai", "model": "deepseek-chat"}); err != nil {
		t.Fatalf("updateConfig: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"mode": "openai", "model": "deepseek-chat"})

	if _, err := client.SetPolicy("never"); err != nil {
		t.Fatalf("setPolicy: %v", err)
	}
	assertDeepEqual(t, jsonBody(t, m.last(t)), map[string]any{"policy": "never"})

	if _, err := client.AnswerDecision("d1", map[string]any{"action": "allow"}); err != nil {
		t.Fatalf("answerDecision: %v", err)
	}
	if got := m.last(t).path; got != "/api/decisions/d1" {
		t.Fatalf("answerDecision path = %q", got)
	}

	if _, err := client.RestartService(); err != nil {
		t.Fatalf("restartService: %v", err)
	}
	if got := m.last(t).path; got != "/api/service/restart" {
		t.Fatalf("restartService path = %q", got)
	}
}
