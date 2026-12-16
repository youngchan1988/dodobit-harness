package harness

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"time"
)

// Options configures Start.
type Options struct {
	// DataDir holds session JSONL files, attachments and the writable skill root.
	DataDir string
	// WasmPath overrides the bundled core.
	WasmPath string
	// Config is the initial harness config (mode, provider, model, baseUrl,
	// apiKey, headers, compactionThreshold, plugins, mcp).
	Config Config
	// MockDelay pauses before each mock LLM answer (observable mid-turn events).
	MockDelay time.Duration
	// BootTimeout bounds Start (default 30s).
	BootTimeout time.Duration
	// LLM retry/deadline knobs for OpenAI mode.
	MaxLLMRetries int
	LLMRetryBase  time.Duration
	LLMTimeout    time.Duration
	// Logger receives worker log lines.
	Logger func(string)
}

func normalizeOptions(opts Options) Options {
	if opts.DataDir == "" {
		opts.DataDir = filepath.Join(os.TempDir(), "dodobit-harness")
	}
	if opts.BootTimeout == 0 {
		opts.BootTimeout = 30 * time.Second
	}
	if opts.MaxLLMRetries == 0 {
		opts.MaxLLMRetries = envInt("DODOBIT_LLM_MAX_RETRIES", 3)
	}
	if opts.LLMRetryBase == 0 {
		opts.LLMRetryBase = envDuration("DODOBIT_LLM_RETRY_BASE_MS", 500*time.Millisecond)
	}
	if opts.LLMTimeout == 0 {
		opts.LLMTimeout = envDuration("DODOBIT_LLM_TIMEOUT_MS", 300*time.Second)
	}
	if opts.Config == nil {
		opts.Config = Config{}
	}
	return opts
}

func envInt(name string, fallback int) int {
	if value, err := strconv.Atoi(os.Getenv(name)); err == nil {
		return value
	}
	return fallback
}

func envDuration(name string, fallback time.Duration) time.Duration {
	if value, err := strconv.Atoi(os.Getenv(name)); err == nil {
		return time.Duration(value) * time.Millisecond
	}
	return fallback
}

// Backend is an embedded harness instance: one wasm store on one goroutine.
type Backend struct {
	inner    *inner
	dataDir  string
	receiptsMu sync.Mutex
	receipts map[string]AttachmentRef
	receiptSeq uint64
}

// Start boots the core and runs abi_init.
func Start(ctx context.Context, opts Options) (*Backend, error) {
	opts = normalizeOptions(opts)
	if err := os.MkdirAll(filepath.Join(opts.DataDir, "sessions"), 0o755); err != nil {
		return nil, err
	}
	in := &inner{
		commands: make(chan command),
		config:   opts.Config.Clone(),
		logger:   opts.Logger,
	}
	backend := &Backend{inner: in, dataDir: opts.DataDir, receipts: map[string]AttachmentRef{}}
	ready := make(chan error, 1)
	go backend.run(opts, ready)
	select {
	case err := <-ready:
		if err != nil {
			return nil, err
		}
		return backend, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-time.After(opts.BootTimeout):
		return nil, newError("boot timeout")
	}
}

// DataDir is the directory the backend persists into.
func (b *Backend) DataDir() string { return b.dataDir }

// LastStatus is the last pushed status snapshot (no round trip).
func (b *Backend) LastStatus() *StatusInfo {
	b.inner.statusMu.Lock()
	defer b.inner.statusMu.Unlock()
	if b.inner.status == nil {
		return nil
	}
	status := *b.inner.status
	return &status
}

// Config is the start config plus every SetLLMConfig patch.
func (b *Backend) Config() Config {
	b.inner.configMu.Lock()
	defer b.inner.configMu.Unlock()
	return b.inner.config.Clone()
}

// Status returns the abi_status snapshot.
func (b *Backend) Status(ctx context.Context) (StatusInfo, error) {
	var status StatusInfo
	err := b.callInto(ctx, &status, "abi_status", "")
	return status, err
}

// SetLLMConfig patches the config and applies it to the harness.
func (b *Backend) SetLLMConfig(ctx context.Context, patch Config) (map[string]any, error) {
	return b.configCommand(ctx, patch)
}

// SetApprovalPolicy switches between ask and never.
func (b *Backend) SetApprovalPolicy(ctx context.Context, policy string) (map[string]any, error) {
	var out map[string]any
	err := b.callInto(ctx, &out, "abi_set_approval_policy", `{"policy":`+strconv.Quote(policy)+`}`)
	return out, err
}

// SetToolMode declares the tool presentation for a session.
func (b *Backend) SetToolMode(ctx context.Context, sessionID, mode string) (map[string]any, error) {
	var out map[string]any
	err := b.callInto(ctx, &out, "abi_set_tool_mode", sessionID, mode)
	return out, err
}

// CreateSession starts a session, optionally with a working directory.
func (b *Backend) CreateSession(ctx context.Context, cwd string) (CreateSessionResult, error) {
	var out CreateSessionResult
	err := b.callInto(ctx, &out, "abi_create_session", cwd)
	return out, err
}

// ListSessions lists stored sessions.
func (b *Backend) ListSessions(ctx context.Context) ([]SessionMeta, error) {
	var out []SessionMeta
	err := b.callInto(ctx, &out, "abi_list_sessions", "")
	return out, err
}

// GetSessionEvents returns the durable log of one session.
func (b *Backend) GetSessionEvents(ctx context.Context, sessionID string) ([]Event, error) {
	var out []Event
	err := b.callInto(ctx, &out, "abi_get_session", sessionID)
	return out, err
}

// SendMessage runs one turn; it settles after turn/end.
func (b *Backend) SendMessage(ctx context.Context, sessionID, text string) (TurnResult, error) {
	var out TurnResult
	err := b.callInto(ctx, &out, "abi_send_message", sessionID, text)
	return out, err
}

// SendMessageParts runs one turn with attachment parts. Receipt ids resolve
// to durable refs before the call; text rides as the leading text part.
func (b *Backend) SendMessageParts(ctx context.Context, sessionID, text string, parts []Part) (TurnResult, error) {
	var blocks []map[string]any
	if text != "" {
		blocks = append(blocks, map[string]any{"type": "text", "text": text})
	}
	for _, part := range parts {
		if part.Type == "text" {
			blocks = append(blocks, map[string]any{"type": "text", "text": part.Text})
			continue
		}
		ref, err := b.receipt(part.ReceiptID)
		if err != nil {
			return TurnResult{}, err
		}
		blocks = append(blocks, map[string]any{"type": part.Type, "attachment": ref})
	}
	if len(blocks) == 0 {
		return TurnResult{}, newError("parts must not be empty")
	}
	raw, err := json.Marshal(blocks)
	if err != nil {
		return TurnResult{}, err
	}
	var out TurnResult
	err = b.callInto(ctx, &out, "abi_send_message_parts", sessionID, string(raw))
	return out, err
}

// RenameSession sets a session title.
func (b *Backend) RenameSession(ctx context.Context, sessionID, title string) (map[string]any, error) {
	var out map[string]any
	err := b.callInto(ctx, &out, "abi_rename_session", sessionID, title)
	return out, err
}

// DeleteSession removes a session.
func (b *Backend) DeleteSession(ctx context.Context, sessionID string) (map[string]any, error) {
	var out map[string]any
	err := b.callInto(ctx, &out, "abi_delete_session", sessionID)
	return out, err
}

// ForkSession copies an inclusive log prefix into a fresh child session.
func (b *Backend) ForkSession(ctx context.Context, sessionID string, boundary *int) (ForkResult, error) {
	arg := ""
	if boundary != nil {
		arg = strconv.Itoa(*boundary)
	}
	var out ForkResult
	err := b.callInto(ctx, &out, "abi_fork_session", sessionID, arg)
	return out, err
}

// CompactSession compacts the session history.
func (b *Backend) CompactSession(ctx context.Context, sessionID string) (any, error) {
	return b.call(ctx, "abi_compact_session", sessionID)
}

// ListSkills returns the user-invocable skill catalog.
func (b *Backend) ListSkills(ctx context.Context, sessionID string) ([]SkillEntry, error) {
	var out []SkillEntry
	err := b.callInto(ctx, &out, "abi_list_skills", sessionID)
	return out, err
}

// OnEvent registers an event listener; unsubscribe removes it.
func (b *Backend) OnEvent(fn func(EmitFrame)) (unsubscribe func()) {
	b.inner.eventsMu.Lock()
	id := b.inner.nextListener
	b.inner.nextListener++
	b.inner.events = append(b.inner.events, eventListener{id: id, fn: fn})
	b.inner.eventsMu.Unlock()
	return func() {
		b.inner.eventsMu.Lock()
		defer b.inner.eventsMu.Unlock()
		listeners := b.inner.events[:0]
		for _, listener := range b.inner.events {
			if listener.id != id {
				listeners = append(listeners, listener)
			}
		}
		b.inner.events = listeners
	}
}

// OnDecision registers the approval/question handler (one at a time).
func (b *Backend) OnDecision(fn func(DecisionRequest) DecisionAnswer) (unsubscribe func()) {
	b.inner.decisionMu.Lock()
	b.inner.decision = fn
	b.inner.decisionMu.Unlock()
	return func() {
		b.inner.decisionMu.Lock()
		b.inner.decision = nil
		b.inner.decisionMu.Unlock()
	}
}

// Cancel sets the flag the LLM seam checks at its next dispatch boundary.
func (b *Backend) Cancel() { b.inner.cancelled.Store(true) }

// Close stops the backend. A running turn is allowed to finish; the host
// goroutine is abandoned after a grace period.
func (b *Backend) Close() error {
	if !b.inner.closed.CompareAndSwap(false, true) {
		return nil
	}
	b.inner.cancelled.Store(true)
	done := make(chan struct{})
	select {
	case b.inner.commands <- command{kind: commandShutdown, done: done}:
	case <-time.After(5 * time.Second):
		return nil
	}
	select {
	case <-done:
	case <-time.After(5 * time.Second):
	}
	return nil
}

func (b *Backend) call(ctx context.Context, function string, args ...string) (any, error) {
	if b.inner.closed.Load() {
		return nil, newError("backend closed")
	}
	b.inner.callMu.Lock()
	defer b.inner.callMu.Unlock()
	reply := make(chan result, 1)
	select {
	case b.inner.commands <- command{kind: commandCall, function: function, args: args, reply: reply}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	select {
	case r := <-reply:
		return r.value, r.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (b *Backend) callInto(ctx context.Context, out any, function string, args ...string) error {
	value, err := b.call(ctx, function, args...)
	if err != nil {
		return err
	}
	if out == nil {
		return nil
	}
	raw, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return json.Unmarshal(raw, out)
}

func (b *Backend) configCommand(ctx context.Context, patch Config) (map[string]any, error) {
	if b.inner.closed.Load() {
		return nil, newError("backend closed")
	}
	b.inner.callMu.Lock()
	defer b.inner.callMu.Unlock()
	reply := make(chan result, 1)
	select {
	case b.inner.commands <- command{kind: commandConfig, patch: patch, reply: reply}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	select {
	case r := <-reply:
		if r.err != nil {
			return nil, r.err
		}
		out, _ := r.value.(map[string]any)
		return out, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// ListReferences returns `@` menu candidates under the session cwd.
func (b *Backend) ListReferences(ctx context.Context, sessionID, query string) ([]ReferenceCandidate, error) {
	cwd := ""
	if sessionID != "" {
		sessions, err := b.ListSessions(ctx)
		if err != nil {
			return nil, err
		}
		for _, session := range sessions {
			if session.ID == sessionID {
				cwd = session.Cwd
				break
			}
		}
	}
	if cwd == "" {
		return []ReferenceCandidate{}, nil
	}
	reply := make(chan result, 1)
	select {
	case b.inner.commands <- command{kind: commandReferences, cwd: cwd, query: query, reply: reply}:
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	select {
	case r := <-reply:
		if r.err != nil {
			return nil, r.err
		}
		candidates, _ := r.value.([]ReferenceCandidate)
		return candidates, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}
