// HarnessClient — the Go interface adapter for the harness host service
// (sdk/CONTRACT.md §2). Thin, faithful HTTP client: every method maps one
// service route, payloads stay JSON-native.

package harness

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// defaultTimeout matches the TS reference: a turn can run long.
const defaultTimeout = 120 * time.Second

// ClientOptions mirrors the TS ClientOptions.
type ClientOptions struct {
	// Timeout is the per-request timeout (default 120s — a turn can run long).
	Timeout time.Duration
	// HTTP overrides the http.Client used for requests (tests / custom agents).
	HTTP *http.Client
}

// Client is the harness service adapter client. All request methods return
// JSON-native payloads: map[string]any for objects, []any for arrays,
// []byte for the raw binary endpoints.
type Client struct {
	// BaseURL is the service base URL without a trailing slash.
	BaseURL string
	// Timeout is the per-request timeout applied to every call.
	Timeout time.Duration

	http *http.Client
}

// NewClient builds a client for the service at baseURL (trailing slashes are
// trimmed). Zero-value options select the defaults.
func NewClient(baseURL string, options ...ClientOptions) *Client {
	opts := ClientOptions{}
	if len(options) > 0 {
		opts = options[0]
	}
	timeout := opts.Timeout
	if timeout <= 0 {
		timeout = defaultTimeout
	}
	httpClient := opts.HTTP
	if httpClient == nil {
		httpClient = &http.Client{}
	}
	if httpClient.Timeout == 0 {
		cloned := *httpClient
		cloned.Timeout = timeout
		httpClient = &cloned
	}
	return &Client{
		BaseURL: strings.TrimRight(baseURL, "/"),
		Timeout: timeout,
		http:    httpClient,
	}
}

// --- core request -----------------------------------------------------------

type requestOptions struct {
	query       url.Values
	json        any
	body        []byte
	contentType string
	wantBytes   bool
}

// request performs one HTTP call and resolves the envelope (CONTRACT §1):
// 2xx + ok=true → data; 2xx + ok=false → error with the envelope error;
// non-2xx → error with status + envelope error (fallback "http <status>");
// transport failure → its own error.
func (c *Client) request(method, path string, opts requestOptions) (any, error) {
	var bodyReader io.Reader
	contentType := ""
	if opts.json != nil {
		encoded, err := json.Marshal(opts.json)
		if err != nil {
			return nil, &HarnessError{Message: fmt.Sprintf("transport error: encode request body: %v", err)}
		}
		bodyReader = bytes.NewReader(encoded)
		contentType = "application/json"
	} else if opts.body != nil {
		bodyReader = bytes.NewReader(opts.body)
		contentType = opts.contentType
		if contentType == "" {
			contentType = "application/octet-stream"
		}
	}
	target := c.BaseURL + path
	if len(opts.query) > 0 {
		target += "?" + opts.query.Encode()
	}
	req, err := http.NewRequest(method, target, bodyReader)
	if err != nil {
		return nil, &HarnessError{Message: fmt.Sprintf("transport error: %v", err)}
	}
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, &HarnessError{Message: fmt.Sprintf("transport error: %v", err)}
	}
	defer resp.Body.Close()
	payload, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, &HarnessError{Message: fmt.Sprintf("transport error: %v", err)}
	}
	if opts.wantBytes {
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			return nil, &HarnessError{
				Status:  resp.StatusCode,
				Message: fmt.Sprintf("http %d", resp.StatusCode),
			}
		}
		return payload, nil
	}
	return resolveEnvelope(resp.StatusCode, payload)
}

type envelope struct {
	OK    bool   `json:"ok"`
	Data  any    `json:"data"`
	Error string `json:"error"`
}

func resolveEnvelope(status int, payload []byte) (any, error) {
	var env *envelope
	if len(payload) > 0 {
		var parsed envelope
		if err := json.Unmarshal(payload, &parsed); err == nil {
			env = &parsed
		}
	}
	if status < 200 || status >= 300 {
		if env != nil && env.Error != "" {
			return nil, &HarnessError{Status: status, Code: env.Error, Message: env.Error}
		}
		return nil, &HarnessError{Status: status, Message: "http " + strconv.Itoa(status)}
	}
	if env == nil || !env.OK {
		if env != nil && env.Error != "" {
			return nil, &HarnessError{Status: status, Code: env.Error, Message: env.Error}
		}
		return nil, &HarnessError{Status: status, Message: "missing envelope"}
	}
	return env.Data, nil
}

// asMap narrows a JSON-native payload to an object (nil when it is not one).
func asMap(data any, err error) (map[string]any, error) {
	if err != nil {
		return nil, err
	}
	m, _ := data.(map[string]any)
	return m, nil
}

// asList narrows a JSON-native payload to an array (nil when it is not one).
func asList(data any, err error) ([]any, error) {
	if err != nil {
		return nil, err
	}
	l, _ := data.([]any)
	return l, nil
}

// seg URL-escapes a path segment (mirrors encodeURIComponent usage in TS).
func seg(value string) string { return url.PathEscape(value) }

// --- system -------------------------------------------------------------------

// Health GETs /healthz and returns the unwrapped status fields
// (initialized, sessions, provider, model, ...).
func (c *Client) Health() (map[string]any, error) {
	return asMap(c.request(http.MethodGet, "/healthz", requestOptions{}))
}

// Status GETs /api/status (ABI status envelope).
func (c *Client) Status() (any, error) {
	return c.request(http.MethodGet, "/api/status", requestOptions{})
}

// SetPolicy PUTs /api/policy with { policy } ("ask" or "never").
func (c *Client) SetPolicy(policy string) (any, error) {
	return c.request(http.MethodPut, "/api/policy", requestOptions{
		json: map[string]any{"policy": policy},
	})
}

// AnswerDecision POSTs the decision payload to /api/decisions/:id.
func (c *Client) AnswerDecision(id string, payload map[string]any) (any, error) {
	return c.request(http.MethodPost, "/api/decisions/"+seg(id), requestOptions{json: payload})
}

// RestartService POSTs /api/service/restart (409 service/busy while a turn runs).
func (c *Client) RestartService() (any, error) {
	return c.request(http.MethodPost, "/api/service/restart", requestOptions{})
}

// GetConfig GETs /api/config (data omits secrets, has hasApiKey).
func (c *Client) GetConfig() (map[string]any, error) {
	return asMap(c.request(http.MethodGet, "/api/config", requestOptions{}))
}

// UpdateConfig PUTs /api/config with the patch.
func (c *Client) UpdateConfig(patch map[string]any) (any, error) {
	return c.request(http.MethodPut, "/api/config", requestOptions{json: patch})
}

// --- sessions -------------------------------------------------------------------

// ListSessions GETs /api/sessions.
func (c *Client) ListSessions() ([]any, error) {
	return asList(c.request(http.MethodGet, "/api/sessions", requestOptions{}))
}

// CreateSession POSTs /api/sessions with { cwd }.
func (c *Client) CreateSession(cwd string) (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/sessions", requestOptions{
		json: map[string]any{"cwd": cwd},
	}))
}

// GetSessionEvents GETs /api/sessions/:id/events.
func (c *Client) GetSessionEvents(sessionID string) ([]any, error) {
	return asList(c.request(http.MethodGet, "/api/sessions/"+seg(sessionID)+"/events", requestOptions{}))
}

// SendMessage POSTs /api/sessions/:id/messages with { text }; the call
// resolves only when the whole turn completes.
func (c *Client) SendMessage(sessionID, text string) (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/sessions/"+seg(sessionID)+"/messages", requestOptions{
		json: map[string]any{"text": text},
	}))
}

// SendMessageParts POSTs /api/sessions/:id/messages with { text, parts }.
// Parts are {type:"text",text} or {type:"image"|"file", receiptId}.
func (c *Client) SendMessageParts(sessionID, text string, parts []any) (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/sessions/"+seg(sessionID)+"/messages", requestOptions{
		json: map[string]any{"text": text, "parts": parts},
	}))
}

// RenameSession POSTs /api/sessions/:id/rename with { title }.
func (c *Client) RenameSession(sessionID, title string) (any, error) {
	return c.request(http.MethodPost, "/api/sessions/"+seg(sessionID)+"/rename", requestOptions{
		json: map[string]any{"title": title},
	})
}

// CompactSession POSTs /api/sessions/:id/compact.
func (c *Client) CompactSession(sessionID string) (any, error) {
	return c.request(http.MethodPost, "/api/sessions/"+seg(sessionID)+"/compact", requestOptions{})
}

// ForkSession POSTs /api/sessions/:id/fork with { atSeq } (omitted when nil).
func (c *Client) ForkSession(sessionID string, atSeq *int) (map[string]any, error) {
	body := map[string]any{}
	if atSeq != nil {
		body["atSeq"] = *atSeq
	}
	return asMap(c.request(http.MethodPost, "/api/sessions/"+seg(sessionID)+"/fork", requestOptions{
		json: body,
	}))
}

// SetToolMode POSTs /api/sessions/:id/tool-mode with { mode }. Re-declaring a
// different mode on the same session refuses (ok:false) — toggle on a fresh
// session instead.
func (c *Client) SetToolMode(sessionID, mode string) (any, error) {
	return c.request(http.MethodPost, "/api/sessions/"+seg(sessionID)+"/tool-mode", requestOptions{
		json: map[string]any{"mode": mode},
	})
}

// CancelSession POSTs /api/sessions/:id/cancel with an empty JSON object.
func (c *Client) CancelSession(sessionID string) (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/sessions/"+seg(sessionID)+"/cancel", requestOptions{
		json: map[string]any{},
	}))
}

// DeleteSession DELETEs /api/sessions/:id.
func (c *Client) DeleteSession(sessionID string) (any, error) {
	return c.request(http.MethodDelete, "/api/sessions/"+seg(sessionID), requestOptions{})
}

// SessionLedgerOp POSTs /api/sessions/:id/:op for op in
// archive|unarchive|pin|unpin.
func (c *Client) SessionLedgerOp(sessionID, op string) (any, error) {
	return c.request(http.MethodPost, "/api/sessions/"+seg(sessionID)+"/"+seg(op), requestOptions{})
}

// --- uploads & references ---------------------------------------------------------

// UploadOptions carries the optional uploadFile query parameters.
type UploadOptions struct {
	// SessionID scopes the upload to a session (omitted when empty).
	SessionID string
	// MediaType tags the upload (omitted when empty).
	MediaType string
}

// UploadFile POSTs the raw bytes to /api/session/uploadFileBinary with
// name/sessionId/mediaType query parameters and returns the receipt
// { receiptId, attachment }.
func (c *Client) UploadFile(fileBytes []byte, name string, options UploadOptions) (map[string]any, error) {
	query := url.Values{}
	query.Set("name", name)
	if options.SessionID != "" {
		query.Set("sessionId", options.SessionID)
	}
	if options.MediaType != "" {
		query.Set("mediaType", options.MediaType)
	}
	return asMap(c.request(http.MethodPost, "/api/session/uploadFileBinary", requestOptions{
		query: query,
		body:  fileBytes,
	}))
}

// GetAttachment GETs /api/attachments/:id and returns the raw bytes.
func (c *Client) GetAttachment(attachmentID string) ([]byte, error) {
	data, err := c.request(http.MethodGet, "/api/attachments/"+seg(attachmentID), requestOptions{
		wantBytes: true,
	})
	if err != nil {
		return nil, err
	}
	raw, _ := data.([]byte)
	return raw, nil
}

// ListReferences GETs /api/references with sessionId/q; q is always sent
// (empty string matches the service default), sessionId only when set.
// Data is [{ path, kind }].
func (c *Client) ListReferences(sessionID, query string) ([]any, error) {
	values := url.Values{}
	if sessionID != "" {
		values.Set("sessionId", sessionID)
	}
	values.Set("q", query)
	return asList(c.request(http.MethodGet, "/api/references", requestOptions{query: values}))
}

// --- skills -----------------------------------------------------------------------

// ListSkills GETs /api/skills with the optional sessionId query.
func (c *Client) ListSkills(sessionID string) ([]any, error) {
	query := url.Values{}
	if sessionID != "" {
		query.Set("sessionId", sessionID)
	}
	return asList(c.request(http.MethodGet, "/api/skills", requestOptions{query: query}))
}

// ListManagedSkills GETs /api/skills/manage.
func (c *Client) ListManagedSkills() (map[string]any, error) {
	return asMap(c.request(http.MethodGet, "/api/skills/manage", requestOptions{}))
}

// CreateSkill POSTs the draft to /api/skills/manage
// ({ name, description, whenToUse?, body? }).
func (c *Client) CreateSkill(draft map[string]any) (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/skills/manage", requestOptions{json: draft}))
}

// ImportSkill POSTs /api/skills/manage/import with { path }.
func (c *Client) ImportSkill(path string) (any, error) {
	return c.request(http.MethodPost, "/api/skills/manage/import", requestOptions{
		json: map[string]any{"path": path},
	})
}

// DeleteSkill DELETEs /api/skills/manage/:name.
func (c *Client) DeleteSkill(name string) (any, error) {
	return c.request(http.MethodDelete, "/api/skills/manage/"+seg(name), requestOptions{})
}

// --- workspaces ---------------------------------------------------------------------

// ListWorkspaces GETs /api/workspaces.
func (c *Client) ListWorkspaces() (any, error) {
	return c.request(http.MethodGet, "/api/workspaces", requestOptions{})
}

// CreateWorkspace POSTs /api/workspaces with { path }.
func (c *Client) CreateWorkspace(path string) (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/workspaces", requestOptions{
		json: map[string]any{"path": path},
	}))
}

// InitializeDefaultWorkspaces POSTs /api/workspaces/initialize-default.
func (c *Client) InitializeDefaultWorkspaces() (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/workspaces/initialize-default", requestOptions{}))
}

// ReorderWorkspace POSTs /api/workspaces/reorder with { id, beforeId? };
// beforeID is omitted when empty.
func (c *Client) ReorderWorkspace(id, beforeID string) (any, error) {
	body := map[string]any{"id": id}
	if beforeID != "" {
		body["beforeId"] = beforeID
	}
	return c.request(http.MethodPost, "/api/workspaces/reorder", requestOptions{json: body})
}

// RenameWorkspace POSTs /api/workspaces/:id/rename with { title }.
func (c *Client) RenameWorkspace(id, title string) (any, error) {
	return c.request(http.MethodPost, "/api/workspaces/"+seg(id)+"/rename", requestOptions{
		json: map[string]any{"title": title},
	})
}

// InsertSessionBefore POSTs /api/workspaces/:id/insert-session with
// { sessionId, beforeSessionId? }; beforeSessionID is omitted when empty.
func (c *Client) InsertSessionBefore(workspaceID, sessionID, beforeSessionID string) (any, error) {
	body := map[string]any{"sessionId": sessionID}
	if beforeSessionID != "" {
		body["beforeSessionId"] = beforeSessionID
	}
	return c.request(http.MethodPost, "/api/workspaces/"+seg(workspaceID)+"/insert-session", requestOptions{
		json: body,
	})
}

// DeleteWorkspace DELETEs /api/workspaces/:id.
func (c *Client) DeleteWorkspace(id string) (any, error) {
	return c.request(http.MethodDelete, "/api/workspaces/"+seg(id), requestOptions{})
}

// --- plugins & install jobs -----------------------------------------------------------

// ListPlugins GETs /api/plugins with the optional language query.
func (c *Client) ListPlugins(language string) ([]any, error) {
	query := url.Values{}
	if language != "" {
		query.Set("language", language)
	}
	return asList(c.request(http.MethodGet, "/api/plugins", requestOptions{query: query}))
}

// InstallOptions carries the optional installPlugin body fields; both are
// omitted when zero (Enabled nil / RequestID empty).
type InstallOptions struct {
	Enabled   *bool
	RequestID string
}

// InstallPlugin POSTs /api/plugins/install with { spec, enabled?, requestId? }
// and returns { requestId, started }.
func (c *Client) InstallPlugin(spec string, options InstallOptions) (map[string]any, error) {
	body := map[string]any{"spec": spec}
	if options.Enabled != nil {
		body["enabled"] = *options.Enabled
	}
	if options.RequestID != "" {
		body["requestId"] = options.RequestID
	}
	return asMap(c.request(http.MethodPost, "/api/plugins/install", requestOptions{json: body}))
}

// InstallStatus GETs /api/plugins/install/:requestId.
func (c *Client) InstallStatus(requestID string) (map[string]any, error) {
	return asMap(c.request(http.MethodGet, "/api/plugins/install/"+seg(requestID), requestOptions{}))
}

// CancelInstall POSTs /api/plugins/install/cancel with { requestId }.
func (c *Client) CancelInstall(requestID string) (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/plugins/install/cancel", requestOptions{
		json: map[string]any{"requestId": requestID},
	}))
}

// InspectPlugin POSTs /api/plugins/install/inspect with { spec }.
func (c *Client) InspectPlugin(spec string) (any, error) {
	return c.request(http.MethodPost, "/api/plugins/install/inspect", requestOptions{
		json: map[string]any{"spec": spec},
	})
}

// ListPluginVersions GETs /api/plugins/versions with { name } and returns the
// unwrapped versions array (empty when the service sends none).
func (c *Client) ListPluginVersions(name string) ([]any, error) {
	data, err := asMap(c.request(http.MethodGet, "/api/plugins/versions", requestOptions{
		query: url.Values{"name": {name}},
	}))
	if err != nil {
		return nil, err
	}
	versions, _ := data["versions"].([]any)
	if versions == nil {
		versions = []any{}
	}
	return versions, nil
}

// SetPluginEnabled POSTs /api/plugins/:name/enable or /disable.
func (c *Client) SetPluginEnabled(name string, enabled bool) (any, error) {
	action := "disable"
	if enabled {
		action = "enable"
	}
	return c.request(http.MethodPost, "/api/plugins/"+seg(name)+"/"+action, requestOptions{})
}

// SetPluginEntryEnabled POSTs /api/plugins/:name/entries/:entryId/enable|disable.
func (c *Client) SetPluginEntryEnabled(name, entryID string, enabled bool) (any, error) {
	action := "disable"
	if enabled {
		action = "enable"
	}
	return c.request(http.MethodPost, "/api/plugins/"+seg(name)+"/entries/"+seg(entryID)+"/"+action, requestOptions{})
}

// PluginDetail GETs /api/plugins/:name/detail with the optional language query.
func (c *Client) PluginDetail(name, language string) (any, error) {
	query := url.Values{}
	if language != "" {
		query.Set("language", language)
	}
	return c.request(http.MethodGet, "/api/plugins/"+seg(name)+"/detail", requestOptions{query: query})
}

// UpdatePlugin POSTs /api/plugins/:name/update with { version? } (omitted when
// empty).
func (c *Client) UpdatePlugin(name, version string) (any, error) {
	body := map[string]any{}
	if version != "" {
		body["version"] = version
	}
	return c.request(http.MethodPost, "/api/plugins/"+seg(name)+"/update", requestOptions{json: body})
}

// RemovePlugin DELETEs /api/plugins/:name.
func (c *Client) RemovePlugin(name string) (any, error) {
	return c.request(http.MethodDelete, "/api/plugins/"+seg(name), requestOptions{})
}

// --- mcp ------------------------------------------------------------------------------

// ListMcpServers GETs /api/mcp ({ servers: [...] }).
func (c *Client) ListMcpServers() (map[string]any, error) {
	return asMap(c.request(http.MethodGet, "/api/mcp", requestOptions{}))
}

// AddMcpServer POSTs the server draft to /api/mcp
// ({ name, command, args?, env?, cwd?, enabled? }).
func (c *Client) AddMcpServer(server map[string]any) (map[string]any, error) {
	return asMap(c.request(http.MethodPost, "/api/mcp", requestOptions{json: server}))
}

// ReconnectMcpServer POSTs /api/mcp/:name/reconnect.
func (c *Client) ReconnectMcpServer(name string) (any, error) {
	return c.request(http.MethodPost, "/api/mcp/"+seg(name)+"/reconnect", requestOptions{})
}

// RemoveMcpServer DELETEs /api/mcp/:name.
func (c *Client) RemoveMcpServer(name string) (any, error) {
	return c.request(http.MethodDelete, "/api/mcp/"+seg(name), requestOptions{})
}

// --- plugin market -----------------------------------------------------------------------

// ListMarketIndexes GETs /api/plugin-market/indexes ({ indexes: [...] }).
func (c *Client) ListMarketIndexes(language string) (map[string]any, error) {
	query := url.Values{}
	if language != "" {
		query.Set("language", language)
	}
	return asMap(c.request(http.MethodGet, "/api/plugin-market/indexes", requestOptions{query: query}))
}

// SetMarketIndexes POSTs /api/plugin-market/indexes with { urls }.
func (c *Client) SetMarketIndexes(urls []string) (any, error) {
	entries := make([]any, len(urls))
	for i, u := range urls {
		entries[i] = u
	}
	return c.request(http.MethodPost, "/api/plugin-market/indexes", requestOptions{
		json: map[string]any{"urls": entries},
	})
}

// SearchMarket POSTs /api/plugin-market/search with { url, query, language? }.
func (c *Client) SearchMarket(target, query, language string) (any, error) {
	body := map[string]any{"url": target, "query": query}
	if language != "" {
		body["language"] = language
	}
	return c.request(http.MethodPost, "/api/plugin-market/search", requestOptions{json: body})
}

// MarketEntryDetail GETs /api/plugin-market/detail with url/name/version/language
// query parameters (version and language omitted when empty).
func (c *Client) MarketEntryDetail(target, name, version, language string) (any, error) {
	query := url.Values{}
	query.Set("url", target)
	query.Set("name", name)
	if version != "" {
		query.Set("version", version)
	}
	if language != "" {
		query.Set("language", language)
	}
	return c.request(http.MethodGet, "/api/plugin-market/detail", requestOptions{query: query})
}

// --- providers & endpoint probe -------------------------------------------------------------

// ListProviders GETs /api/providers.
func (c *Client) ListProviders() (map[string]any, error) {
	return asMap(c.request(http.MethodGet, "/api/providers", requestOptions{}))
}

// UpdateProviders PUTs /api/providers with { ops } (op in
// set|unset|set-key|unset-key, as JSON-native maps).
func (c *Client) UpdateProviders(ops []any) (map[string]any, error) {
	return asMap(c.request(http.MethodPut, "/api/providers", requestOptions{
		json: map[string]any{"ops": ops},
	}))
}

// ActivateProvider POSTs /api/providers/activate with { route, model? }.
func (c *Client) ActivateProvider(route, model string) (map[string]any, error) {
	body := map[string]any{"route": route}
	if model != "" {
		body["model"] = model
	}
	return asMap(c.request(http.MethodPost, "/api/providers/activate", requestOptions{json: body}))
}

// EndpointProbe describes an endpoint models probe.
type EndpointProbe struct {
	// BaseURL is the endpoint base URL (omitted when empty).
	BaseURL string
	// APIKey is sent as the apiKey query parameter (omitted when empty).
	APIKey string
	// Route optionally scopes the probe (omitted when empty).
	Route string
	// Headers is JSON-encoded into the headers query parameter (omitted when
	// empty).
	Headers map[string]string
}

// EndpointModels GETs /api/endpoint/models with the probe encoded as query
// parameters.
func (c *Client) EndpointModels(probe EndpointProbe) (map[string]any, error) {
	query := url.Values{}
	if probe.BaseURL != "" {
		query.Set("baseURL", probe.BaseURL)
	}
	if probe.APIKey != "" {
		query.Set("apiKey", probe.APIKey)
	}
	if probe.Route != "" {
		query.Set("route", probe.Route)
	}
	if len(probe.Headers) > 0 {
		encoded, err := json.Marshal(probe.Headers)
		if err != nil {
			return nil, &HarnessError{Message: fmt.Sprintf("transport error: encode headers: %v", err)}
		}
		query.Set("headers", string(encoded))
	}
	return asMap(c.request(http.MethodGet, "/api/endpoint/models", requestOptions{query: query}))
}
