//! OpenAI-compatible streaming LLM dispatch, ported from
//! `sdk/typescript-backend/src/runtime/llm-fetch.ts`.
//!
//! The harness asks the `llm_request` host import for one LoopRequest; this
//! module maps it to a chat-completions request, streams the SSE response, and
//! turns each delta into the `{t, i, ...}` chunk records `abi_llm_stream_feed`
//! consumes. Records are fed live by the caller, so a failure after the first
//! record is never retried (the stream cannot be replayed).

use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use serde_json::{json, Value};

use super::attachments::resolve_request_attachments;
use crate::types::HarnessConfig;

pub(crate) struct LlmOptions<'a> {
    pub config: &'a HarnessConfig,
    pub session_id: &'a str,
    pub data_dir: &'a Path,
    pub cancelled: &'a AtomicBool,
    pub max_retries: u32,
    pub retry_base_ms: u64,
    pub timeout_ms: u64,
}

const RETRYABLE_STATUS: &[u16] = &[408, 409, 429, 500, 502, 503, 504];

/// Returns a JSON array of chunk records, or `{"error": "..."}`.
pub(crate) fn request(request_json: &str, options: &LlmOptions<'_>) -> String {
    let request: Value = serde_json::from_str(request_json).unwrap_or_else(|_| json!({}));
    let body = provider_body(&request, options);
    let base = options
        .config
        .base_url
        .as_deref()
        .unwrap_or("https://api.deepseek.com")
        .trim_end_matches('/')
        .to_string();
    let url = format!("{base}/chat/completions");
    let agent = ureq::AgentBuilder::new()
        .timeout(Duration::from_millis(options.timeout_ms))
        .build();

    let mut attempt: u32 = 0;
    loop {
        if options.cancelled.swap(false, Ordering::SeqCst) {
            return json!([{"t": "finish", "i": 0, "r": "error", "message": "cancelled by user", "code": "cancelled"}]).to_string();
        }
        let mut builder = agent
            .post(&url)
            .set("content-type", "application/json")
            .set(
                "authorization",
                &format!("Bearer {}", options.config.api_key.as_deref().unwrap_or("")),
            );
        if let Some(headers) = &options.config.headers {
            for (name, value) in headers {
                let lower = name.to_lowercase();
                if lower == "accept" || lower == "authorization" || lower == "content-type" {
                    continue;
                }
                let value = value
                    .as_str()
                    .map(|text| text.replace("{session}", options.session_id))
                    .unwrap_or_default();
                builder = builder.set(name, &value);
            }
        }
        match builder.send_string(&body.to_string()) {
            Ok(response) => {
                return match stream_response(response.into_reader(), options) {
                    Ok(records) => serde_json::to_string(&records).unwrap_or_else(|_| "[]".into()),
                    Err(error) => json!({ "error": error }).to_string(),
                };
            }
            Err(ureq::Error::Status(code, response)) => {
                let text = response.into_string().unwrap_or_default();
                let message = format!("HTTP {code}: {}", provider_message(&text));
                if RETRYABLE_STATUS.contains(&code) && attempt < options.max_retries {
                    backoff(options.retry_base_ms, attempt);
                    attempt += 1;
                    continue;
                }
                return json!({ "error": message }).to_string();
            }
            Err(ureq::Error::Transport(transport)) => {
                if attempt < options.max_retries {
                    backoff(options.retry_base_ms, attempt);
                    attempt += 1;
                    continue;
                }
                return json!({ "error": format!("transport error: {transport}") }).to_string();
            }
        }
    }
}

fn backoff(base_ms: u64, attempt: u32) {
    let delay = base_ms.saturating_mul(1u64 << attempt.min(10));
    std::thread::sleep(Duration::from_millis(delay));
}

fn provider_message(body: &str) -> String {
    serde_json::from_str::<Value>(body)
        .ok()
        .and_then(|value| {
            value
                .get("error")
                .and_then(|error| error.get("message"))
                .and_then(Value::as_str)
                .map(str::to_string)
        })
        .unwrap_or_else(|| body.chars().take(300).collect())
}

fn provider_body(request: &Value, options: &LlmOptions<'_>) -> Value {
    // Durable attachment refs gain dataUrl/handleText/offloaded first.
    let resolved_text = resolve_request_attachments(&request.to_string(), options.data_dir);
    let resolved: Value = serde_json::from_str(&resolved_text).unwrap_or_else(|_| request.clone());
    let messages = resolved
        .get("messages")
        .and_then(Value::as_array)
        .map(|messages| map_messages(messages))
        .unwrap_or_default();
    let mut body = json!({
        "model": resolved
            .get("model")
            .and_then(Value::as_str)
            .or(options.config.model.as_deref())
            .unwrap_or("deepseek-chat"),
        "messages": messages,
        "stream": true,
        "stream_options": { "include_usage": true },
    });
    if let Some(tools) = resolved.get("tools") {
        if tools.as_array().map(|tools| !tools.is_empty()).unwrap_or(false) {
            body["tools"] = tools.clone();
        }
    }
    body
}

fn map_messages(messages: &[Value]) -> Vec<Value> {
    let mut out = Vec::new();
    for message in messages {
        let role = message.get("role").and_then(Value::as_str).unwrap_or("user");
        let blocks = message
            .get("content")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        match role {
            "system" => out.push(json!({ "role": "system", "content": join_text(&blocks) })),
            "tool" => out.push(json!({
                "role": "tool",
                "tool_call_id": message
                    .get("toolCallId")
                    .or_else(|| message.get("tool_call_id"))
                    .cloned()
                    .unwrap_or(Value::Null),
                "content": join_text(&blocks),
            })),
            "assistant" => {
                let text = join_text(&blocks);
                let tool_calls: Vec<Value> = blocks
                    .iter()
                    .filter(|block| block.get("type").and_then(Value::as_str) == Some("tool_call"))
                    .map(|block| {
                        json!({
                            "id": block.get("id").cloned().unwrap_or(Value::Null),
                            "type": "function",
                            "function": {
                                "name": block.get("name").cloned().unwrap_or(Value::Null),
                                "arguments": block.get("arguments").cloned().unwrap_or(Value::Null),
                            },
                        })
                    })
                    .collect();
                if tool_calls.is_empty() {
                    out.push(json!({ "role": "assistant", "content": text }));
                } else {
                    out.push(json!({
                        "role": "assistant",
                        "content": if text.is_empty() { Value::Null } else { json!(text) },
                        "tool_calls": tool_calls,
                    }));
                }
            }
            _ => {
                let mut text = String::new();
                let mut parts: Vec<Value> = Vec::new();
                for block in &blocks {
                    match block.get("type").and_then(Value::as_str) {
                        Some("text") => text.push_str(
                            block.get("text").and_then(Value::as_str).unwrap_or(""),
                        ),
                        Some("image") => match block.get("dataUrl").and_then(Value::as_str) {
                            Some(data_url) => parts.push(json!({
                                "type": "image_url",
                                "image_url": { "url": data_url },
                            })),
                            None => text.push_str("[image unavailable]"),
                        },
                        Some("file") => {
                            if let Some(handle) = block.get("handleText").and_then(Value::as_str) {
                                text.push_str(handle);
                            }
                        }
                        _ => {}
                    }
                }
                if parts.is_empty() {
                    out.push(json!({ "role": "user", "content": text }));
                } else {
                    if !text.is_empty() {
                        parts.insert(0, json!({ "type": "text", "text": text }));
                    }
                    out.push(json!({ "role": "user", "content": parts }));
                }
            }
        }
    }
    out
}

fn join_text(blocks: &[Value]) -> String {
    blocks
        .iter()
        .filter_map(|block| block.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("")
}

fn stream_response(
    reader: impl std::io::Read,
    options: &LlmOptions<'_>,
) -> Result<Vec<Value>, String> {
    let mut records: Vec<Value> = Vec::new();
    let mut next_index: i64 = 0;
    let mut text_index: Option<i64> = None;
    let mut reasoning_index: Option<i64> = None;
    let mut tool_blocks: HashMap<i64, (i64, String, String, String)> = HashMap::new();
    let mut finish_reason = "stop".to_string();
    let mut usage: Option<Value> = None;

    for line in BufReader::new(reader).lines() {
        let line = line.map_err(|error| error.to_string())?;
        if options.cancelled.swap(false, Ordering::SeqCst) {
            return Err("cancelled by user".to_string());
        }
        let Some(data) = line.strip_prefix("data:") else { continue };
        let data = data.trim();
        if data.is_empty() || data == "[DONE]" {
            continue;
        }
        let Ok(chunk) = serde_json::from_str::<Value>(data) else { continue };
        if let Some(usage_chunk) = chunk.get("usage").filter(|usage| !usage.is_null()) {
            usage = Some(json!({
                "t": "usage",
                "i": 0,
                "in": usage_chunk.get("prompt_tokens").and_then(Value::as_u64).unwrap_or(0),
                "out": usage_chunk.get("completion_tokens").and_then(Value::as_u64).unwrap_or(0),
                "total": usage_chunk.get("total_tokens").and_then(Value::as_u64).unwrap_or(0),
            }));
        }
        let Some(choice) = chunk.get("choices").and_then(|choices| choices.get(0)) else {
            continue;
        };
        if let Some(reason) = choice.get("finish_reason").and_then(Value::as_str) {
            finish_reason = match reason {
                "tool_calls" => "tool_calls",
                "length" => "max_tokens",
                _ => "stop",
            }
            .to_string();
        }
        let Some(delta) = choice.get("delta") else { continue };
        if let Some(reasoning) = delta
            .get("reasoning_content")
            .or_else(|| delta.get("reasoning"))
            .and_then(Value::as_str)
        {
            let index = *reasoning_index.get_or_insert_with(|| {
                let index = next_index;
                next_index += 1;
                records.push(json!({ "t": "start", "i": index, "b": "reasoning" }));
                index
            });
            records.push(json!({ "t": "reasoning", "i": index, "d": reasoning }));
        }
        if let Some(text) = delta.get("content").and_then(Value::as_str) {
            let index = *text_index.get_or_insert_with(|| {
                let index = next_index;
                next_index += 1;
                records.push(json!({ "t": "start", "i": index, "b": "text" }));
                index
            });
            records.push(json!({ "t": "text", "i": index, "d": text }));
        }
        if let Some(tool_calls) = delta.get("tool_calls").and_then(Value::as_array) {
            for tool_call in tool_calls {
                let provider_index = tool_call.get("index").and_then(Value::as_i64).unwrap_or(0);
                let entry = tool_blocks.entry(provider_index).or_insert_with(|| {
                    let index = next_index;
                    next_index += 1;
                    records.push(json!({ "t": "start", "i": index, "b": "tool_call" }));
                    (index, String::new(), String::new(), String::new())
                });
                if let Some(id) = tool_call.get("id").and_then(Value::as_str) {
                    entry.1.push_str(id);
                }
                if let Some(function) = tool_call.get("function") {
                    if let Some(name) = function.get("name").and_then(Value::as_str) {
                        entry.2.push_str(name);
                    }
                    if let Some(arguments) = function.get("arguments").and_then(Value::as_str) {
                        entry.3.push_str(arguments);
                    }
                }
                records.push(json!({
                    "t": "toolcall",
                    "i": entry.0,
                    "id": entry.1,
                    "name": entry.2,
                    "args": entry.3,
                }));
            }
        }
    }

    let mut ordered: Vec<(i64, String, String, String)> =
        tool_blocks.into_values().collect();
    ordered.sort_by_key(|(index, ..)| *index);
    for (index, id, name, arguments) in ordered {
        records.push(json!({
            "t": "end",
            "i": index,
            "block": { "type": "tool_call", "id": id, "name": name, "arguments": arguments },
        }));
    }
    if let Some(usage) = usage {
        records.push(usage);
    }
    records.push(json!({ "t": "finish", "i": 0, "r": finish_reason }));
    Ok(records)
}
