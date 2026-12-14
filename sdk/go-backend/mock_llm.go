package harness

import (
	"encoding/json"
	"strings"
)

// The mock LLM: deterministic chunk records keyed on slash commands in the
// latest user message, ported from the TypeScript backend.

func textChunks(reply string) string {
	records := []map[string]any{
		{"t": "start", "i": 0, "b": "text"},
		{"t": "text", "i": 0, "d": reply},
		{"t": "end", "i": 0, "block": map[string]any{"type": "text", "text": reply}},
		{"t": "usage", "i": 0, "in": 3, "out": 5},
		{"t": "finish", "i": 0, "r": "stop"},
	}
	raw, _ := json.Marshal(records)
	return string(raw)
}

func replyChunks(reasoning, reply string) string {
	records := []map[string]any{
		{"t": "start", "i": 0, "b": "reasoning"},
		{"t": "reasoning", "i": 0, "d": reasoning},
		{"t": "end", "i": 0, "block": map[string]any{"type": "reasoning", "text": reasoning}},
		{"t": "start", "i": 1, "b": "text"},
		{"t": "text", "i": 1, "d": reply},
		{"t": "end", "i": 1, "block": map[string]any{"type": "text", "text": reply}},
		{"t": "usage", "i": 1, "in": 3, "out": 5},
		{"t": "finish", "i": 1, "r": "stop"},
	}
	raw, _ := json.Marshal(records)
	return string(raw)
}

func toolCallChunks(name, args string) string {
	records := []map[string]any{
		{"t": "start", "i": 0, "b": "tool_call"},
		{"t": "toolcall", "i": 0, "id": "call1", "name": name, "args": args},
		{"t": "end", "i": 0, "block": map[string]any{"type": "tool_call", "id": "call1", "name": name, "arguments": args}},
		{"t": "usage", "i": 0, "in": 3, "out": 5},
		{"t": "finish", "i": 0, "r": "tool_calls"},
	}
	raw, _ := json.Marshal(records)
	return string(raw)
}

func cancelledChunks() string {
	raw, _ := json.Marshal([]map[string]any{
		{"t": "finish", "i": 0, "r": "error", "message": "cancelled by user", "code": "cancelled"},
	})
	return string(raw)
}

func messageText(message map[string]any) string {
	blocks, _ := message["content"].([]any)
	var text strings.Builder
	for _, block := range blocks {
		if fields, ok := block.(map[string]any); ok {
			if value, ok := fields["text"].(string); ok {
				text.WriteString(value)
			}
		}
	}
	return text.String()
}

func mockLLM(requestJSON string) string {
	var request map[string]any
	_ = json.Unmarshal([]byte(requestJSON), &request)

	if request["purpose"] == "compaction" {
		return textChunks("## Primary Request and Intent\n(compaction summary)")
	}
	messages, _ := request["messages"].([]any)
	if len(messages) > 0 {
		if last, ok := messages[len(messages)-1].(map[string]any); ok && last["role"] == "tool" {
			return replyChunks("工具结果已返回，整理输出。", "tool: "+messageText(last))
		}
	}
	userText := ""
	for i := len(messages) - 1; i >= 0; i-- {
		if message, ok := messages[i].(map[string]any); ok && message["role"] == "user" {
			userText = messageText(message)
			break
		}
	}

	switch {
	case strings.HasPrefix(userText, "/ask "):
		args, _ := json.Marshal(map[string]any{"questions": []map[string]any{{
			"id": "q1", "question": strings.TrimPrefix(userText, "/ask "),
			"options": []map[string]any{{"label": "选项A"}, {"label": "选项B"}}, "multiSelect": false,
		}}})
		return toolCallChunks("ask_user_question", string(args))
	case strings.HasPrefix(userText, "/ptc "):
		args, _ := json.Marshal(map[string]any{"description": "run ptc program", "code": strings.TrimPrefix(userText, "/ptc ")})
		return toolCallChunks("run_code", string(args))
	case strings.HasPrefix(userText, "/run "):
		args, _ := json.Marshal(map[string]any{"message": strings.TrimPrefix(userText, "/run ")})
		return toolCallChunks("host_echo", string(args))
	case strings.HasPrefix(userText, "/subagent "):
		args, _ := json.Marshal(map[string]any{"description": "e2e delegation", "prompt": strings.TrimPrefix(userText, "/subagent ")})
		return toolCallChunks("subagent", string(args))
	case strings.HasPrefix(userText, "/skill "):
		args, _ := json.Marshal(map[string]any{"name": strings.TrimPrefix(userText, "/skill ")})
		return toolCallChunks("skill", string(args))
	case strings.HasPrefix(userText, "/jobout "):
		args, _ := json.Marshal(map[string]any{"job_id": strings.TrimPrefix(userText, "/jobout ")})
		return toolCallChunks("job_output", string(args))
	case strings.HasPrefix(userText, "/jobkill "):
		args, _ := json.Marshal(map[string]any{"job_id": strings.TrimPrefix(userText, "/jobkill "), "reason": "e2e kill"})
		return toolCallChunks("job_kill", string(args))
	case strings.HasPrefix(userText, "/joblist"):
		return toolCallChunks("job_list", "{}")
	case strings.HasPrefix(userText, "/tool "):
		rest := strings.TrimPrefix(userText, "/tool ")
		name, args, _ := strings.Cut(rest, " ")
		if args == "" {
			args = "{}"
		}
		var parsed any
		if err := json.Unmarshal([]byte(args), &parsed); err != nil {
			parsed = args
		}
		raw, _ := json.Marshal(parsed)
		return toolCallChunks(name, string(raw))
	case strings.HasPrefix(userText, "/prompt "):
		needle := strings.TrimPrefix(userText, "/prompt ")
		found := false
		for _, entry := range messages {
			if message, ok := entry.(map[string]any); ok && message["role"] == "system" && strings.Contains(messageText(message), needle) {
				found = true
				break
			}
		}
		if found {
			return textChunks("prompt: present")
		}
		return textChunks("prompt: missing")
	case strings.HasPrefix(userText, "/shb "):
		args, _ := json.Marshal(map[string]any{"description": "run background job", "run_in_background": true, "command": strings.TrimPrefix(userText, "/shb ")})
		return toolCallChunks("bash", string(args))
	case strings.HasPrefix(userText, "/sht "):
		rest := strings.TrimPrefix(userText, "/sht ")
		timeout, command, _ := strings.Cut(rest, " ")
		args, _ := json.Marshal(map[string]any{"description": "run timed command", "timeoutMs": atoiOr(timeout, 1000), "command": command})
		return toolCallChunks("bash", string(args))
	case strings.HasPrefix(userText, "/sh "):
		args, _ := json.Marshal(map[string]any{"description": "run e2e command", "command": strings.TrimPrefix(userText, "/sh ")})
		return toolCallChunks("bash", string(args))
	case strings.HasPrefix(userText, "/readat "):
		rest := strings.TrimPrefix(userText, "/readat ")
		fields := strings.SplitN(rest, " ", 3)
		args := map[string]any{"file_path": fields[0]}
		if len(fields) > 1 {
			args["offset"] = atoiOr(fields[1], 0)
		}
		if len(fields) > 2 {
			args["limit"] = atoiOr(fields[2], 0)
		}
		raw, _ := json.Marshal(args)
		return toolCallChunks("read", string(raw))
	case strings.HasPrefix(userText, "/read "):
		args, _ := json.Marshal(map[string]any{"file_path": strings.TrimPrefix(userText, "/read ")})
		return toolCallChunks("read", string(args))
	case strings.HasPrefix(userText, "/write "):
		path, content, _ := strings.Cut(strings.TrimPrefix(userText, "/write "), " :: ")
		args, _ := json.Marshal(map[string]any{"file_path": path, "content": content})
		return toolCallChunks("write", string(args))
	case strings.HasPrefix(userText, "/editall "):
		return editChunks(strings.TrimPrefix(userText, "/editall "), true)
	case strings.HasPrefix(userText, "/edit "):
		return editChunks(strings.TrimPrefix(userText, "/edit "), false)
	case strings.HasPrefix(userText, "/glob "):
		args, _ := json.Marshal(map[string]any{"pattern": strings.TrimPrefix(userText, "/glob ")})
		return toolCallChunks("glob", string(args))
	case strings.HasPrefix(userText, "/grep "):
		args, _ := json.Marshal(map[string]any{"pattern": strings.TrimPrefix(userText, "/grep ")})
		return toolCallChunks("grep", string(args))
	}
	return textChunks("echo: " + userText)
}

func editChunks(rest string, replaceAll bool) string {
	fields := strings.SplitN(rest, " :: ", 3)
	args := map[string]any{"file_path": fields[0]}
	if len(fields) > 1 {
		args["old_string"] = fields[1]
	}
	if len(fields) > 2 {
		args["new_string"] = fields[2]
	}
	if replaceAll {
		args["replace_all"] = true
	}
	raw, _ := json.Marshal(args)
	return toolCallChunks("edit", string(raw))
}

func atoiOr(text string, fallback int) int {
	var value int
	if err := json.Unmarshal([]byte(strings.TrimSpace(text)), &value); err != nil {
		return fallback
	}
	return value
}
