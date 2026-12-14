//! The wasm host thread.
//!
//! One dedicated thread owns the `wasmtime` store and instance. Facade calls
//! are serialized through `Inner::call_lock` and executed on that thread via a
//! command channel; the blocking host seams (session files, emit, LLM,
//! decisions, exec) run on the same thread, exactly where the wasm agent loop
//! blocks. Event listeners and the decision handler are invoked inline from
//! those seams; they must not call back into the backend.

use std::fs;
use std::io::Write as _;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use serde_json::{json, Value};
use wasmtime::*;

use crate::errors::HarnessError;
use crate::types::*;

use super::exec::ExecSeam;
use super::strings;

pub(crate) const DEFAULT_BOOT_TIMEOUT_MS: u64 = 30_000;

/// The core shipped inside the crate (override with `HarnessOptions::wasm_path`).
pub(crate) const BUNDLED_CORE: &[u8] = include_bytes!("../../vendor/harness.wasm");

pub(crate) type EventSink = Arc<dyn Fn(EmitFrame) + Send + Sync + 'static>;
pub(crate) type DecisionSink = Arc<dyn Fn(DecisionRequest) -> DecisionAnswer + Send + Sync + 'static>;

/// State shared between the facade and the host thread.
pub(crate) struct Inner {
    pub call_lock: Mutex<()>,
    pub command_tx: Mutex<Option<mpsc::Sender<Command>>>,
    pub event_listeners: Mutex<Vec<(u64, EventSink)>>,
    pub decision_handler: Mutex<Option<DecisionSink>>,
    pub status: Mutex<Option<StatusInfo>>,
    pub config: Mutex<HarnessConfig>,
    pub cancelled: AtomicBool,
    pub closed: AtomicBool,
    pub next_listener_id: AtomicU64,
    pub logger: Option<Arc<dyn Fn(&str) + Send + Sync>>,
}

impl Inner {
    pub(crate) fn log(&self, line: &str) {
        if let Some(logger) = &self.logger {
            logger(line);
        }
    }
}

pub(crate) enum Command {
    Call {
        function: String,
        args: Vec<String>,
        reply: mpsc::Sender<Result<Value, HarnessError>>,
    },
    Config {
        patch: Value,
        reply: mpsc::Sender<Result<Value, HarnessError>>,
    },
    References {
        cwd: String,
        query: String,
        reply: mpsc::Sender<Vec<ReferenceCandidate>>,
    },
    Shutdown {
        reply: mpsc::Sender<()>,
    },
}

struct HostContext {
    data_dir: PathBuf,
    config: HarnessConfig,
    current_session_id: String,
    mock_delay_ms: u64,
    max_llm_retries: u32,
    llm_retry_base_ms: u64,
    llm_timeout_ms: u64,
    exec: ExecSeam,
    inner: Arc<Inner>,
}

pub(crate) struct HostThread {
    pub inner: Arc<Inner>,
    pub handle: Option<JoinHandle<()>>,
    pub done: mpsc::Receiver<()>,
}

pub(crate) struct HostOptions {
    pub data_dir: PathBuf,
    pub wasm_path: Option<PathBuf>,
    pub config: HarnessConfig,
    pub mock_delay_ms: u64,
    pub boot_timeout_ms: u64,
    pub max_llm_retries: u32,
    pub llm_retry_base_ms: u64,
    pub llm_timeout_ms: u64,
    pub logger: Option<Arc<dyn Fn(&str) + Send + Sync>>,
}

pub(crate) fn spawn_host(options: HostOptions) -> Result<HostThread, HarnessError> {
    let inner = Arc::new(Inner {
        call_lock: Mutex::new(()),
        command_tx: Mutex::new(None),
        event_listeners: Mutex::new(Vec::new()),
        decision_handler: Mutex::new(None),
        status: Mutex::new(None),
        config: Mutex::new(options.config.clone()),
        cancelled: AtomicBool::new(false),
        closed: AtomicBool::new(false),
        next_listener_id: AtomicU64::new(1),
        logger: options.logger.clone(),
    });
    let (command_tx, command_rx) = mpsc::channel();
    *inner.command_tx.lock().unwrap() = Some(command_tx);
    let (boot_tx, boot_rx) = mpsc::channel::<Result<(), HarnessError>>();
    let (done_tx, done_rx) = mpsc::channel::<()>();

    let thread_inner = inner.clone();
    let boot_timeout_ms = options.boot_timeout_ms;
    let handle = thread::Builder::new()
        .name("dodobit-harness".into())
        .spawn(move || {
            host_main(thread_inner, options, command_rx, boot_tx);
            let _ = done_tx.send(());
        })
        .map_err(HarnessError::from)?;

    match boot_rx.recv_timeout(Duration::from_millis(boot_timeout_ms)) {
        Ok(Ok(())) => Ok(HostThread { inner, handle: Some(handle), done: done_rx }),
        Ok(Err(error)) => {
            let _ = handle.join();
            Err(error)
        }
        Err(_) => Err(HarnessError::new("boot timeout")),
    }
}

fn host_main(
    inner: Arc<Inner>,
    options: HostOptions,
    command_rx: mpsc::Receiver<Command>,
    boot_tx: mpsc::Sender<Result<(), HarnessError>>,
) {
    let engine = Engine::default();
    let boot = (|| -> Result<(Store<HostContext>, Instance), HarnessError> {
        fs::create_dir_all(options.data_dir.join("sessions"))?;
        let bytes = match &options.wasm_path {
            Some(path) => fs::read(path)?,
            None => BUNDLED_CORE.to_vec(),
        };
        let module = Module::new(&engine, &bytes).map_err(HarnessError::from)?;
        let context = HostContext {
            data_dir: options.data_dir.clone(),
            config: options.config.clone(),
            current_session_id: String::new(),
            mock_delay_ms: options.mock_delay_ms,
            max_llm_retries: options.max_llm_retries,
            llm_retry_base_ms: options.llm_retry_base_ms,
            llm_timeout_ms: options.llm_timeout_ms,
            exec: ExecSeam::new(options.data_dir.clone()),
            inner: inner.clone(),
        };
        let mut store = Store::new(&engine, context);
        let mut linker: Linker<HostContext> = Linker::new(&engine);
        define_imports(&mut linker).map_err(HarnessError::from)?;
        let instance = linker
            .instantiate(&mut store, &module)
            .map_err(HarnessError::from)?;
        let init_config = serde_json::to_string(&options.config)?;
        call_export(&mut store, &instance, "abi_init", &[init_config])?;
        push_status(&mut store, &instance, &inner)?;
        Ok((store, instance))
    })();

    let (mut store, instance) = match boot {
        Ok(booted) => {
            inner.log("harness ready");
            let _ = boot_tx.send(Ok(()));
            booted
        }
        Err(error) => {
            let _ = boot_tx.send(Err(error));
            return;
        }
    };

    while let Ok(command) = command_rx.recv() {
        match command {
            Command::Call { function, args, reply } => {
                let is_session_scoped = matches!(
                    function.as_str(),
                    "abi_send_message" | "abi_send_message_parts" | "abi_compact_session"
                );
                if is_session_scoped {
                    if let Some(first) = args.first() {
                        store.data_mut().current_session_id = first.clone();
                    }
                }
                let result = call_export(&mut store, &instance, &function, &args);
                let _ = reply.send(result);
                let _ = push_status(&mut store, &instance, &inner);
            }
            Command::Config { patch, reply } => {
                let merged = merge_config(&store.data().config, &patch);
                store.data_mut().config = merged.clone();
                *inner.config.lock().unwrap() = merged.clone();
                let result = serde_json::to_string(&merged)
                    .map_err(HarnessError::from)
                    .and_then(|text| call_export(&mut store, &instance, "abi_set_llm_config", &[text]));
                let _ = reply.send(result);
                let _ = push_status(&mut store, &instance, &inner);
            }
            Command::References { cwd, query, reply } => {
                let candidates = store
                    .data_mut()
                    .exec
                    .list_references(Path::new(&cwd), &query, 50)
                    .into_iter()
                    .filter_map(|value| serde_json::from_value(value).ok())
                    .collect();
                let _ = reply.send(candidates);
            }
            Command::Shutdown { reply } => {
                store.data_mut().exec.dispose();
                inner.log("harness stopped");
                let _ = reply.send(());
                break;
            }
        }
    }
}

fn merge_config(base: &HarnessConfig, patch: &Value) -> HarnessConfig {
    let mut merged = serde_json::to_value(base).unwrap_or_else(|_| json!({}));
    if let (Some(target), Some(source)) = (merged.as_object_mut(), patch.as_object()) {
        for (key, value) in source {
            target.insert(key.clone(), value.clone());
        }
    }
    serde_json::from_value(merged).unwrap_or_default()
}

fn define_imports(linker: &mut Linker<HostContext>) -> Result<(), wasmtime::Error> {
    linker.func_wrap("host", "emit", |mut caller: Caller<'_, HostContext>, ptr: i32| {
        let json = read_param(&mut caller, ptr);
        if let Ok(frame) = serde_json::from_str::<EmitFrame>(&json) {
            let listeners = caller.data().inner.event_listeners.lock().unwrap().clone();
            for (_, listener) in listeners {
                let frame = frame.clone();
                let _ = catch_unwind(AssertUnwindSafe(|| listener(frame)));
            }
        }
    })?;
    linker.func_wrap(
        "host",
        "llm_request",
        |mut caller: Caller<'_, HostContext>, ptr: i32| -> Result<i32, wasmtime::Error> {
            let request = read_param(&mut caller, ptr);
            let cancelled = caller.data().inner.cancelled.swap(false, Ordering::SeqCst);
            let reply = if cancelled {
                cancelled_chunks()
            } else if caller.data().config.is_openai() {
                let config = caller.data().config.clone();
                let data_dir = caller.data().data_dir.clone();
                let session_id = caller.data().current_session_id.clone();
                let inner = caller.data().inner.clone();
                let max_retries = caller.data().max_llm_retries;
                let retry_base_ms = caller.data().llm_retry_base_ms;
                let timeout_ms = caller.data().llm_timeout_ms;
                super::llm::request(
                    &request,
                    &super::llm::LlmOptions {
                        config: &config,
                        session_id: &session_id,
                        data_dir: &data_dir,
                        cancelled: &inner.cancelled,
                        max_retries,
                        retry_base_ms,
                        timeout_ms,
                    },
                )
            } else {
                let delay = caller.data().mock_delay_ms;
                if delay > 0 {
                    thread::sleep(Duration::from_millis(delay));
                }
                // A cancel that arrived during the pause is honored here.
                if caller.data().inner.cancelled.swap(false, Ordering::SeqCst) {
                    cancelled_chunks()
                } else {
                    mock_llm(&request)
                }
            };
            feed_chunks(&mut caller, &reply)?;
            let bytes = host_alloc_bytes(&mut caller, reply.as_bytes())?;
            Ok(bytes as i32)
        },
    )?;
    linker.func_wrap("host", "now_ms", || -> i64 { now_millis() })?;
    linker.func_wrap(
        "host",
        "read_session_file",
        |mut caller: Caller<'_, HostContext>, ptr: i32| -> Result<i32, wasmtime::Error> {
            let id = read_param(&mut caller, ptr);
            let content = read_session(&caller.data().data_dir, &id);
            Ok(host_alloc_bytes(&mut caller, content.as_bytes())? as i32)
        },
    )?;
    linker.func_wrap(
        "host",
        "write_session_file",
        |mut caller: Caller<'_, HostContext>, id_ptr: i32, content_ptr: i32| {
            let id = read_param(&mut caller, id_ptr);
            let content = read_param(&mut caller, content_ptr);
            let _ = write_session(&caller.data().data_dir, &id, &content);
        },
    )?;
    linker.func_wrap(
        "host",
        "append_session_file",
        |mut caller: Caller<'_, HostContext>, id_ptr: i32, content_ptr: i32| {
            let id = read_param(&mut caller, id_ptr);
            let content = read_param(&mut caller, content_ptr);
            let _ = append_session(&caller.data().data_dir, &id, &content);
        },
    )?;
    linker.func_wrap(
        "host",
        "list_session_ids",
        |mut caller: Caller<'_, HostContext>, _ptr: i32| -> Result<i32, wasmtime::Error> {
            let ids = list_session_ids(&caller.data().data_dir);
            Ok(host_alloc_bytes(&mut caller, ids.as_bytes())? as i32)
        },
    )?;
    linker.func_wrap(
        "host",
        "remove_session_file",
        |mut caller: Caller<'_, HostContext>, ptr: i32| {
            let id = read_param(&mut caller, ptr);
            let _ = fs::remove_file(session_path(&caller.data().data_dir, &id));
        },
    )?;
    linker.func_wrap(
        "host",
        "decision_request",
        |mut caller: Caller<'_, HostContext>, ptr: i32| -> Result<i32, wasmtime::Error> {
            let json = read_param(&mut caller, ptr);
            let answer = match serde_json::from_str::<DecisionRequest>(&json) {
                Ok(request) => {
                    let handler = caller.data().inner.decision_handler.lock().unwrap().clone();
                    match handler {
                        Some(handler) => catch_unwind(AssertUnwindSafe(|| handler(request)))
                            .unwrap_or_else(|_| DecisionAnswer::cancel()),
                        None => DecisionAnswer::cancel(),
                    }
                }
                Err(_) => DecisionAnswer::cancel(),
            };
            let text = serde_json::to_string(answer.value()).unwrap_or_else(|_| "{\"action\":\"cancel\"}".into());
            Ok(host_alloc_bytes(&mut caller, text.as_bytes())? as i32)
        },
    )?;
    linker.func_wrap(
        "host",
        "exec",
        |mut caller: Caller<'_, HostContext>, ptr: i32| -> Result<i32, wasmtime::Error> {
            let request = read_param(&mut caller, ptr);
            let reply = caller.data_mut().exec.exec(&request);
            Ok(host_alloc_bytes(&mut caller, reply.as_bytes())? as i32)
        },
    )?;
    linker.func_wrap(
        "__moonbit_time_unstable",
        "now",
        || -> i64 { now_millis() },
    )?;
    linker.func_wrap("spectest", "print_char", |_c: i32| {})?;
    Ok(())
}

fn export_memory(caller: &mut Caller<'_, HostContext>) -> Memory {
    caller
        .get_export("memory")
        .and_then(|export| export.into_memory())
        .expect("the harness core exports its memory")
}

fn read_param(caller: &mut Caller<'_, HostContext>, ptr: i32) -> String {
    let memory = export_memory(caller);
    strings::read_utf8(&*caller, &memory, ptr as u32)
}

fn host_alloc_bytes(
    caller: &mut Caller<'_, HostContext>,
    bytes: &[u8],
) -> Result<u32, wasmtime::Error> {
    let alloc = caller
        .get_export("abi_host_alloc_bytes")
        .and_then(|export| export.into_func())
        .ok_or_else(|| wasmtime::Error::msg("core does not export abi_host_alloc_bytes"))?;
    let mut results = [Val::I32(0)];
    alloc.call(&mut *caller, &[Val::I32(bytes.len() as i32)], &mut results)?;
    let ptr = results[0].i32().unwrap_or(0) as u32;
    let memory = export_memory(caller);
    strings::write_bytes(&mut *caller, &memory, ptr, bytes)?;
    Ok(ptr)
}

/// Builds a real MoonBit String from host text (for abi_* export arguments).
fn host_make_string(
    caller: &mut Caller<'_, HostContext>,
    text: &str,
) -> Result<u32, wasmtime::Error> {
    let ptr = host_alloc_bytes(caller, text.as_bytes())?;
    let convert = caller
        .get_export("abi_host_bytes_to_string")
        .and_then(|export| export.into_func())
        .ok_or_else(|| wasmtime::Error::msg("core does not export abi_host_bytes_to_string"))?;
    let mut results = [Val::I32(0)];
    convert.call(&mut *caller, &[Val::I32(ptr as i32)], &mut results)?;
    Ok(results[0].i32().unwrap_or(0) as u32)
}

/// Feeds chunk records back into the running instance, the way the stream
/// arrives: `abi_llm_stream_feed` is called re-entrantly from inside the
/// `llm_request` import.
fn feed_chunks(caller: &mut Caller<'_, HostContext>, chunks: &str) -> Result<(), wasmtime::Error> {
    let Ok(serde_json::Value::Array(records)) = serde_json::from_str::<Value>(chunks) else {
        return Ok(());
    };
    let Some(feed) = caller
        .get_export("abi_llm_stream_feed")
        .and_then(|export| export.into_func())
    else {
        return Ok(());
    };
    for record in records {
        if record.get("t").is_none() {
            continue;
        }
        let line = record.to_string();
        let string_ptr = host_make_string(caller, &line)?;
        let mut results = [Val::I32(0)];
        let _ = feed.call(&mut *caller, &[Val::I32(string_ptr as i32)], &mut results);
    }
    Ok(())
}

fn now_millis() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_millis() as i64)
        .unwrap_or(0)
}

// --- Session persistence ---------------------------------------------------

fn session_path(data_dir: &Path, id: &str) -> PathBuf {
    data_dir.join("sessions").join(format!("{id}.jsonl"))
}

fn read_session(data_dir: &Path, id: &str) -> String {
    fs::read_to_string(session_path(data_dir, id)).unwrap_or_default()
}

fn write_session(data_dir: &Path, id: &str, content: &str) -> std::io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let path = session_path(data_dir, id);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(content.as_bytes())
}

fn append_session(data_dir: &Path, id: &str, content: &str) -> std::io::Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    let path = session_path(data_dir, id);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut file = fs::OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(content.as_bytes())
}

fn list_session_ids(data_dir: &Path) -> String {
    let mut ids = Vec::new();
    if let Ok(entries) = fs::read_dir(data_dir.join("sessions")) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if let Some(id) = name.strip_suffix(".jsonl") {
                ids.push(id.to_string());
            }
        }
    }
    serde_json::to_string(&ids).unwrap_or_else(|_| "[]".into())
}

// --- Mock LLM --------------------------------------------------------------

pub(crate) fn cancelled_chunks() -> String {
    json!([{"t": "finish", "i": 0, "r": "error", "message": "cancelled by user", "code": "cancelled"}])
        .to_string()
}

fn text_chunks(reply: &str) -> String {
    json!([
        {"t": "start", "i": 0, "b": "text"},
        {"t": "text", "i": 0, "d": reply},
        {"t": "end", "i": 0, "block": {"type": "text", "text": reply}},
        {"t": "usage", "i": 0, "in": 3, "out": 5},
        {"t": "finish", "i": 0, "r": "stop"},
    ])
    .to_string()
}

fn tool_call_chunks(name: &str, args: &str) -> String {
    json!([
        {"t": "start", "i": 0, "b": "tool_call"},
        {"t": "toolcall", "i": 0, "id": "call1", "name": name, "args": args},
        {"t": "end", "i": 0, "block": {"type": "tool_call", "id": "call1", "name": name, "arguments": args}},
        {"t": "usage", "i": 0, "in": 3, "out": 5},
        {"t": "finish", "i": 0, "r": "tool_calls"},
    ])
    .to_string()
}

fn message_text(message: &Value) -> String {
    message
        .get("content")
        .and_then(Value::as_array)
        .map(|blocks| {
            blocks
                .iter()
                .filter_map(|block| block.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("")
        })
        .unwrap_or_default()
}

pub(crate) fn mock_llm(request_json: &str) -> String {
    let request: Value = serde_json::from_str(request_json).unwrap_or_else(|_| json!({}));
    if request.get("purpose").and_then(Value::as_str) == Some("compaction") {
        return text_chunks("## Primary Request and Intent\n(compaction summary)");
    }
    let messages = request
        .get("messages")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    if let Some(last) = messages.last() {
        if last.get("role").and_then(Value::as_str) == Some("tool") {
            return text_chunks(&format!("tool: {}", message_text(last)));
        }
    }
    let user_text = messages
        .iter()
        .rev()
        .find(|message| message.get("role").and_then(Value::as_str) == Some("user"))
        .map(message_text)
        .unwrap_or_default();
    // Scripted tool calls, in the same precedence order as the TypeScript
    // mock (more specific prefixes first).
    if let Some(rest) = user_text.strip_prefix("/ask ") {
        let args = json!({
            "questions": [{
                "id": "q1",
                "question": rest,
                "options": [{"label": "选项A"}, {"label": "选项B"}],
                "multiSelect": false,
            }],
        });
        return tool_call_chunks("ask_user_question", &args.to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/ptc ") {
        return tool_call_chunks("run_code", &json!({"description": "run ptc program", "code": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/run ") {
        return tool_call_chunks("host_echo", &json!({"message": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/subagent ") {
        return tool_call_chunks("subagent", &json!({"description": "e2e delegation", "prompt": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/skill ") {
        return tool_call_chunks("skill", &json!({"name": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/jobout ") {
        return tool_call_chunks("job_output", &json!({"job_id": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/jobkill ") {
        return tool_call_chunks("job_kill", &json!({"job_id": rest, "reason": "e2e kill"}).to_string());
    }
    if user_text.starts_with("/joblist") {
        return tool_call_chunks("job_list", "{}");
    }
    if let Some(rest) = user_text.strip_prefix("/tool ") {
        let (name, args) = rest.split_once(' ').unwrap_or((rest, "{}"));
        let args = serde_json::from_str::<Value>(args)
            .map(|value| value.to_string())
            .unwrap_or_else(|_| args.to_string());
        return tool_call_chunks(name, &args);
    }
    if let Some(needle) = user_text.strip_prefix("/prompt ") {
        let found = messages.iter().any(|message| {
            message.get("role").and_then(Value::as_str) == Some("system")
                && message_text(message).contains(needle)
        });
        return text_chunks(&format!("prompt: {}", if found { "present" } else { "missing" }));
    }
    if let Some(rest) = user_text.strip_prefix("/shb ") {
        return tool_call_chunks("bash", &json!({"description": "run background job", "run_in_background": true, "command": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/sht ") {
        let (timeout, command) = rest.split_once(' ').unwrap_or(("1000", rest));
        return tool_call_chunks("bash", &json!({"description": "run timed command", "timeoutMs": timeout.parse::<u64>().unwrap_or(1000), "command": command}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/sh ") {
        return tool_call_chunks("bash", &json!({"description": "run e2e command", "command": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/readat ") {
        let mut parts = rest.splitn(3, ' ');
        let path = parts.next().unwrap_or("");
        let offset = parts.next().unwrap_or("0").parse::<u64>().unwrap_or(0);
        let limit = parts.next().and_then(|value| value.parse::<u64>().ok());
        let mut args = json!({"file_path": path, "offset": offset});
        if let Some(limit) = limit {
            args["limit"] = json!(limit);
        }
        return tool_call_chunks("read", &args.to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/read ") {
        return tool_call_chunks("read", &json!({"file_path": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/write ") {
        let (path, content) = rest.split_once(" :: ").unwrap_or((rest, ""));
        return tool_call_chunks("write", &json!({"file_path": path, "content": content}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/editall ") {
        let mut parts = rest.splitn(3, " :: ");
        let path = parts.next().unwrap_or("");
        let old = parts.next().unwrap_or("");
        let new = parts.next().unwrap_or("");
        return tool_call_chunks("edit", &json!({"file_path": path, "old_string": old, "new_string": new, "replace_all": true}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/edit ") {
        let mut parts = rest.splitn(3, " :: ");
        let path = parts.next().unwrap_or("");
        let old = parts.next().unwrap_or("");
        let new = parts.next().unwrap_or("");
        return tool_call_chunks("edit", &json!({"file_path": path, "old_string": old, "new_string": new}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/glob ") {
        return tool_call_chunks("glob", &json!({"pattern": rest}).to_string());
    }
    if let Some(rest) = user_text.strip_prefix("/grep ") {
        return tool_call_chunks("grep", &json!({"pattern": rest}).to_string());
    }
    text_chunks(&format!("echo: {user_text}"))
}

// --- ABI calls -------------------------------------------------------------

fn call_export(
    store: &mut Store<HostContext>,
    instance: &Instance,
    function: &str,
    args: &[String],
) -> Result<Value, HarnessError> {
    let func = instance
        .get_func(&mut *store, function)
        .ok_or_else(|| HarnessError::new(format!("missing export: {function}")))?;
    let mut params = Vec::with_capacity(args.len());
    for arg in args {
        params.push(Val::I32(make_string_store(store, instance, arg)? as i32));
    }
    let mut results = [Val::I32(0)];
    func.call(&mut *store, &params, &mut results)
        .map_err(HarnessError::from)?;
    let ptr = results[0].i32().unwrap_or(0) as u32;
    let text = read_string_store(store, instance, ptr);
    let value: Value = serde_json::from_str(&text)?;
    unwrap_envelope(value)
}

fn make_string_store(
    store: &mut Store<HostContext>,
    instance: &Instance,
    text: &str,
) -> Result<u32, HarnessError> {
    let alloc = instance
        .get_func(&mut *store, "abi_host_alloc_bytes")
        .ok_or_else(|| HarnessError::new("missing export: abi_host_alloc_bytes"))?;
    let mut results = [Val::I32(0)];
    alloc
        .call(&mut *store, &[Val::I32(text.len() as i32)], &mut results)
        .map_err(HarnessError::from)?;
    let ptr = results[0].i32().unwrap_or(0) as u32;
    let memory = instance
        .get_memory(&mut *store, "memory")
        .ok_or_else(|| HarnessError::new("missing export: memory"))?;
    strings::write_bytes(&mut *store, &memory, ptr, text.as_bytes())?;
    let convert = instance
        .get_func(&mut *store, "abi_host_bytes_to_string")
        .ok_or_else(|| HarnessError::new("missing export: abi_host_bytes_to_string"))?;
    convert
        .call(&mut *store, &[Val::I32(ptr as i32)], &mut results)
        .map_err(HarnessError::from)?;
    Ok(results[0].i32().unwrap_or(0) as u32)
}

fn read_string_store(store: &mut Store<HostContext>, instance: &Instance, ptr: u32) -> String {
    match instance.get_memory(&mut *store, "memory") {
        Some(memory) => strings::read_utf16(&*store, &memory, ptr),
        None => String::new(),
    }
}

pub(crate) fn unwrap_envelope(value: Value) -> Result<Value, HarnessError> {
    match value {
        Value::Object(mut map) => {
            if map.get("ok").and_then(Value::as_bool) == Some(true) {
                Ok(map.remove("data").unwrap_or(Value::Null))
            } else {
                Err(HarnessError::from_envelope(map.get("error")))
            }
        }
        other => Err(HarnessError::new(format!(
            "unexpected ABI response: {other}"
        ))),
    }
}

fn push_status(
    store: &mut Store<HostContext>,
    instance: &Instance,
    inner: &Arc<Inner>,
) -> Result<(), HarnessError> {
    let data = call_export(store, instance, "abi_status", &[String::new()])?;
    let status: StatusInfo = serde_json::from_value(data)?;
    *inner.status.lock().unwrap() = Some(status);
    Ok(())
}
