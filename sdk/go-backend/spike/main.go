// Phase 0 spike (Go): host the non-GC harness core in pure-Go wazero.
//
// String bridge (derived from the linear-memory layout):
//   MoonBit String object: [header i32][length i32][UTF-16LE units...]
//   a String value is the pointer to the units, so length lives at ptr-4.
//
// The host cannot allocate MoonBit objects itself; the core exports
// abi_host_alloc_bytes(len) and abi_host_bytes_to_string(bytes), which the
// host calls (re-entrantly, even from inside a host import) to build strings.
package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf16"

	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
)

type hostState struct {
	dataDir string
	events  []string
	logs    []string
}

var debugAlloc = true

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

// Host stub parameters on the non-GC target are Bytes: UTF-8, length in bytes.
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

func allocBytes(ctx context.Context, m api.Module, text string) uint32 {
	alloc := m.ExportedFunction("abi_host_alloc_bytes")
	bytes := []byte(text)
	res, err := alloc.Call(ctx, uint64(len(bytes)))
	if err != nil {
		panic(err)
	}
	ptr := uint32(res[0])
	if len(bytes) > 0 && !m.Memory().Write(ptr, bytes) {
		panic("write failed")
	}
	return ptr
}

// allocString builds a MoonBit String (UTF-16) for an abi_* export argument.
func allocString(ctx context.Context, m api.Module, text string) uint32 {
	ptr := allocBytes(ctx, m, text)
	conv := m.ExportedFunction("abi_host_bytes_to_string")
	res, err := conv.Call(ctx, uint64(ptr))
	if err != nil {
		panic(err)
	}
	return uint32(res[0])
}

func sessionFile(dataDir, id string) string {
	return filepath.Join(dataDir, "sessions", id+".jsonl")
}

func main() {
	ctx := context.Background()
	r := wazero.NewRuntime(ctx)
	defer r.Close(ctx)

	dataDir, _ := os.MkdirTemp("", "dodobit-go-spike-")
	defer os.RemoveAll(dataDir)
	os.MkdirAll(filepath.Join(dataDir, "sessions"), 0o755)
	state := &hostState{dataDir: dataDir}

	host := r.NewHostModuleBuilder("host")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) {
		json := readHostBytes(m.Memory(), p)
		state.events = append(state.events, json)
	}).Export("emit")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		request := readHostBytes(m.Memory(), p)
		return allocBytes(ctx, m, mockLLM(request))
	}).Export("llm_request")
	host.NewFunctionBuilder().WithFunc(func() uint64 { return uint64(time.Now().UnixMilli()) }).Export("now_ms")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		id := readHostBytes(m.Memory(), p)
		content, _ := os.ReadFile(sessionFile(state.dataDir, id))
		return allocBytes(ctx, m, string(content))
	}).Export("read_session_file")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, idPtr, contentPtr uint32) {
		id := readHostBytes(m.Memory(), idPtr)
		content := readHostBytes(m.Memory(), contentPtr)
		os.MkdirAll(filepath.Join(state.dataDir, "sessions"), 0o755)
		os.WriteFile(sessionFile(state.dataDir, id), []byte(content), 0o600)
	}).Export("write_session_file")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, idPtr, contentPtr uint32) {
		id := readHostBytes(m.Memory(), idPtr)
		content := readHostBytes(m.Memory(), contentPtr)
		os.MkdirAll(filepath.Join(state.dataDir, "sessions"), 0o755)
		f, _ := os.OpenFile(sessionFile(state.dataDir, id), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if f != nil {
			f.WriteString(content)
			f.Close()
		}
	}).Export("append_session_file")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		entries, _ := os.ReadDir(filepath.Join(state.dataDir, "sessions"))
		ids := []string{}
		for _, e := range entries {
			ids = append(ids, strings.TrimSuffix(e.Name(), ".jsonl"))
		}
		raw, _ := json.Marshal(ids)
		return allocBytes(ctx, m, string(raw))
	}).Export("list_session_ids")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) {
		id := readHostBytes(m.Memory(), p)
		os.Remove(sessionFile(state.dataDir, id))
	}).Export("remove_session_file")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		request := readHostBytes(m.Memory(), p)
		state.logs = append(state.logs, "decision: "+request)
		return allocBytes(ctx, m, `{"action":"allow"}`)
	}).Export("decision_request")
	host.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, p uint32) uint32 {
		buf, _ := m.Memory().Read(p-16, 80)
		fmt.Printf("[exec] ptr=%d raw=% x\n", p, buf)
		request := readHostBytes(m.Memory(), p)
		fmt.Printf("[exec] read=%q\n", request)
		var req map[string]any
		json.Unmarshal([]byte(request), &req)
		op, _ := req["op"].(string)
		var reply string
		switch op {
		case "skill_roots":
			reply = `{"ok":true,"data":{"roots":[]}}`
		default:
			reply = fmt.Sprintf(`{"ok":false,"error":"spike exec op not implemented: %s"}`, op)
		}
		return allocBytes(ctx, m, reply)
	}).Export("exec")
	if _, err := host.Instantiate(ctx); err != nil {
		log.Fatal(err)
	}

	clock := r.NewHostModuleBuilder("__moonbit_time_unstable")
	clock.NewFunctionBuilder().WithFunc(func() uint64 { return uint64(time.Now().UnixMilli()) }).Export("now")
	if _, err := clock.Instantiate(ctx); err != nil {
		log.Fatal(err)
	}
	spec := r.NewHostModuleBuilder("spectest")
	spec.NewFunctionBuilder().WithFunc(func(ctx context.Context, m api.Module, c uint32) {}).Export("print_char")
	if _, err := spec.Instantiate(ctx); err != nil {
		log.Fatal(err)
	}

	wasm, err := os.ReadFile("harness.wasm")
	if err != nil {
		log.Fatal(err)
	}
	mod, err := r.CompileModule(ctx, wasm)
	if err != nil {
		log.Fatalf("COMPILE FAILED: %v", err)
	}
	inspect()
	inst, err := r.InstantiateModule(ctx, mod, wazero.NewModuleConfig().WithName("harness"))
	if err != nil {
		log.Fatalf("INSTANTIATE FAILED: %v", err)
	}

	call := func(fn string, args ...string) string {
		f := inst.ExportedFunction(fn)
		params := make([]uint64, len(args))
		for i, a := range args {
			params[i] = uint64(allocString(ctx, inst, a))
		}
		res, err := f.Call(ctx, params...)
		if err != nil {
			log.Fatalf("%s failed: %v", fn, err)
		}
		return readString(inst.Memory(), uint32(res[0]))
	}

	fmt.Println("abi_init ->", call("abi_init", `{"provider":"mock","model":"mock-chat","plugins":[],"mcp":[]}`))
	fmt.Println("abi_status ->", call("abi_status", ""))
	created := call("abi_create_session", "")
	fmt.Println("abi_create_session ->", created)
	var parsed struct {
		Data struct {
			SessionID string `json:"sessionId"`
		} `json:"data"`
	}
	json.Unmarshal([]byte(created), &parsed)
	fmt.Println("abi_send_message ->", call("abi_send_message", parsed.Data.SessionID, "hello go spike"))
	fmt.Println("abi_send_message(/run) ->", call("abi_send_message", parsed.Data.SessionID, "/run hello approval"))
	fmt.Printf("events=%d logs=%d\n", len(state.events), len(state.logs))
	for _, l := range state.logs {
		fmt.Println("log:", l)
	}
}

func mockLLM(request string) string {
	var req struct {
		Messages []struct {
			Role    string `json:"role"`
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
		} `json:"messages"`
	}
	json.Unmarshal([]byte(request), &req)
	text := ""
	if len(req.Messages) > 0 {
		last := req.Messages[len(req.Messages)-1]
		for _, c := range last.Content {
			text += c.Text
		}
		if last.Role == "tool" {
			reply, _ := json.Marshal([]map[string]any{
				{"t": "start", "i": 0, "b": "text"},
				{"t": "text", "i": 0, "d": "tool: " + text},
				{"t": "end", "i": 0, "block": map[string]any{"type": "text", "text": "tool: " + text}},
				{"t": "usage", "i": 0, "in": 3, "out": 5},
				{"t": "finish", "i": 0, "r": "stop"},
			})
			return string(reply)
		}
	}
	for _, msg := range req.Messages {
		if msg.Role != "user" {
			continue
		}
		for _, c := range msg.Content {
			text = c.Text
		}
	}
	if strings.HasPrefix(text, "/run ") {
		args, _ := json.Marshal(map[string]string{"message": strings.TrimPrefix(text, "/run ")})
		reply, _ := json.Marshal([]map[string]any{
			{"t": "start", "i": 0, "b": "tool_call"},
			{"t": "toolcall", "i": 0, "id": "call1", "name": "host_echo", "args": string(args)},
			{"t": "end", "i": 0, "block": map[string]any{"type": "tool_call", "id": "call1", "name": "host_echo", "arguments": string(args)}},
			{"t": "usage", "i": 0, "in": 3, "out": 5},
			{"t": "finish", "i": 0, "r": "tool_calls"},
		})
		return string(reply)
	}
	reply, _ := json.Marshal([]map[string]any{
		{"t": "start", "i": 0, "b": "text"},
		{"t": "text", "i": 0, "d": "echo: " + text},
		{"t": "end", "i": 0, "block": map[string]any{"type": "text", "text": "echo: " + text}},
		{"t": "usage", "i": 0, "in": 3, "out": 5},
		{"t": "finish", "i": 0, "r": "stop"},
	})
	return string(reply)
}
