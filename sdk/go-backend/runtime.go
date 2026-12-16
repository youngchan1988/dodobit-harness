package harness

import (
	"context"
	_ "embed"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf16"

	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
)

//go:embed core/harness.wasm
var bundledCore []byte

type commandKind int

const (
	commandCall commandKind = iota
	commandConfig
	commandReferences
	commandShutdown
)

type command struct {
	kind     commandKind
	function string
	args     []string
	patch    Config
	cwd      string
	query    string
	reply    chan result
	done     chan struct{}
}

type result struct {
	value any
	err   error
}

type eventListener struct {
	id uint64
	fn func(EmitFrame)
}

// inner is the state shared between the facade and the wasm host goroutine.
type inner struct {
	callMu       sync.Mutex
	commands     chan command
	eventsMu     sync.Mutex
	events       []eventListener
	nextListener uint64
	decisionMu   sync.Mutex
	decision     func(DecisionRequest) DecisionAnswer
	statusMu     sync.Mutex
	status       *StatusInfo
	configMu     sync.Mutex
	config       Config
	cancelled    atomic.Bool
	closed       atomic.Bool
	logger       func(string)
}

func (in *inner) setConfig(config Config) {
	in.configMu.Lock()
	in.config = config
	in.configMu.Unlock()
}

func (in *inner) logf(format string, args ...any) {
	if in.logger != nil {
		in.logger(fmt.Sprintf(format, args...))
	}
}

// host owns the wasm module and the seam state; it runs entirely on the
// single goroutine that executes wasm calls.
type host struct {
	inner            *inner
	dataDir          string
	config           Config
	currentSessionID string
	mockDelay        time.Duration
	maxRetries       int
	retryBase        time.Duration
	timeout          time.Duration
	exec             *execSeam
}

func (b *Backend) run(opts Options, ready chan<- error) {
	ctx := context.Background()
	r := wazero.NewRuntime(ctx)
	defer r.Close(ctx)

	h := &host{
		inner:      b.inner,
		dataDir:    opts.DataDir,
		config:     opts.Config.Clone(),
		mockDelay:  opts.MockDelay,
		maxRetries: opts.MaxLLMRetries,
		retryBase:  opts.LLMRetryBase,
		timeout:    opts.LLMTimeout,
		exec:       newExecSeam(opts.DataDir),
	}

	builder := r.NewHostModuleBuilder("host")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) {
		var frame EmitFrame
		if err := json.Unmarshal([]byte(readHostBytes(m.Memory(), p)), &frame); err == nil {
			h.dispatchEvent(frame)
		}
	}).Export("emit")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		request := readHostBytes(m.Memory(), p)
		var reply string
		if h.inner.cancelled.Swap(false) {
			reply = cancelledChunks()
		} else if h.config.isOpenAI() {
			reply = h.openAIRequest(request)
		} else {
			if h.mockDelay > 0 {
				time.Sleep(h.mockDelay)
			}
			if h.inner.cancelled.Swap(false) {
				reply = cancelledChunks()
			} else {
				reply = mockLLM(request)
			}
		}
		h.feedChunks(m, reply)
		ptr, _ := h.allocBytes(m, []byte(reply))
		return ptr
	}).Export("llm_request")
	builder.NewFunctionBuilder().WithFunc(func() uint64 {
		return uint64(time.Now().UnixMilli())
	}).Export("now_ms")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		id := readHostBytes(m.Memory(), p)
		content, _ := os.ReadFile(sessionFile(h.dataDir, id))
		ptr, _ := h.allocBytes(m, content)
		return ptr
	}).Export("read_session_file")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, idPtr, contentPtr uint32) {
		id := readHostBytes(m.Memory(), idPtr)
		content := readHostBytes(m.Memory(), contentPtr)
		_ = writeSession(h.dataDir, id, content)
	}).Export("write_session_file")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, idPtr, contentPtr uint32) {
		id := readHostBytes(m.Memory(), idPtr)
		content := readHostBytes(m.Memory(), contentPtr)
		_ = appendSession(h.dataDir, id, content)
	}).Export("append_session_file")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, _ uint32) uint32 {
		raw, _ := json.Marshal(listSessionIDs(h.dataDir))
		ptr, _ := h.allocBytes(m, raw)
		return ptr
	}).Export("list_session_ids")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) {
		id := readHostBytes(m.Memory(), p)
		_ = os.Remove(sessionFile(h.dataDir, id))
	}).Export("remove_session_file")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		var request DecisionRequest
		_ = json.Unmarshal([]byte(readHostBytes(m.Memory(), p)), &request)
		h.inner.decisionMu.Lock()
		handler := h.inner.decision
		h.inner.decisionMu.Unlock()
		answer := DecisionAnswer(Cancel())
		if handler != nil {
			answer = safeDecision(handler, request)
		}
		raw, err := json.Marshal(answer)
		if err != nil {
			raw = []byte(`{"action":"cancel"}`)
		}
		ptr, _ := h.allocBytes(m, raw)
		return ptr
	}).Export("decision_request")
	builder.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		reply := h.exec.exec(readHostBytes(m.Memory(), p))
		ptr, _ := h.allocBytes(m, []byte(reply))
		return ptr
	}).Export("exec")
	if _, err := builder.Instantiate(ctx); err != nil {
		ready <- err
		return
	}

	clock := r.NewHostModuleBuilder("__moonbit_time_unstable")
	clock.NewFunctionBuilder().WithFunc(func() uint64 { return uint64(time.Now().UnixMilli()) }).Export("now")
	if _, err := clock.Instantiate(ctx); err != nil {
		ready <- err
		return
	}
	spec := r.NewHostModuleBuilder("spectest")
	spec.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, c uint32) {}).Export("print_char")
	if _, err := spec.Instantiate(ctx); err != nil {
		ready <- err
		return
	}

	wasm := bundledCore
	if opts.WasmPath != "" {
		data, err := os.ReadFile(opts.WasmPath)
		if err != nil {
			ready <- err
			return
		}
		wasm = data
	}
	compiled, err := r.CompileModule(ctx, wasm)
	if err != nil {
		ready <- err
		return
	}
	m, err := r.InstantiateModule(ctx, compiled, wazero.NewModuleConfig().WithName("harness"))
	if err != nil {
		ready <- err
		return
	}

	initConfig, _ := json.Marshal(h.config)
	if _, err := h.callExport(m, "abi_init", string(initConfig)); err != nil {
		ready <- err
		return
	}
	if err := h.pushStatus(m); err != nil {
		ready <- err
		return
	}
	ready <- nil

	for cmd := range b.inner.commands {
		switch cmd.kind {
		case commandCall:
			if isSessionScoped(cmd.function) && len(cmd.args) > 0 {
				h.currentSessionID = cmd.args[0]
			}
			text, err := h.callExport(m, cmd.function, cmd.args...)
			var value any
			if err == nil {
				value, err = unwrapEnvelope(text)
			}
			cmd.reply <- result{value: value, err: err}
			_ = h.pushStatus(m)
		case commandConfig:
			merged := h.config.Clone()
			for key, value := range cmd.patch {
				merged[key] = value
			}
			h.config = merged
			h.inner.setConfig(merged)
			raw, _ := json.Marshal(merged)
			text, err := h.callExport(m, "abi_set_llm_config", string(raw))
			var value any
			if err == nil {
				value, err = unwrapEnvelope(text)
			}
			cmd.reply <- result{value: value, err: err}
			_ = h.pushStatus(m)
		case commandReferences:
			cmd.reply <- result{value: h.exec.listReferences(cmd.cwd, cmd.query, 50)}
		case commandShutdown:
			h.exec.dispose()
			close(cmd.done)
			return
		}
	}
}

func isSessionScoped(function string) bool {
	switch function {
	case "abi_send_message", "abi_send_message_parts", "abi_compact_session":
		return true
	}
	return false
}

func safeDecision(
	handler func(DecisionRequest) DecisionAnswer,
	request DecisionRequest,
) (answer DecisionAnswer) {
	defer func() {
		if recover() != nil {
			answer = Cancel()
		}
	}()
	answer = handler(request)
	if answer == nil {
		return Cancel()
	}
	return answer
}

func (h *host) dispatchEvent(frame EmitFrame) {
	h.inner.eventsMu.Lock()
	listeners := append([]eventListener(nil), h.inner.events...)
	h.inner.eventsMu.Unlock()
	for _, listener := range listeners {
		func() {
			defer func() { _ = recover() }()
			listener.fn(frame)
		}()
	}
}

func (h *host) openAIRequest(request string) string {
	return llmRequest(request, llmOptions{
		config:    h.config,
		sessionID: h.currentSessionID,
		dataDir:   h.dataDir,
		cancelled: &h.inner.cancelled,
		maxRetries: h.maxRetries,
		retryBase:  h.retryBase,
		timeout:    h.timeout,
	})
}

// --- MoonBit object marshalling -------------------------------------------

// readString reads a MoonBit String (UTF-16LE, length at ptr-4).
func readString(mem api.Memory, ptr uint32) string {
	if ptr == 0 {
		return ""
	}
	length, ok := mem.ReadUint32Le(ptr - 4)
	if !ok {
		return ""
	}
	raw, ok := mem.Read(ptr, length*2)
	if !ok {
		return ""
	}
	units := make([]uint16, length)
	for i := range units {
		units[i] = binary.LittleEndian.Uint16(raw[i*2:])
	}
	return string(utf16.Decode(units))
}

// readHostBytes reads a MoonBit Bytes (UTF-8, length at ptr-4), which is what
// the non-GC core passes to host import stubs.
func readHostBytes(mem api.Memory, ptr uint32) string {
	if ptr == 0 {
		return ""
	}
	length, ok := mem.ReadUint32Le(ptr - 4)
	if !ok {
		return ""
	}
	raw, ok := mem.Read(ptr, length)
	if !ok {
		return ""
	}
	return string(raw)
}

func (h *host) allocBytes(m api.Module, data []byte) (uint32, error) {
	alloc := m.ExportedFunction("abi_host_alloc_bytes")
	if alloc == nil {
		return 0, newError("core does not export abi_host_alloc_bytes")
	}
	res, err := alloc.Call(context.Background(), uint64(len(data)))
	if err != nil {
		return 0, err
	}
	ptr := uint32(res[0])
	if len(data) > 0 && !m.Memory().Write(ptr, data) {
		return 0, newError("write to wasm memory failed")
	}
	return ptr, nil
}

func (h *host) makeString(m api.Module, text string) (uint32, error) {
	ptr, err := h.allocBytes(m, []byte(text))
	if err != nil {
		return 0, err
	}
	convert := m.ExportedFunction("abi_host_bytes_to_string")
	if convert == nil {
		return 0, newError("core does not export abi_host_bytes_to_string")
	}
	res, err := convert.Call(context.Background(), uint64(ptr))
	if err != nil {
		return 0, err
	}
	return uint32(res[0]), nil
}

func (h *host) callExport(m api.Module, function string, args ...string) (string, error) {
	f := m.ExportedFunction(function)
	if f == nil {
		return "", newError("missing export: %s", function)
	}
	params := make([]uint64, len(args))
	for i, arg := range args {
		ptr, err := h.makeString(m, arg)
		if err != nil {
			return "", err
		}
		params[i] = uint64(ptr)
	}
	results, err := f.Call(context.Background(), params...)
	if err != nil {
		return "", err
	}
	return readString(m.Memory(), uint32(results[0])), nil
}

func (h *host) feedChunks(m api.Module, chunks string) {
	var records []map[string]any
	if err := json.Unmarshal([]byte(chunks), &records); err != nil {
		return
	}
	feed := m.ExportedFunction("abi_llm_stream_feed")
	if feed == nil {
		return
	}
	for _, record := range records {
		if _, ok := record["t"]; !ok {
			continue
		}
		line, err := json.Marshal(record)
		if err != nil {
			continue
		}
		ptr, err := h.makeString(m, string(line))
		if err != nil {
			return
		}
		_, _ = feed.Call(context.Background(), uint64(ptr))
	}
}

func (h *host) pushStatus(m api.Module) error {
	text, err := h.callExport(m, "abi_status", "")
	if err != nil {
		return err
	}
	value, err := unwrapEnvelope(text)
	if err != nil {
		return err
	}
	raw, _ := json.Marshal(value)
	var status StatusInfo
	if err := json.Unmarshal(raw, &status); err != nil {
		return err
	}
	h.inner.statusMu.Lock()
	h.inner.status = &status
	h.inner.statusMu.Unlock()
	return nil
}

func unwrapEnvelope(text string) (any, error) {
	var envelope struct {
		OK    bool            `json:"ok"`
		Data  json.RawMessage `json:"data"`
		Error json.RawMessage `json:"error"`
	}
	if err := json.Unmarshal([]byte(text), &envelope); err != nil {
		return nil, newError("invalid ABI response: %s", err)
	}
	if envelope.OK {
		var value any
		if len(envelope.Data) > 0 {
			if err := json.Unmarshal(envelope.Data, &value); err != nil {
				return nil, err
			}
		}
		return value, nil
	}
	var message string
	if err := json.Unmarshal(envelope.Error, &message); err == nil {
		return nil, &Error{Message: message}
	}
	return nil, &Error{Message: strings.TrimSpace(string(envelope.Error))}
}

// --- Session persistence ---------------------------------------------------

func sessionFile(dataDir, id string) string {
	return filepath.Join(dataDir, "sessions", id+".jsonl")
}

func writeSession(dataDir, id, content string) error {
	if err := os.MkdirAll(filepath.Join(dataDir, "sessions"), 0o755); err != nil {
		return err
	}
	return os.WriteFile(sessionFile(dataDir, id), []byte(content), 0o600)
}

func appendSession(dataDir, id, content string) error {
	if err := os.MkdirAll(filepath.Join(dataDir, "sessions"), 0o755); err != nil {
		return err
	}
	file, err := os.OpenFile(sessionFile(dataDir, id), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer file.Close()
	_, err = file.WriteString(content)
	return err
}

func listSessionIDs(dataDir string) []string {
	entries, err := os.ReadDir(filepath.Join(dataDir, "sessions"))
	if err != nil {
		return []string{}
	}
	ids := make([]string, 0, len(entries))
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasSuffix(name, ".jsonl") {
			ids = append(ids, strings.TrimSuffix(name, ".jsonl"))
		}
	}
	return ids
}
