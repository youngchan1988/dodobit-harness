// Phase 0 spike (Rust): prove that wasmtime can host the pinned harness core.
//
// The core is a wasm-gc module built with `-use-js-builtin-string`: MoonBit
// `String` is an externref, the `_` module imports one externref global per
// embedded literal, and `wasm:js-string` provides the string operations. This
// program implements all of those imports (host strings live as ExternRef host
// values), plus the `host` seams backed by the local filesystem, and drives a
// boot + echo turn + approval decision.

use std::collections::HashSet;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use wasmtime::*;

struct HostState {
    data_dir: PathBuf,
    events: Vec<String>,
    logs: Vec<String>,
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn array_units<C>(
    store: &mut C,
    array: Rooted<ArrayRef>,
    start: u32,
    len: u32,
) -> Result<Vec<u16>>
where
    C: AsContextMut<Data = HostState>,
{
    let mut units = Vec::with_capacity(len as usize);
    for i in 0..len {
        match array.get(&mut *store, start + i)? {
            Val::I32(unit) => units.push(unit as u16),
            other => return Err(Error::msg(format!("char array element {other:?}"))),
        }
    }
    Ok(units)
}

fn anyref_to_string<C>(store: &mut C, anyref: Rooted<AnyRef>) -> Result<Option<String>>
where
    C: AsContextMut<Data = HostState>,
{
    let Some(array) = anyref.as_array(&mut *store)? else {
        return Ok(None);
    };
    let len = array.len(&mut *store)?;
    Ok(Some(String::from_utf16_lossy(&array_units(store, array, 0, len)?)))
}

// A MoonBit String is either a host string (created by a seam or a `_` global)
// or a wasm-side GC array; both must be readable.
fn extern_to_string<C>(store: &mut C, value: Rooted<ExternRef>) -> Result<Option<String>>
where
    C: AsContextMut<Data = HostState>,
{
    if let Some(text) = value.data(&*store)?.and_then(|data| data.downcast_ref::<String>()) {
        return Ok(Some(text.clone()));
    }
    let anyref = AnyRef::convert_extern(&mut *store, value)?;
    anyref_to_string(store, anyref)
}

fn read_host_string(caller: &mut Caller<'_, HostState>, val: Val) -> Result<String> {
    match val {
        Val::ExternRef(Some(r)) => {
            if let Some(text) = r.data(&*caller)?.and_then(|d| d.downcast_ref::<String>()) {
                return Ok(text.clone());
            }
            let anyref = AnyRef::convert_extern(&mut *caller, r)?;
            Ok(anyref_to_string(caller, anyref)?.unwrap_or_default())
        }
        Val::AnyRef(Some(r)) => Ok(anyref_to_string(caller, r)?.unwrap_or_default()),
        other => {
            eprintln!("[read_host_string] non-ref value: {other:?}");
            Ok(String::new())
        }
    }
}

fn make_host_string(caller: &mut Caller<'_, HostState>, text: String) -> Result<Val> {
    Ok(Val::ExternRef(Some(ExternRef::new(&mut *caller, text)?)))
}

fn session_path(data_dir: &Path, id: &str) -> PathBuf {
    data_dir.join("sessions").join(format!("{id}.jsonl"))
}

fn read_session(data_dir: &Path, id: &str) -> String {
    fs::read_to_string(session_path(data_dir, id)).unwrap_or_default()
}

fn write_session(data_dir: &Path, id: &str, content: &str) -> Result<()> {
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
    file.write_all(content.as_bytes())?;
    Ok(())
}

fn append_session(data_dir: &Path, id: &str, content: &str) -> Result<()> {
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
    file.write_all(content.as_bytes())?;
    Ok(())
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

fn text_chunks(reply: &str) -> String {
    serde_json::json!([
        {"t": "start", "i": 0, "b": "text"},
        {"t": "text", "i": 0, "d": reply},
        {"t": "end", "i": 0, "block": {"type": "text", "text": reply}},
        {"t": "usage", "i": 0, "in": 3, "out": 5},
        {"t": "finish", "i": 0, "r": "stop"},
    ])
    .to_string()
}

fn tool_call_chunks(name: &str, args: &str) -> String {
    serde_json::json!([
        {"t": "start", "i": 0, "b": "tool_call"},
        {"t": "toolcall", "i": 0, "id": "call1", "name": name, "args": args},
        {"t": "end", "i": 0, "block": {"type": "tool_call", "id": "call1", "name": name, "arguments": args}},
        {"t": "usage", "i": 0, "in": 3, "out": 5},
        {"t": "finish", "i": 0, "r": "tool_calls"},
    ])
    .to_string()
}

fn message_text(message: &serde_json::Value) -> String {
    message
        .get("content")
        .and_then(|c| c.as_array())
        .map(|blocks| {
            blocks
                .iter()
                .filter_map(|b| b.get("text").and_then(|t| t.as_str()))
                .collect::<Vec<_>>()
                .join("")
        })
        .unwrap_or_default()
}

fn mock_llm(request_json: &str) -> String {
    let request: serde_json::Value = serde_json::from_str(request_json).unwrap_or_default();
    if request.get("purpose").and_then(|p| p.as_str()) == Some("compaction") {
        return text_chunks("## Summary\n(spike compaction)");
    }
    let messages = request
        .get("messages")
        .and_then(|m| m.as_array())
        .cloned()
        .unwrap_or_default();
    if let Some(last) = messages.last() {
        if last.get("role").and_then(|r| r.as_str()) == Some("tool") {
            return text_chunks(&format!("tool: {}", message_text(last)));
        }
    }
    let user_text = messages
        .iter()
        .rev()
        .find(|m| m.get("role").and_then(|r| r.as_str()) == Some("user"))
        .map(message_text)
        .unwrap_or_default();
    if let Some(rest) = user_text.strip_prefix("/run ") {
        return tool_call_chunks(
            "host_echo",
            &serde_json::json!({"message": rest}).to_string(),
        );
    }
    text_chunks(&format!("echo: {user_text}"))
}

fn exec_seam(request_json: &str) -> String {
    let request: serde_json::Value = serde_json::from_str(request_json).unwrap_or_default();
    let op = request.get("op").and_then(|o| o.as_str()).unwrap_or("");
    match op {
        "skill_roots" => serde_json::json!({"ok": true, "data": {"roots": []}}).to_string(),
        other => serde_json::json!({
            "ok": false,
            "error": format!("spike exec op not implemented: {other}")
        })
        .to_string(),
    }
}

fn main() -> Result<()> {
    let manifest = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let wasm = fs::read(manifest.join("harness.wasm"))?;
    let engine = Engine::default();
    let module = Module::new(&engine, &wasm)?;

    let data_dir = std::env::temp_dir().join(format!("dodobit-rust-spike-{}", std::process::id()));
    fs::create_dir_all(data_dir.join("sessions"))?;

    let mut store = Store::new(
        &engine,
        HostState { data_dir: data_dir.clone(), events: Vec::new(), logs: Vec::new() },
    );
    let mut linker: Linker<HostState> = Linker::new(&engine);

    // The `_` module: one immutable externref global per embedded string
    // literal, whose value is the literal itself. Duplicate names collapse to
    // one linking entry (the binary repeats literals).
    let mut defined_globals = HashSet::new();
    for import in module.imports() {
        if import.module() != "_" {
            continue;
        }
        let ExternType::Global(gt) = import.ty() else { continue };
        if !defined_globals.insert(import.name().to_string()) {
            continue;
        }
        {
            let mut scope = RootScope::new(&mut store);
            let value = ExternRef::new(&mut scope, import.name().to_string())?;
            let global = Global::new(
                &mut scope,
                GlobalType::new(gt.content().clone(), gt.mutability()),
                Val::ExternRef(Some(value)),
            )?;
            linker.define(&mut scope, "_", import.name(), global)?;
        }
    }

    // Every function import, matched by (module, name). Param/result types are
    // taken from the module's own import type so the host side always agrees.
    for import in module.imports() {
        let ExternType::Func(func_ty) = import.ty() else { continue };
        let module_name = import.module().to_string();
        let field_name = import.name().to_string();
        if module_name == "host" || module_name == "wasm:js-string" {
            eprintln!(
                "[import] {module_name}::{field_name} params={:?} results={:?}",
                func_ty.params().collect::<Vec<_>>(),
                func_ty.results().collect::<Vec<_>>()
            );
        }
        let func = Func::new(
            &mut store,
            func_ty.clone(),
            move |mut caller: Caller<'_, HostState>, params: &[Val], results: &mut [Val]| {
                match (module_name.as_str(), field_name.as_str()) {
                    ("host", "now_ms") | ("__moonbit_time_unstable", "now") => {
                        results[0] = Val::I64(now_ms());
                        Ok(())
                    }
                    ("console", "log") => {
                        let line = read_host_string(&mut caller, params[0])?;
                        caller.data_mut().logs.push(line);
                        Ok(())
                    }
                    ("host", "emit") => {
                        let json = read_host_string(&mut caller, params[0])?;
                        caller.data_mut().events.push(json);
                        Ok(())
                    }
                    ("host", "read_session_file") => {
                        let id = read_host_string(&mut caller, params[0])?;
                        let text = read_session(&caller.data().data_dir, &id);
                        results[0] = make_host_string(&mut caller, text)?;
                        Ok(())
                    }
                    ("host", "write_session_file") => {
                        let id = read_host_string(&mut caller, params[0])?;
                        let content = read_host_string(&mut caller, params[1])?;
                        write_session(&caller.data().data_dir, &id, &content)?;
                        Ok(())
                    }
                    ("host", "append_session_file") => {
                        let id = read_host_string(&mut caller, params[0])?;
                        let content = read_host_string(&mut caller, params[1])?;
                        append_session(&caller.data().data_dir, &id, &content)?;
                        Ok(())
                    }
                    ("host", "list_session_ids") => {
                        let ids = list_session_ids(&caller.data().data_dir);
                        results[0] = make_host_string(&mut caller, ids)?;
                        Ok(())
                    }
                    ("host", "remove_session_file") => {
                        let id = read_host_string(&mut caller, params[0])?;
                        let _ = fs::remove_file(session_path(&caller.data().data_dir, &id));
                        Ok(())
                    }
                    ("host", "exec") => {
                        let request = read_host_string(&mut caller, params[0])?;
                        eprintln!("[host] exec({request})");
                        results[0] = make_host_string(&mut caller, exec_seam(&request))?;
                        Ok(())
                    }
                    ("host", "llm_request") => {
                        let request = read_host_string(&mut caller, params[0])?;
                        eprintln!("[host] llm_request({})", &request[..request.len().min(120)]);
                        results[0] = make_host_string(&mut caller, mock_llm(&request))?;
                        Ok(())
                    }
                    ("host", "decision_request") => {
                        let request = read_host_string(&mut caller, params[0])?;
                        caller.data_mut().logs.push(format!("decision: {request}"));
                        results[0] = make_host_string(&mut caller, "{\"action\":\"allow\"}".into())?;
                        Ok(())
                    }
                    ("wasm:js-string", "length") => {
                        let s = read_host_string(&mut caller, params[0])?;
                        eprintln!("[js] length({s:?})");
                        results[0] = Val::I32(s.encode_utf16().count() as i32);
                        Ok(())
                    }
                    ("wasm:js-string", "charCodeAt") => {
                        let s = read_host_string(&mut caller, params[0])?;
                        let index = params[1].i32().unwrap_or(0) as usize;
                        eprintln!("[js] charCodeAt({s:?}, {index})");
                        let code = s.encode_utf16().nth(index).unwrap_or(0);
                        results[0] = Val::I32(code as i32);
                        Ok(())
                    }
                    ("wasm:js-string", "equals") => {
                        let a = read_host_string(&mut caller, params[0])?;
                        let b = read_host_string(&mut caller, params[1])?;
                        eprintln!("[js] equals({a:?}, {b:?})");
                        results[0] = Val::I32(i32::from(a == b));
                        Ok(())
                    }
                    ("wasm:js-string", "concat") => {
                        let a = read_host_string(&mut caller, params[0])?;
                        let b = read_host_string(&mut caller, params[1])?;
                        eprintln!("[js] concat({a:?}, {b:?})");
                        results[0] = make_host_string(&mut caller, a + &b)?;
                        Ok(())
                    }
                    ("wasm:js-string", "fromCodePoint") => {
                        let cp = params[0].i32().unwrap_or(0) as u32;
                        eprintln!("[js] fromCodePoint({cp})");
                        let ch = char::from_u32(cp).unwrap_or('\u{fffd}');
                        results[0] = make_host_string(&mut caller, ch.to_string())?;
                        Ok(())
                    }
                    ("wasm:js-string", "fromCharCodeArray") => {
                        let start = params[1].i32().unwrap_or(0) as u32;
                        let len = params[2].i32().unwrap_or(0) as u32;
                        let units = match params[0] {
                            Val::AnyRef(Some(anyref)) => {
                                let array = anyref.as_array(&mut caller)?.ok_or_else(|| {
                                    Error::msg("fromCharCodeArray: not an array")
                                })?;
                                array_units(&mut caller, array, start, len)?
                            }
                            Val::ExternRef(Some(externref)) => {
                                let anyref = AnyRef::convert_extern(&mut caller, externref)?;
                                let array = anyref
                                    .as_array(&mut caller)?
                                    .ok_or_else(|| Error::msg("fromCharCodeArray: not an array"))?;
                                array_units(&mut caller, array, start, len)?
                            }
                            Val::AnyRef(None) | Val::ExternRef(None) => Vec::new(),
                            other => {
                                return Err(Error::msg(format!(
                                    "fromCharCodeArray: unexpected param {other:?}"
                                )))
                            }
                        };
                        results[0] =
                            make_host_string(&mut caller, String::from_utf16_lossy(&units))?;
                        Ok(())
                    }
                    (module, name) => {
                        return Err(Error::msg(format!("spike: unhandled import {module}::{name}")))
                    }
                }
            },
        );
        linker.define(&mut store, import.module(), import.name(), func)?;
    }

    let instance = linker.instantiate(&mut store, &module)?;

    let call = |store: &mut Store<HostState>, name: &str, args: &[&str]| -> Result<String> {
        let func = instance
            .get_func(&mut *store, name)
            .ok_or_else(|| Error::msg(format!("missing export {name}")))?;
        let mut results = vec![Val::I32(0); func.ty(&*store).results().len()];
        let mut scope = RootScope::new(&mut *store);
        let mut values = Vec::new();
        for arg in args {
            values.push(Val::ExternRef(Some(ExternRef::new(
                &mut scope,
                (*arg).to_string(),
            )?)));
        }
        func.call(&mut scope, &values, &mut results)?;
        // Read the result while the scope still roots it.
        let out = match results[0] {
            Val::ExternRef(Some(r)) => {
                let host = r.data(&scope)?.and_then(|d| d.downcast_ref::<String>()).cloned();
                eprintln!("[{name}] host string = {host:?}");
                match host {
                    Some(text) => text,
                    None => {
                        let anyref = AnyRef::convert_extern(&mut scope, r)?;
                        anyref_to_string(&mut scope, anyref)?.unwrap_or_default()
                    }
                }
            }
            Val::AnyRef(Some(r)) => anyref_to_string(&mut scope, r)?.unwrap_or_default(),
            _ => String::new(),
        };
        Ok(out)
    };

    let init = call(
        &mut store,
        "abi_init",
        &["{\"provider\":\"mock\",\"model\":\"mock-chat\",\"plugins\":[],\"mcp\":[]}"],
    )?;
    println!("abi_init -> {init}");
    let status = call(&mut store, "abi_status", &[""])?;
    println!("abi_status -> {status}");
    let created = call(&mut store, "abi_create_session", &[""])?;
    println!("abi_create_session -> {created}");
    let session_id: String = serde_json::from_str::<serde_json::Value>(&created)
        .ok()
        .and_then(|v| v.get("data").and_then(|d| d.get("sessionId")).and_then(|s| s.as_str()).map(str::to_string))
        .ok_or_else(|| Error::msg(format!("no sessionId in {created}")))?;

    let turn = call(&mut store, "abi_send_message", &[&session_id, "hello spike"])?;
    println!("abi_send_message -> {turn}");
    let approval = call(&mut store, "abi_send_message", &[&session_id, "/run hello approval"])?;
    println!("abi_send_message(/run) -> {approval}");

    println!("--- events ({}):", store.data().events.len());
    for event in &store.data().events {
        println!("  {}", &event[..event.len().min(160)]);
    }
    println!("--- logs ({}):", store.data().logs.len());
    for log in &store.data().logs {
        println!("  {log}");
    }
    Ok(())
}
