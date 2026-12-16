package harness

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"time"
)

// OpenAI-compatible streaming dispatch, ported from the TypeScript backend.
// The caller feeds the returned chunk records back into the running instance,
// so a failure after the first record is never retried.

type llmOptions struct {
	config     Config
	sessionID  string
	dataDir    string
	cancelled  *atomic.Bool
	maxRetries int
	retryBase  time.Duration
	timeout    time.Duration
}

var retryableStatus = map[int]bool{408: true, 409: true, 429: true, 500: true, 502: true, 503: true, 504: true}

func errorJSON(message string) string {
	raw, _ := json.Marshal(map[string]any{"error": message})
	return string(raw)
}

func backoff(base time.Duration, attempt int) {
	delay := base << uint(attempt)
	if delay > 30*time.Second {
		delay = 30 * time.Second
	}
	time.Sleep(delay)
}

func llmRequest(requestJSON string, options llmOptions) string {
	var request map[string]any
	_ = json.Unmarshal([]byte(requestJSON), &request)
	body := providerBody(request, options)

	base := "https://api.deepseek.com"
	if value, ok := options.config["baseUrl"].(string); ok && value != "" {
		base = strings.TrimRight(value, "/")
	}
	url := base + "/chat/completions"
	client := &http.Client{Timeout: options.timeout}
	attempt := 0
	for {
		if options.cancelled.Swap(false) {
			return cancelledChunks()
		}
		payload, _ := json.Marshal(body)
		req, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(payload))
		if err != nil {
			return errorJSON(err.Error())
		}
		req.Header.Set("content-type", "application/json")
		apiKey, _ := options.config["apiKey"].(string)
		req.Header.Set("authorization", "Bearer "+apiKey)
		for name, value := range headerMap(options.config["headers"]) {
			lower := strings.ToLower(name)
			if lower == "accept" || lower == "authorization" || lower == "content-type" {
				continue
			}
			req.Header.Set(name, strings.ReplaceAll(value, "{session}", options.sessionID))
		}

		response, err := client.Do(req)
		if err != nil {
			if attempt < options.maxRetries {
				backoff(options.retryBase, attempt)
				attempt++
				continue
			}
			return errorJSON("transport error: " + err.Error())
		}
		if response.StatusCode >= 400 {
			raw, _ := io.ReadAll(io.LimitReader(response.Body, 1<<20))
			response.Body.Close()
			message := fmt.Sprintf("HTTP %d: %s", response.StatusCode, providerMessage(string(raw)))
			if retryableStatus[response.StatusCode] && attempt < options.maxRetries {
				backoff(options.retryBase, attempt)
				attempt++
				continue
			}
			return errorJSON(message)
		}
		records, err := streamResponse(response.Body, options)
		response.Body.Close()
		if err != nil {
			return errorJSON(err.Error())
		}
		raw, _ := json.Marshal(records)
		return string(raw)
	}
}

func headerMap(value any) map[string]string {
	out := map[string]string{}
	switch headers := value.(type) {
	case map[string]any:
		for name, raw := range headers {
			if text, ok := raw.(string); ok {
				out[name] = text
			}
		}
	case map[string]string:
		for name, text := range headers {
			out[name] = text
		}
	case Config:
		for name, raw := range headers {
			if text, ok := raw.(string); ok {
				out[name] = text
			}
		}
	}
	return out
}

func providerMessage(body string) string {
	var parsed struct {
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(body), &parsed); err == nil && parsed.Error.Message != "" {
		return parsed.Error.Message
	}
	if len(body) > 300 {
		body = body[:300]
	}
	return body
}

func providerBody(request map[string]any, options llmOptions) map[string]any {
	resolvedText := resolveRequestAttachments(mustJSON(request), options.dataDir)
	resolved := map[string]any{}
	_ = json.Unmarshal([]byte(resolvedText), &resolved)

	body := map[string]any{
		"model":          firstNonEmpty(request["model"], options.config["model"], "deepseek-chat"),
		"messages":       mapMessages(asArray(resolved["messages"])),
		"stream":         true,
		"stream_options": map[string]any{"include_usage": true},
	}
	if tools := asArray(resolved["tools"]); len(tools) > 0 {
		body["tools"] = tools
	}
	return body
}

func mapMessages(messages []any) []any {
	out := []any{}
	for _, entry := range messages {
		message, ok := entry.(map[string]any)
		if !ok {
			continue
		}
		role, _ := message["role"].(string)
		blocks := asArray(message["content"])
		switch role {
		case "system":
			out = append(out, map[string]any{"role": "system", "content": joinText(blocks)})
		case "tool":
			toolCallID := message["toolCallId"]
			if toolCallID == nil {
				toolCallID = message["tool_call_id"]
			}
			out = append(out, map[string]any{
				"role": "tool", "tool_call_id": toolCallID, "content": joinText(blocks),
			})
		case "assistant":
			text := joinText(blocks)
			toolCalls := []any{}
			for _, blockEntry := range blocks {
				block, ok := blockEntry.(map[string]any)
				if !ok || block["type"] != "tool_call" {
					continue
				}
				toolCalls = append(toolCalls, map[string]any{
					"id": block["id"], "type": "function",
					"function": map[string]any{"name": block["name"], "arguments": block["arguments"]},
				})
			}
			if len(toolCalls) == 0 {
				out = append(out, map[string]any{"role": "assistant", "content": text})
			} else {
				var content any = text
				if text == "" {
					content = nil
				}
				out = append(out, map[string]any{"role": "assistant", "content": content, "tool_calls": toolCalls})
			}
		default:
			text := ""
			parts := []any{}
			for _, blockEntry := range blocks {
				block, ok := blockEntry.(map[string]any)
				if !ok {
					continue
				}
				switch block["type"] {
				case "text":
					text += asString(block["text"])
				case "image":
					if dataURL, ok := block["dataUrl"].(string); ok && dataURL != "" {
						parts = append(parts, map[string]any{
							"type": "image_url", "image_url": map[string]any{"url": dataURL},
						})
					} else {
						text += "[image unavailable]"
					}
				case "file":
					text += asString(block["handleText"])
				}
			}
			if len(parts) == 0 {
				out = append(out, map[string]any{"role": "user", "content": text})
			} else {
				if text != "" {
					parts = append([]any{map[string]any{"type": "text", "text": text}}, parts...)
				}
				out = append(out, map[string]any{"role": "user", "content": parts})
			}
		}
	}
	return out
}

func streamResponse(reader io.Reader, options llmOptions) ([]map[string]any, error) {
	records := []map[string]any{}
	nextIndex := 0
	textIndex, reasoningIndex := -1, -1
	type toolBlock struct {
		index     int
		id        string
		name      string
		arguments string
	}
	toolBlocks := map[int]*toolBlock{}
	finishReason := "stop"
	var usage map[string]any

	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)
	for scanner.Scan() {
		if options.cancelled.Swap(false) {
			return nil, fmt.Errorf("cancelled by user")
		}
		line := scanner.Text()
		data, ok := strings.CutPrefix(line, "data:")
		if !ok {
			continue
		}
		data = strings.TrimSpace(data)
		if data == "" || data == "[DONE]" {
			continue
		}
		var chunk map[string]any
		if err := json.Unmarshal([]byte(data), &chunk); err != nil {
			continue
		}
		if rawUsage, ok := chunk["usage"].(map[string]any); ok && rawUsage != nil {
			usage = map[string]any{
				"t": "usage", "i": 0,
				"in": numberOrZero(rawUsage["prompt_tokens"]),
				"out": numberOrZero(rawUsage["completion_tokens"]),
				"total": numberOrZero(rawUsage["total_tokens"]),
			}
		}
		choices := asArray(chunk["choices"])
		if len(choices) == 0 {
			continue
		}
		choice, _ := choices[0].(map[string]any)
		if reason, ok := choice["finish_reason"].(string); ok && reason != "" {
			switch reason {
			case "tool_calls":
				finishReason = "tool_calls"
			case "length":
				finishReason = "max_tokens"
			default:
				finishReason = "stop"
			}
		}
		delta, _ := choice["delta"].(map[string]any)
		if delta == nil {
			continue
		}
		if reasoning, ok := firstString(delta["reasoning_content"], delta["reasoning"]); ok {
			if reasoningIndex < 0 {
				reasoningIndex = nextIndex
				nextIndex++
				records = append(records, map[string]any{"t": "start", "i": reasoningIndex, "b": "reasoning"})
			}
			records = append(records, map[string]any{"t": "reasoning", "i": reasoningIndex, "d": reasoning})
		}
		if text, ok := delta["content"].(string); ok {
			if textIndex < 0 {
				textIndex = nextIndex
				nextIndex++
				records = append(records, map[string]any{"t": "start", "i": textIndex, "b": "text"})
			}
			records = append(records, map[string]any{"t": "text", "i": textIndex, "d": text})
		}
		for _, callEntry := range asArray(delta["tool_calls"]) {
			call, ok := callEntry.(map[string]any)
			if !ok {
				continue
			}
			providerIndex := int(numberOrZero(call["index"]))
			block := toolBlocks[providerIndex]
			if block == nil {
				block = &toolBlock{index: nextIndex}
				nextIndex++
				toolBlocks[providerIndex] = block
				records = append(records, map[string]any{"t": "start", "i": block.index, "b": "tool_call"})
			}
			if id, ok := call["id"].(string); ok {
				block.id += id
			}
			if function, ok := call["function"].(map[string]any); ok {
				block.name += asString(function["name"])
				block.arguments += asString(function["arguments"])
			}
			records = append(records, map[string]any{
				"t": "toolcall", "i": block.index, "id": block.id,
				"name": block.name, "args": block.arguments,
			})
		}
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	indexes := make([]int, 0, len(toolBlocks))
	for index := range toolBlocks {
		indexes = append(indexes, index)
	}
	sortInts(indexes)
	for _, index := range indexes {
		block := toolBlocks[index]
		records = append(records, map[string]any{
			"t": "end", "i": block.index,
			"block": map[string]any{
				"type": "tool_call", "id": block.id,
				"name": block.name, "arguments": block.arguments,
			},
		})
	}
	if usage != nil {
		records = append(records, usage)
	}
	records = append(records, map[string]any{"t": "finish", "i": 0, "r": finishReason})
	return records, nil
}

func sortInts(values []int) {
	for i := 1; i < len(values); i++ {
		for j := i; j > 0 && values[j] < values[j-1]; j-- {
			values[j], values[j-1] = values[j-1], values[j]
		}
	}
}

func mustJSON(value any) string {
	raw, err := json.Marshal(value)
	if err != nil {
		return "{}"
	}
	return string(raw)
}

func asArray(value any) []any {
	array, _ := value.([]any)
	return array
}

func asString(value any) string {
	text, _ := value.(string)
	return text
}

func joinText(blocks []any) string {
	parts := []string{}
	for _, entry := range blocks {
		if block, ok := entry.(map[string]any); ok {
			if text, ok := block["text"].(string); ok {
				parts = append(parts, text)
			}
		}
	}
	return strings.Join(parts, "")
}

func firstString(values ...any) (string, bool) {
	for _, value := range values {
		if text, ok := value.(string); ok && text != "" {
			return text, true
		}
	}
	return "", false
}

func firstNonEmpty(values ...any) any {
	for _, value := range values {
		if text, ok := value.(string); ok && text != "" {
			return text
		}
	}
	return nil
}

func numberOrZero(value any) float64 {
	number, _ := value.(float64)
	return number
}
