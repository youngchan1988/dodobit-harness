//! Adapter unit tests: envelope handling, error mapping, and per-method HTTP
//! shapes against an in-process mock (sdk/CONTRACT.md §1–2). Mirrors
//! `sdk/typescript/test/unit.test.ts`.

use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use harness_client::{HarnessClient, UploadOptions};
use serde_json::{json, Value};

// ---------------------------------------------------------------------------
// Mock server
// ---------------------------------------------------------------------------

type RecordedRequest = Arc<Record>;

#[derive(Debug)]
struct Record {
    method: String,
    /// Percent-encoded path, exactly as received (mirrors `url.pathname`).
    path: String,
    /// Query params, percent-decoded (mirrors `url.searchParams`).
    query: HashMap<String, String>,
    /// Lower-cased header names.
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl Record {
    fn qget(&self, key: &str) -> &str {
        self.query.get(key).map(String::as_str).unwrap_or("")
    }

    fn hget(&self, key: &str) -> &str {
        self.headers
            .iter()
            .find(|(name, _)| name == key)
            .map(|(_, value)| value.as_str())
            .unwrap_or("")
    }
}

enum MockReply {
    Json(u16, Value),
    Bytes(u16, Vec<u8>),
}

fn envelope(data: Value) -> MockReply {
    MockReply::Json(200, json!({ "ok": true, "data": data }))
}

/// Maps `(method, path)` to a canned reply, mirroring the TS mock's route
/// signature; unmatched requests answer 404 with the no-route envelope.
type RouteFn = Arc<dyn Fn(&str, &str) -> Option<MockReply> + Send + Sync>;

struct MockServer {
    base_url: String,
    requests: Arc<Mutex<Vec<RecordedRequest>>>,
}

fn start_mock(route: RouteFn) -> MockServer {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock");
    let port = listener.local_addr().expect("addr").port();
    let requests: Arc<Mutex<Vec<RecordedRequest>>> = Arc::new(Mutex::new(Vec::new()));
    let shared_requests = Arc::clone(&requests);
    std::thread::spawn(move || {
        for incoming in listener.incoming() {
            let mut stream = match incoming {
                Ok(stream) => stream,
                Err(_) => break,
            };
            let record = match serve_one(&stream) {
                Ok(record) => Arc::new(record),
                Err(_) => continue,
            };
            shared_requests.lock().unwrap().push(record.clone());
            let reply = route(&record.method, &record.path);
            let (status, body) = match reply {
                Some(MockReply::Json(status, value)) => {
                    (status, serde_json::to_vec(&value).unwrap())
                }
                Some(MockReply::Bytes(status, bytes)) => (status, bytes),
                None => (
                    404,
                    serde_json::to_vec(&json!({
                        "ok": false,
                        "error": format!("no route: {} {}", record.method, record.path),
                    }))
                    .unwrap(),
                ),
            };
            let response = format!(
                "HTTP/1.1 {} {}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                status,
                reason(status),
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
            let _ = stream.write_all(&body);
            let _ = stream.flush();
            // Drop the stream: one request per connection (connection: close).
        }
    });
    MockServer {
        base_url: format!("http://127.0.0.1:{}", port),
        requests,
    }
}

fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        404 => "Not Found",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "Status",
    }
}

/// Read a single request (head + Content-Length body) from the connection.
fn serve_one(stream: &TcpStream) -> std::io::Result<Record> {
    let mut reader = BufReader::new(stream);
    let mut request_line = String::new();
    reader.read_line(&mut request_line)?;
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("GET").to_string();
    let target = parts.next().unwrap_or("/").to_string();

    let mut headers = Vec::new();
    let mut content_length = 0usize;
    loop {
        let mut line = String::new();
        reader.read_line(&mut line)?;
        let line = line.trim_end();
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim().to_ascii_lowercase();
            let value = value.trim().to_string();
            if name == "content-length" {
                content_length = value.parse().unwrap_or(0);
            }
            headers.push((name, value));
        }
    }

    let mut body = vec![0u8; content_length];
    reader.read_exact(&mut body)?;

    let (raw_path, raw_query) = match target.split_once('?') {
        Some((path, query)) => (path.to_string(), query.to_string()),
        None => (target, String::new()),
    };

    Ok(Record {
        method,
        path: raw_path,
        query: parse_query(&raw_query),
        headers,
        body,
    })
}

fn parse_query(raw: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for pair in raw.split('&').filter(|pair| !pair.is_empty()) {
        let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
        map.insert(percent_decode(key), percent_decode(value));
    }
    map
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                if let Ok(byte) = u8::from_str_radix(&input[i + 1..i + 3], 16) {
                    out.push(byte);
                    i += 3;
                    continue;
                }
                out.push(b'%');
                i += 1;
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            byte => {
                out.push(byte);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

// ---------------------------------------------------------------------------
// Test helpers
// ---------------------------------------------------------------------------

fn with_mock<T>(route: RouteFn, run: impl FnOnce(&HarnessClient, &MockServer) -> T) -> T {
    let mock = start_mock(route);
    let client = HarnessClient::new(&mock.base_url);
    run(&client, &mock)
}

fn last(mock: &MockServer) -> RecordedRequest {
    mock.requests
        .lock()
        .unwrap()
        .last()
        .cloned()
        .expect("at least one request recorded")
}

fn json_body(request: &Record) -> Value {
    serde_json::from_slice(&request.body).expect("request body is json")
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[test]
fn health_returns_data_and_surfaces_the_503_not_ready_refusal() {
    let calls = Arc::new(AtomicUsize::new(0));
    with_mock(
        {
            let calls = Arc::clone(&calls);
            Arc::new(move |method: &str, path: &str| {
                if method == "GET" && path == "/healthz" {
                    let call = calls.fetch_add(1, Ordering::SeqCst) + 1;
                    return Some(if call == 1 {
                        envelope(json!({ "uptime_s": 3, "mode": "mock" }))
                    } else {
                        MockReply::Json(
                            503,
                            json!({ "ok": false, "error": "harness worker not ready" }),
                        )
                    });
                }
                None
            })
        },
        |client, _mock| {
            let health = client.health().unwrap();
            assert_eq!(health.get("mode").and_then(Value::as_str), Some("mock"));
            let error = client.health().unwrap_err();
            assert_eq!(error.status, Some(503));
            assert_eq!(error.code.as_deref(), Some("harness worker not ready"));
        },
    );
}

#[test]
fn ok_false_with_http_200_maps_to_an_adapter_error_carrying_the_code() {
    with_mock(
        Arc::new(|method: &str, path: &str| {
            if method == "GET" && path == "/api/sessions" {
                return Some(MockReply::Json(
                    200,
                    json!({ "ok": false, "error": "session/unknown" }),
                ));
            }
            None
        }),
        |client, _mock| {
            let error = client.list_sessions().unwrap_err();
            assert_eq!(error.status, Some(200));
            assert_eq!(error.code.as_deref(), Some("session/unknown"));
        },
    );
}

#[test]
fn non_envelope_500_body_falls_back_to_the_status_line() {
    with_mock(
        Arc::new(|_method: &str, _path: &str| {
            Some(MockReply::Json(500, json!({ "dead": "beef" })))
        }),
        |client, _mock| {
            let error = client.status().unwrap_err();
            assert_eq!(error.status, Some(500));
            assert!(
                error.message.contains("http 500"),
                "message: {}",
                error.message
            );
        },
    );
}

#[test]
fn session_methods_hit_their_routes_with_the_right_bodies() {
    with_mock(
        Arc::new(|method: &str, path: &str| match (method, path) {
            ("GET", "/api/sessions") => Some(envelope(json!([{ "id": "s1" }]))),
            ("POST", "/api/sessions") => Some(envelope(json!({ "sessionId": "s-new" }))),
            ("GET", "/api/sessions/a%20b%2Fc/events") => Some(envelope(json!([]))),
            ("POST", "/api/sessions/s1/messages") => {
                Some(envelope(json!({ "status": "completed" })))
            }
            ("POST", "/api/sessions/s1/rename") => Some(envelope(json!({}))),
            ("POST", "/api/sessions/s1/fork") => Some(envelope(json!({ "sessionId": "s-child" }))),
            ("POST", "/api/sessions/s1/tool-mode") => Some(envelope(json!({}))),
            ("POST", "/api/sessions/s1/cancel") => Some(envelope(json!({ "cancelling": true }))),
            ("POST", "/api/sessions/s1/pin") => Some(envelope(json!({}))),
            ("DELETE", "/api/sessions/s1") => Some(envelope(json!({}))),
            _ => None,
        }),
        |client, mock| {
            assert_eq!(client.list_sessions().unwrap(), vec![json!({ "id": "s1" })]);
            assert_eq!(
                client.create_session("/tmp/w").unwrap(),
                json!({ "sessionId": "s-new" })
            );
            assert_eq!(json_body(&last(mock)), json!({ "cwd": "/tmp/w" }));
            assert_eq!(
                client.get_session_events("a b/c").unwrap(),
                Vec::<Value>::new()
            );
            assert_eq!(last(mock).path, "/api/sessions/a%20b%2Fc/events");
            assert_eq!(
                client.send_message("s1", "你好").unwrap(),
                json!({ "status": "completed" })
            );
            assert_eq!(json_body(&last(mock)), json!({ "text": "你好" }));
            client.rename_session("s1", "标题").unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "title": "标题" }));
            assert_eq!(
                client.fork_session("s1", None).unwrap(),
                json!({ "sessionId": "s-child" })
            );
            assert_eq!(json_body(&last(mock)), json!({}));
            client.fork_session("s1", Some(7)).unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "atSeq": 7 }));
            client.set_tool_mode("s1", "ptc").unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "mode": "ptc" }));
            assert_eq!(
                client.cancel_session("s1").unwrap(),
                json!({ "cancelling": true })
            );
            client.session_ledger_op("s1", "pin").unwrap();
            assert_eq!(last(mock).path, "/api/sessions/s1/pin");
            client.delete_session("s1").unwrap();
            assert_eq!(last(mock).method, "DELETE");
        },
    );
}

#[test]
fn send_message_parts_posts_the_resolved_part_list() {
    with_mock(
        Arc::new(|method: &str, path: &str| {
            if method == "POST" && path == "/api/sessions/s1/messages" {
                return Some(envelope(json!({ "status": "completed" })));
            }
            None
        }),
        |client, mock| {
            client
                .send_message_parts(
                    "s1",
                    "看图",
                    json!([
                        { "type": "text", "text": "看图" },
                        { "type": "image", "receiptId": "r1" },
                        { "type": "file", "receiptId": "r2" },
                    ]),
                )
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({
                    "text": "看图",
                    "parts": [
                        { "type": "text", "text": "看图" },
                        { "type": "image", "receiptId": "r1" },
                        { "type": "file", "receiptId": "r2" },
                    ],
                })
            );
        },
    );
}

#[test]
fn upload_file_posts_raw_bytes_with_query_params_and_returns_the_receipt() {
    let payload = b"attachment file body";
    with_mock(
        Arc::new(|method: &str, path: &str| {
            if method == "POST" && path == "/api/session/uploadFileBinary" {
                return Some(envelope(json!({
                    "receiptId": "r9",
                    "attachment": { "name": "notes.txt", "bytes": 20 },
                })));
            }
            None
        }),
        |client, mock| {
            let receipt = client
                .upload_file(
                    payload,
                    "notes.txt",
                    UploadOptions {
                        session_id: Some("s1"),
                        media_type: Some("text/plain"),
                    },
                )
                .unwrap();
            assert_eq!(
                receipt,
                json!({
                    "receiptId": "r9",
                    "attachment": { "name": "notes.txt", "bytes": 20 },
                })
            );
            let request = last(mock);
            assert_eq!(request.qget("name"), "notes.txt");
            assert_eq!(request.qget("sessionId"), "s1");
            assert_eq!(request.qget("mediaType"), "text/plain");
            assert_eq!(request.hget("content-type"), "application/octet-stream");
            assert_eq!(request.body.as_slice(), payload);
        },
    );
}

#[test]
fn get_attachment_returns_the_raw_bytes_and_refuses_404() {
    let png = hex_bytes("89504e47");
    with_mock(
        {
            let png = png.clone();
            Arc::new(move |method: &str, path: &str| match (method, path) {
                ("GET", "/api/attachments/a1") => Some(MockReply::Bytes(200, png.clone())),
                ("GET", "/api/attachments/nope") => Some(MockReply::Json(
                    404,
                    json!({ "ok": false, "error": "no such attachment" }),
                )),
                _ => None,
            })
        },
        |client, _mock| {
            let bytes = client.get_attachment("a1").unwrap();
            assert_eq!(bytes, png);
            let error = client.get_attachment("nope").unwrap_err();
            assert_eq!(error.status, Some(404));
        },
    );
}

#[test]
fn references_and_skills_shape_their_queries_and_bodies() {
    with_mock(
        Arc::new(|method: &str, path: &str| match (method, path) {
            ("GET", "/api/references") => {
                Some(envelope(json!([{ "path": "a.ts", "kind": "file" }])))
            }
            ("GET", "/api/skills") => Some(envelope(json!([]))),
            ("GET", "/api/skills/manage") => Some(envelope(json!({ "roots": [], "skills": [] }))),
            ("POST", "/api/skills/manage") => Some(envelope(json!({ "name": "greeter" }))),
            ("POST", "/api/skills/manage/import") => Some(envelope(json!({}))),
            ("DELETE", "/api/skills/manage/greeter") => Some(envelope(json!({}))),
            _ => None,
        }),
        |client, mock| {
            client.list_references(Some("s1"), "nested").unwrap();
            let request = last(mock);
            assert_eq!(request.qget("sessionId"), "s1");
            assert_eq!(request.qget("q"), "nested");
            client.list_skills(Some("s2")).unwrap();
            assert_eq!(last(mock).qget("sessionId"), "s2");
            client.list_managed_skills().unwrap();
            client
                .create_skill(json!({
                    "name": "greeter",
                    "description": "Says hello",
                    "body": "# Greeter",
                }))
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({ "name": "greeter", "description": "Says hello", "body": "# Greeter" })
            );
            client.import_skill("/tmp/skill").unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "path": "/tmp/skill" }));
            client.delete_skill("greeter").unwrap();
            assert_eq!(last(mock).method, "DELETE");
        },
    );
}

#[test]
fn workspace_methods_cover_create_rename_insert_reorder_delete() {
    with_mock(
        Arc::new(|method: &str, path: &str| match (method, path) {
            ("GET", "/api/workspaces") => Some(envelope(
                json!({ "accounts": [], "archived": [], "pinned": [] }),
            )),
            ("POST", "/api/workspaces") => Some(envelope(
                json!({ "workspace": { "id": "w1" }, "created": true }),
            )),
            ("POST", "/api/workspaces/initialize-default") => {
                Some(envelope(json!({ "created": false })))
            }
            ("POST", "/api/workspaces/reorder") => Some(envelope(json!({}))),
            ("POST", "/api/workspaces/w1/rename") => Some(envelope(json!({}))),
            ("POST", "/api/workspaces/w1/insert-session") => Some(envelope(json!({}))),
            ("DELETE", "/api/workspaces/w1") => Some(envelope(json!({}))),
            _ => None,
        }),
        |client, mock| {
            client.list_workspaces().unwrap();
            client.create_workspace("/tmp/proj").unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "path": "/tmp/proj" }));
            client.initialize_default_workspaces().unwrap();
            client.reorder_workspace("w1", Some("w0")).unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({ "id": "w1", "beforeId": "w0" })
            );
            client.reorder_workspace("w1", None).unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "id": "w1" }));
            client.rename_workspace("w1", "项目").unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "title": "项目" }));
            client
                .insert_session_before("w1", "s2", Some("s1"))
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({ "sessionId": "s2", "beforeSessionId": "s1" })
            );
            client.insert_session_before("w1", "s2", None).unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "sessionId": "s2" }));
            client.delete_workspace("w1").unwrap();
            assert_eq!(last(mock).method, "DELETE");
        },
    );
}

#[test]
fn plugin_surfaces_install_job_toggles_detail_update_remove() {
    with_mock(
        Arc::new(|method: &str, path: &str| match (method, path) {
            ("GET", "/api/plugins") => Some(envelope(json!([]))),
            ("POST", "/api/plugins/install") => {
                Some(envelope(json!({ "requestId": "pi-1", "started": true })))
            }
            ("GET", "/api/plugins/install/pi-1") => Some(envelope(json!({ "status": "done" }))),
            ("POST", "/api/plugins/install/cancel") => {
                Some(envelope(json!({ "status": "not-running" })))
            }
            ("POST", "/api/plugins/install/inspect") => Some(envelope(json!({}))),
            ("GET", "/api/plugins/versions") => Some(envelope(json!({ "versions": ["1.0.0"] }))),
            ("POST", "/api/plugins/pack/enable") => Some(envelope(json!({}))),
            ("POST", "/api/plugins/pack/entries/e1/disable") => Some(envelope(json!({}))),
            ("GET", "/api/plugins/pack/detail") => Some(envelope(json!({}))),
            ("POST", "/api/plugins/pack/update") => Some(envelope(json!({}))),
            ("DELETE", "/api/plugins/pack") => Some(envelope(json!({}))),
            _ => None,
        }),
        |client, mock| {
            client.list_plugins(Some("go")).unwrap();
            assert_eq!(last(mock).qget("language"), "go");
            assert_eq!(
                client
                    .install_plugin("npm:dodobit-time", Some(true), Some("pi-1"))
                    .unwrap(),
                json!({ "requestId": "pi-1", "started": true })
            );
            assert_eq!(
                json_body(&last(mock)),
                json!({ "spec": "npm:dodobit-time", "enabled": true, "requestId": "pi-1" })
            );
            client.install_status("pi-1").unwrap();
            client.cancel_install("pi-1").unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "requestId": "pi-1" }));
            client.inspect_plugin("npm:dodobit-time").unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({ "spec": "npm:dodobit-time" })
            );
            assert_eq!(
                client.list_plugin_versions("pack").unwrap(),
                vec![json!("1.0.0")]
            );
            assert_eq!(last(mock).qget("name"), "pack");
            client.set_plugin_enabled("pack", true).unwrap();
            client
                .set_plugin_entry_enabled("pack", "e1", false)
                .unwrap();
            assert_eq!(last(mock).path, "/api/plugins/pack/entries/e1/disable");
            client.plugin_detail("pack", Some("rust")).unwrap();
            assert_eq!(last(mock).qget("language"), "rust");
            client.update_plugin("pack", Some("1.1.0")).unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "version": "1.1.0" }));
            client.update_plugin("pack", None).unwrap();
            assert_eq!(json_body(&last(mock)), json!({}));
            client.remove_plugin("pack").unwrap();
            assert_eq!(last(mock).method, "DELETE");
        },
    );
}

#[test]
fn mcp_and_plugin_market_methods_build_their_requests() {
    with_mock(
        Arc::new(|method: &str, path: &str| match (method, path) {
            ("GET", "/api/mcp") => Some(envelope(json!({ "servers": [] }))),
            ("POST", "/api/mcp") => Some(envelope(json!({ "name": "fs", "connected": false }))),
            ("POST", "/api/mcp/fs/reconnect") => Some(envelope(json!({}))),
            ("DELETE", "/api/mcp/fs") => Some(envelope(json!({}))),
            ("GET", "/api/plugin-market/indexes") => Some(envelope(json!({ "indexes": [] }))),
            ("POST", "/api/plugin-market/indexes") => Some(envelope(json!({ "indexes": [] }))),
            ("POST", "/api/plugin-market/search") => Some(envelope(json!({}))),
            ("GET", "/api/plugin-market/detail") => Some(envelope(json!({}))),
            _ => None,
        }),
        |client, mock| {
            client.list_mcp_servers().unwrap();
            client
                .add_mcp_server(json!({
                    "name": "fs",
                    "command": "npx",
                    "args": ["-y", "fs-mcp"],
                    "enabled": false,
                }))
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({
                    "name": "fs",
                    "command": "npx",
                    "args": ["-y", "fs-mcp"],
                    "enabled": false,
                })
            );
            client.reconnect_mcp_server("fs").unwrap();
            client.remove_mcp_server("fs").unwrap();
            assert_eq!(last(mock).method, "DELETE");
            client.list_market_indexes(None).unwrap();
            client
                .set_market_indexes(vec!["https://example/index.json".to_string()])
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({ "urls": ["https://example/index.json"] })
            );
            client
                .search_market("https://example/index.json", "time", Some("go"))
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({ "url": "https://example/index.json", "query": "time", "language": "go" })
            );
            client
                .market_entry_detail(
                    "https://example/index.json",
                    "time",
                    Some("1.2.0"),
                    Some("dart"),
                )
                .unwrap();
            let request = last(mock);
            assert_eq!(request.qget("url"), "https://example/index.json");
            assert_eq!(request.qget("version"), "1.2.0");
            assert_eq!(request.qget("language"), "dart");
        },
    );
}

#[test]
fn providers_endpoint_probe_config_and_policy_build_their_payloads() {
    with_mock(
        Arc::new(|method: &str, path: &str| match (method, path) {
            ("GET", "/api/providers") => {
                Some(envelope(json!({ "providers": [], "activeProvider": null })))
            }
            ("PUT", "/api/providers") => Some(envelope(json!({}))),
            ("POST", "/api/providers/activate") => Some(envelope(json!({}))),
            ("GET", "/api/endpoint/models") => {
                Some(envelope(json!({ "url": "http://x/models", "models": [] })))
            }
            ("GET", "/api/config") => Some(envelope(json!({ "mode": "mock", "hasApiKey": false }))),
            ("PUT", "/api/config") => Some(envelope(json!({}))),
            ("PUT", "/api/policy") => Some(envelope(json!({}))),
            ("POST", "/api/decisions/d1") => Some(envelope(json!({ "delivered": true }))),
            ("POST", "/api/service/restart") => Some(envelope(json!({ "restarted": true }))),
            _ => None,
        }),
        |client, mock| {
            client.list_providers().unwrap();
            client
                .update_providers(json!([
                    { "op": "set", "route": "starter", "profile": { "baseUrl": "https://starter.example/v1" } },
                    { "op": "set-key", "route": "starter", "apiKey": "sk-1" },
                    { "op": "unset-key", "route": "starter" },
                    { "op": "unset", "route": "starter" },
                ]))
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({
                    "ops": [
                        { "op": "set", "route": "starter", "profile": { "baseUrl": "https://starter.example/v1" } },
                        { "op": "set-key", "route": "starter", "apiKey": "sk-1" },
                        { "op": "unset-key", "route": "starter" },
                        { "op": "unset", "route": "starter" },
                    ],
                })
            );
            client
                .activate_provider("starter", Some("starter-chat"))
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({ "route": "starter", "model": "starter-chat" })
            );
            client
                .endpoint_models(
                    Some("http://x/v1"),
                    Some("k"),
                    None,
                    Some(json!({ "X-Lab": "1" })),
                )
                .unwrap();
            let probe = last(mock);
            assert_eq!(probe.qget("baseURL"), "http://x/v1");
            assert_eq!(probe.qget("apiKey"), "k");
            assert_eq!(
                serde_json::from_str::<Value>(probe.qget("headers")).unwrap_or(Value::Null),
                json!({ "X-Lab": "1" })
            );
            assert_eq!(
                client
                    .get_config()
                    .unwrap()
                    .get("mode")
                    .and_then(Value::as_str),
                Some("mock")
            );
            client
                .update_config(json!({ "mode": "openai", "model": "deepseek-chat" }))
                .unwrap();
            assert_eq!(
                json_body(&last(mock)),
                json!({ "mode": "openai", "model": "deepseek-chat" })
            );
            client.set_policy("never").unwrap();
            assert_eq!(json_body(&last(mock)), json!({ "policy": "never" }));
            client
                .answer_decision("d1", json!({ "action": "allow" }))
                .unwrap();
            assert_eq!(last(mock).path, "/api/decisions/d1");
            client.restart_service().unwrap();
            assert_eq!(last(mock).path, "/api/service/restart");
        },
    );
}

/// Hex decode for the fixture bytes used by the attachment test.
fn hex_bytes(hex: &str) -> Vec<u8> {
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect()
}
