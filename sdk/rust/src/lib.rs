//! Rust interface adapter for the harness host service (`sdk/CONTRACT.md`).
//!
//! A thin, faithful client: every method maps one service route and payloads
//! stay JSON-native ([`serde_json::Value`]). The TypeScript adapter
//! (`sdk/typescript/`) is the reference implementation; semantics follow
//! CONTRACT.md §1:
//!
//! - HTTP 2xx + `ok === true` → success carrying `data`.
//! - HTTP 2xx + `ok === false` → failure carrying the envelope `error`.
//! - Non-2xx → failure with the HTTP status and the envelope `error`
//!   (message falls back to `"http <status>"` when the body is not an
//!   envelope).
//! - Transport failure (connect refused, timeout) → its own error kind
//!   ([`HarnessError`] with no `status`).

use std::fmt;
use std::io::Read;
use std::net::ToSocketAddrs;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, TryRecvError};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use percent_encoding::{utf8_percent_encode, AsciiSet, NON_ALPHANUMERIC};
use serde_json::Value;
use tungstenite::protocol::WebSocket;
use tungstenite::{Error as WsError, Message};

// ---------------------------------------------------------------------------
// Error type
// ---------------------------------------------------------------------------

/// Adapter error (CONTRACT.md §1).
///
/// Mirrors the TypeScript `HarnessError`: `status` is present when the failure
/// came from a completed HTTP response, `code` carries the envelope `error`
/// string, and `message` is the human-readable failure text. Transport-level
/// failures carry no `status`.
#[derive(Debug)]
pub struct HarnessError {
    /// HTTP status when the failure came from a completed response.
    pub status: Option<u16>,
    /// The envelope `error` code when the service answered with one.
    pub code: Option<String>,
    /// Human-readable failure message.
    pub message: String,
}

impl HarnessError {
    /// Transport-level failure (connect refused, timeout, socket error).
    pub fn transport(message: impl Into<String>) -> Self {
        HarnessError {
            status: None,
            code: None,
            message: message.into(),
        }
    }

    /// Build an error from an envelope-ish body plus its HTTP status,
    /// mirroring the TypeScript fallbacks (`envelope.error ?? "http <status>"`).
    fn from_envelope(status: u16, envelope: &Value, fallback: &str) -> Self {
        let code = envelope
            .get("error")
            .and_then(Value::as_str)
            .map(str::to_string);
        let message = code.clone().unwrap_or_else(|| fallback.to_string());
        HarnessError {
            status: Some(status),
            code,
            message,
        }
    }
}

impl fmt::Display for HarnessError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.message)
    }
}

impl std::error::Error for HarnessError {}

// ---------------------------------------------------------------------------
// URL helpers
// ---------------------------------------------------------------------------

/// `encodeURIComponent`-compatible set: unreserved characters stay raw.
const COMPONENT: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'!')
    .remove(b'~')
    .remove(b'*')
    .remove(b'\'')
    .remove(b'(')
    .remove(b')');

fn escape_component(value: &str) -> String {
    utf8_percent_encode(value, COMPONENT).to_string()
}

/// Percent-escape a path/query segment (`sessionId` is the last path segment,
/// URL-escaped — CONTRACT.md §2).
fn seg(value: &str) -> String {
    escape_component(value)
}

/// Build a query string from key/value pairs; `None` values are omitted and
/// every value is percent-encoded.
fn query_string(pairs: &[(&str, Option<String>)]) -> String {
    let mut out = String::new();
    for (key, value) in pairs {
        if let Some(value) = value {
            if !out.is_empty() {
                out.push('&');
            }
            out.push_str(key);
            out.push('=');
            out.push_str(&escape_component(value));
        }
    }
    if out.is_empty() {
        String::new()
    } else {
        format!("?{}", out)
    }
}

// ---------------------------------------------------------------------------
// Client
// ---------------------------------------------------------------------------

/// Harness host client: one method per service route (CONTRACT.md §2).
#[derive(Clone)]
pub struct HarnessClient {
    agent: ureq::Agent,
    /// Base URL with trailing slashes stripped.
    pub base_url: String,
    /// Per-request timeout (default 120 s — a turn can run long).
    pub timeout: Duration,
}

/// Options for [`HarnessClient::upload_file`].
#[derive(Debug, Clone, Default)]
pub struct UploadOptions<'a> {
    /// Attach the upload to this session.
    pub session_id: Option<&'a str>,
    /// Media type of the payload (e.g. `image/png`).
    pub media_type: Option<&'a str>,
}

/// Request body flavor for the internal request helper.
enum Body<'a> {
    Empty,
    Json(&'a Value),
    Bytes(&'a [u8]),
}

impl HarnessClient {
    /// Create a client with the default 120 s timeout.
    pub fn new(base_url: &str) -> Self {
        Self::with_timeout(base_url, Duration::from_secs(120))
    }

    /// Create a client with an explicit per-request timeout.
    pub fn with_timeout(base_url: &str, timeout: Duration) -> Self {
        let agent = ureq::AgentBuilder::new().timeout(timeout).build();
        HarnessClient {
            agent,
            base_url: base_url.trim_end_matches('/').to_string(),
            timeout,
        }
    }

    // --- core request -------------------------------------------------------

    fn request(
        &self,
        method: &str,
        path: &str,
        query: &str,
        body: Body<'_>,
    ) -> Result<Value, HarnessError> {
        let url = format!("{}{}{}", self.base_url, path, query);
        let sent = match body {
            Body::Empty => self.agent.request(method, &url).call(),
            Body::Json(value) => self.agent.request(method, &url).send_json(value),
            Body::Bytes(bytes) => self
                .agent
                .request(method, &url)
                .set("Content-Type", "application/octet-stream")
                .send_bytes(bytes),
        };
        match sent {
            Ok(response) => {
                let status = response.status();
                let text = response
                    .into_string()
                    .map_err(|e| HarnessError::transport(format!("transport error: {}", e)))?;
                let envelope = parse_json(&text);
                if envelope.get("ok") != Some(&Value::Bool(true)) {
                    return Err(HarnessError::from_envelope(
                        status,
                        &envelope,
                        "missing envelope",
                    ));
                }
                Ok(envelope.get("data").cloned().unwrap_or(Value::Null))
            }
            Err(ureq::Error::Status(status, response)) => {
                let text = response.into_string().unwrap_or_default();
                let envelope = parse_json(&text);
                Err(HarnessError::from_envelope(
                    status,
                    &envelope,
                    &format!("http {}", status),
                ))
            }
            Err(ureq::Error::Transport(e)) => {
                Err(HarnessError::transport(format!("transport error: {}", e)))
            }
        }
    }

    fn request_bytes(
        &self,
        method: &str,
        path: &str,
        query: &str,
    ) -> Result<Vec<u8>, HarnessError> {
        let url = format!("{}{}{}", self.base_url, path, query);
        match self.agent.request(method, &url).call() {
            Ok(response) => {
                let mut bytes = Vec::new();
                response
                    .into_reader()
                    .read_to_end(&mut bytes)
                    .map_err(|e| HarnessError::transport(format!("transport error: {}", e)))?;
                Ok(bytes)
            }
            // Binary path keeps the TS shape: no envelope fallback parsing.
            Err(ureq::Error::Status(status, _)) => Err(HarnessError {
                status: Some(status),
                code: None,
                message: format!("http {}", status),
            }),
            Err(ureq::Error::Transport(e)) => {
                Err(HarnessError::transport(format!("transport error: {}", e)))
            }
        }
    }

    fn request_array(
        &self,
        method: &str,
        path: &str,
        query: &str,
    ) -> Result<Vec<Value>, HarnessError> {
        self.request(method, path, query, Body::Empty)
            .map(|data| data.as_array().cloned().unwrap_or_default())
    }

    // --- system ---------------------------------------------------------------

    /// `GET /healthz` — on 200 returns the unwrapped status fields
    /// (`initialized`, `sessions`, `provider`, `model`, …); 503 maps to an
    /// adapter failure ("worker not ready").
    pub fn health(&self) -> Result<Value, HarnessError> {
        self.request("GET", "/healthz", "", Body::Empty)
    }

    /// `GET /api/status` — ABI status envelope.
    pub fn status(&self) -> Result<Value, HarnessError> {
        self.request("GET", "/api/status", "", Body::Empty)
    }

    /// `PUT /api/policy` — body `{ policy: "ask" | "never" }`.
    pub fn set_policy(&self, policy: &str) -> Result<Value, HarnessError> {
        let body = serde_json::json!({ "policy": policy });
        self.request("PUT", "/api/policy", "", Body::Json(&body))
    }

    /// `POST /api/decisions/:id` — answer a pending decision
    /// (`{ action: "allow" | "reject" }` or `{ answers: [...] }`).
    pub fn answer_decision(&self, id: &str, payload: Value) -> Result<Value, HarnessError> {
        let path = format!("/api/decisions/{}", seg(id));
        self.request("POST", &path, "", Body::Json(&payload))
    }

    /// `POST /api/service/restart` — 409 `service/busy` while a turn runs.
    pub fn restart_service(&self) -> Result<Value, HarnessError> {
        self.request("POST", "/api/service/restart", "", Body::Empty)
    }

    /// `GET /api/config` — `data` omits secrets, has `hasApiKey`.
    pub fn get_config(&self) -> Result<Value, HarnessError> {
        self.request("GET", "/api/config", "", Body::Empty)
    }

    /// `PUT /api/config` — body is the patch (`mode`, `model`, `baseUrl`,
    /// `apiKey`, `headers`, `provider`).
    pub fn update_config(&self, patch: Value) -> Result<Value, HarnessError> {
        self.request("PUT", "/api/config", "", Body::Json(&patch))
    }

    // --- sessions ---------------------------------------------------------------

    /// `GET /api/sessions`.
    pub fn list_sessions(&self) -> Result<Vec<Value>, HarnessError> {
        self.request_array("GET", "/api/sessions", "")
    }

    /// `POST /api/sessions` — body `{ cwd }`; the reply carries `sessionId`.
    pub fn create_session(&self, cwd: &str) -> Result<Value, HarnessError> {
        let body = serde_json::json!({ "cwd": cwd });
        self.request("POST", "/api/sessions", "", Body::Json(&body))
    }

    /// `GET /api/sessions/:id/events`.
    pub fn get_session_events(&self, session_id: &str) -> Result<Vec<Value>, HarnessError> {
        let path = format!("/api/sessions/{}/events", seg(session_id));
        self.request_array("GET", &path, "")
    }

    /// `POST /api/sessions/:id/messages` — body `{ text }`. Resolves only when
    /// the whole turn completes.
    pub fn send_message(&self, session_id: &str, text: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}/messages", seg(session_id));
        let body = serde_json::json!({ "text": text });
        self.request("POST", &path, "", Body::Json(&body))
    }

    /// `POST /api/sessions/:id/messages` — body `{ text, parts }`; parts are
    /// `{ type: "text", text }` or `{ type: "image" | "file", receiptId }`.
    pub fn send_message_parts(
        &self,
        session_id: &str,
        text: &str,
        parts: Value,
    ) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}/messages", seg(session_id));
        let body = serde_json::json!({ "text": text, "parts": parts });
        self.request("POST", &path, "", Body::Json(&body))
    }

    /// `POST /api/sessions/:id/rename` — body `{ title }`.
    pub fn rename_session(&self, session_id: &str, title: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}/rename", seg(session_id));
        let body = serde_json::json!({ "title": title });
        self.request("POST", &path, "", Body::Json(&body))
    }

    /// `POST /api/sessions/:id/compact`.
    pub fn compact_session(&self, session_id: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}/compact", seg(session_id));
        self.request("POST", &path, "", Body::Empty)
    }

    /// `POST /api/sessions/:id/fork` — body `{ atSeq? }` (omitted when `None`).
    pub fn fork_session(
        &self,
        session_id: &str,
        at_seq: Option<u64>,
    ) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}/fork", seg(session_id));
        let body = match at_seq {
            Some(seq) => serde_json::json!({ "atSeq": seq }),
            None => serde_json::json!({}),
        };
        self.request("POST", &path, "", Body::Json(&body))
    }

    /// `POST /api/sessions/:id/tool-mode` — body `{ mode }`. Re-declaring a
    /// different mode on the same session refuses (`ok:false`); toggle on a
    /// fresh session instead.
    pub fn set_tool_mode(&self, session_id: &str, mode: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}/tool-mode", seg(session_id));
        let body = serde_json::json!({ "mode": mode });
        self.request("POST", &path, "", Body::Json(&body))
    }

    /// `POST /api/sessions/:id/cancel`.
    pub fn cancel_session(&self, session_id: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}/cancel", seg(session_id));
        let body = serde_json::json!({});
        self.request("POST", &path, "", Body::Json(&body))
    }

    /// `DELETE /api/sessions/:id`.
    pub fn delete_session(&self, session_id: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}", seg(session_id));
        self.request("DELETE", &path, "", Body::Empty)
    }

    /// `POST /api/sessions/:id/:op` for op in `archive | unarchive | pin | unpin`.
    pub fn session_ledger_op(&self, session_id: &str, op: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/sessions/{}/{}", seg(session_id), op);
        self.request("POST", &path, "", Body::Empty)
    }

    // --- uploads & references ---------------------------------------------------

    /// `POST /api/session/uploadFileBinary?name=&sessionId=&mediaType=` with a
    /// raw octet-stream body; returns `{ receiptId, attachment }`.
    pub fn upload_file(
        &self,
        bytes: &[u8],
        name: &str,
        options: UploadOptions<'_>,
    ) -> Result<Value, HarnessError> {
        let query = query_string(&[
            ("name", Some(name.to_string())),
            ("sessionId", options.session_id.map(str::to_string)),
            ("mediaType", options.media_type.map(str::to_string)),
        ]);
        self.request(
            "POST",
            "/api/session/uploadFileBinary",
            &query,
            Body::Bytes(bytes),
        )
    }

    /// `GET /api/attachments/:id` — returns the raw bytes.
    pub fn get_attachment(&self, attachment_id: &str) -> Result<Vec<u8>, HarnessError> {
        let path = format!("/api/attachments/{}", seg(attachment_id));
        self.request_bytes("GET", &path, "")
    }

    /// `GET /api/references?sessionId=&q=` — `data` is `[{ path, kind }]`.
    pub fn list_references(
        &self,
        session_id: Option<&str>,
        query: &str,
    ) -> Result<Vec<Value>, HarnessError> {
        let query = query_string(&[
            ("sessionId", session_id.map(str::to_string)),
            ("q", Some(query.to_string())),
        ]);
        self.request_array("GET", "/api/references", &query)
    }

    // --- skills -------------------------------------------------------------------

    /// `GET /api/skills?sessionId=`.
    pub fn list_skills(&self, session_id: Option<&str>) -> Result<Vec<Value>, HarnessError> {
        let query = query_string(&[("sessionId", session_id.map(str::to_string))]);
        self.request_array("GET", "/api/skills", &query)
    }

    /// `GET /api/skills/manage`.
    pub fn list_managed_skills(&self) -> Result<Value, HarnessError> {
        self.request("GET", "/api/skills/manage", "", Body::Empty)
    }

    /// `POST /api/skills/manage` — draft is `{ name, description, whenToUse?,
    /// body? }`.
    pub fn create_skill(&self, draft: Value) -> Result<Value, HarnessError> {
        self.request("POST", "/api/skills/manage", "", Body::Json(&draft))
    }

    /// `POST /api/skills/manage/import` — body `{ path }`.
    pub fn import_skill(&self, path: &str) -> Result<Value, HarnessError> {
        let body = serde_json::json!({ "path": path });
        self.request("POST", "/api/skills/manage/import", "", Body::Json(&body))
    }

    /// `DELETE /api/skills/manage/:name`.
    pub fn delete_skill(&self, name: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/skills/manage/{}", seg(name));
        self.request("DELETE", &path, "", Body::Empty)
    }

    // --- workspaces ---------------------------------------------------------------

    /// `GET /api/workspaces`.
    pub fn list_workspaces(&self) -> Result<Value, HarnessError> {
        self.request("GET", "/api/workspaces", "", Body::Empty)
    }

    /// `POST /api/workspaces` — body `{ path }`.
    pub fn create_workspace(&self, path: &str) -> Result<Value, HarnessError> {
        let body = serde_json::json!({ "path": path });
        self.request("POST", "/api/workspaces", "", Body::Json(&body))
    }

    /// `POST /api/workspaces/initialize-default`.
    pub fn initialize_default_workspaces(&self) -> Result<Value, HarnessError> {
        self.request(
            "POST",
            "/api/workspaces/initialize-default",
            "",
            Body::Empty,
        )
    }

    /// `POST /api/workspaces/reorder` — body `{ id, beforeId? }`.
    pub fn reorder_workspace(
        &self,
        id: &str,
        before_id: Option<&str>,
    ) -> Result<Value, HarnessError> {
        let mut body = serde_json::Map::new();
        body.insert("id".into(), Value::String(id.to_string()));
        if let Some(before) = before_id {
            body.insert("beforeId".into(), Value::String(before.to_string()));
        }
        self.request(
            "POST",
            "/api/workspaces/reorder",
            "",
            Body::Json(&Value::Object(body)),
        )
    }

    /// `POST /api/workspaces/:id/rename` — body `{ title }`.
    pub fn rename_workspace(&self, id: &str, title: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/workspaces/{}/rename", seg(id));
        let body = serde_json::json!({ "title": title });
        self.request("POST", &path, "", Body::Json(&body))
    }

    /// `POST /api/workspaces/:id/insert-session` — body
    /// `{ sessionId, beforeSessionId? }`.
    pub fn insert_session_before(
        &self,
        workspace_id: &str,
        session_id: &str,
        before_session_id: Option<&str>,
    ) -> Result<Value, HarnessError> {
        let path = format!("/api/workspaces/{}/insert-session", seg(workspace_id));
        let mut body = serde_json::Map::new();
        body.insert("sessionId".into(), Value::String(session_id.to_string()));
        if let Some(before) = before_session_id {
            body.insert("beforeSessionId".into(), Value::String(before.to_string()));
        }
        self.request("POST", &path, "", Body::Json(&Value::Object(body)))
    }

    /// `DELETE /api/workspaces/:id`.
    pub fn delete_workspace(&self, id: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/workspaces/{}", seg(id));
        self.request("DELETE", &path, "", Body::Empty)
    }

    // --- plugins & install jobs -----------------------------------------------------

    /// `GET /api/plugins?language=`.
    pub fn list_plugins(&self, language: Option<&str>) -> Result<Vec<Value>, HarnessError> {
        let query = query_string(&[("language", language.map(str::to_string))]);
        self.request_array("GET", "/api/plugins", &query)
    }

    /// `POST /api/plugins/install` — body `{ spec, enabled?, requestId? }`.
    pub fn install_plugin(
        &self,
        spec: &str,
        enabled: Option<bool>,
        request_id: Option<&str>,
    ) -> Result<Value, HarnessError> {
        let mut body = serde_json::Map::new();
        body.insert("spec".into(), Value::String(spec.to_string()));
        if let Some(enabled) = enabled {
            body.insert("enabled".into(), Value::Bool(enabled));
        }
        if let Some(request_id) = request_id {
            body.insert("requestId".into(), Value::String(request_id.to_string()));
        }
        self.request(
            "POST",
            "/api/plugins/install",
            "",
            Body::Json(&Value::Object(body)),
        )
    }

    /// `GET /api/plugins/install/:requestId`.
    pub fn install_status(&self, request_id: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/plugins/install/{}", seg(request_id));
        self.request("GET", &path, "", Body::Empty)
    }

    /// `POST /api/plugins/install/cancel` — body `{ requestId }`.
    pub fn cancel_install(&self, request_id: &str) -> Result<Value, HarnessError> {
        let body = serde_json::json!({ "requestId": request_id });
        self.request("POST", "/api/plugins/install/cancel", "", Body::Json(&body))
    }

    /// `POST /api/plugins/install/inspect` — body `{ spec }`.
    pub fn inspect_plugin(&self, spec: &str) -> Result<Value, HarnessError> {
        let body = serde_json::json!({ "spec": spec });
        self.request(
            "POST",
            "/api/plugins/install/inspect",
            "",
            Body::Json(&body),
        )
    }

    /// `GET /api/plugins/versions?name=` — returns the `versions` array
    /// (empty when absent).
    pub fn list_plugin_versions(&self, name: &str) -> Result<Vec<Value>, HarnessError> {
        let query = query_string(&[("name", Some(name.to_string()))]);
        let data = self.request("GET", "/api/plugins/versions", &query, Body::Empty)?;
        Ok(data
            .get("versions")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default())
    }

    /// `POST /api/plugins/:name/enable` / `disable`.
    pub fn set_plugin_enabled(&self, name: &str, enabled: bool) -> Result<Value, HarnessError> {
        let path = format!(
            "/api/plugins/{}/{}",
            seg(name),
            if enabled { "enable" } else { "disable" }
        );
        self.request("POST", &path, "", Body::Empty)
    }

    /// `POST /api/plugins/:name/entries/:entryId/enable` / `disable`.
    pub fn set_plugin_entry_enabled(
        &self,
        name: &str,
        entry_id: &str,
        enabled: bool,
    ) -> Result<Value, HarnessError> {
        let path = format!(
            "/api/plugins/{}/entries/{}/{}",
            seg(name),
            seg(entry_id),
            if enabled { "enable" } else { "disable" }
        );
        self.request("POST", &path, "", Body::Empty)
    }

    /// `GET /api/plugins/:name/detail?language=`.
    pub fn plugin_detail(&self, name: &str, language: Option<&str>) -> Result<Value, HarnessError> {
        let path = format!("/api/plugins/{}/detail", seg(name));
        let query = query_string(&[("language", language.map(str::to_string))]);
        self.request("GET", &path, &query, Body::Empty)
    }

    /// `POST /api/plugins/:name/update` — body `{ version? }` (omitted when
    /// `None`).
    pub fn update_plugin(&self, name: &str, version: Option<&str>) -> Result<Value, HarnessError> {
        let path = format!("/api/plugins/{}/update", seg(name));
        let body = match version {
            Some(version) => serde_json::json!({ "version": version }),
            None => serde_json::json!({}),
        };
        self.request("POST", &path, "", Body::Json(&body))
    }

    /// `DELETE /api/plugins/:name`.
    pub fn remove_plugin(&self, name: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/plugins/{}", seg(name));
        self.request("DELETE", &path, "", Body::Empty)
    }

    // --- mcp ------------------------------------------------------------------------

    /// `GET /api/mcp`.
    pub fn list_mcp_servers(&self) -> Result<Value, HarnessError> {
        self.request("GET", "/api/mcp", "", Body::Empty)
    }

    /// `POST /api/mcp` — draft is `{ name, command, args?, env?, cwd?,
    /// enabled? }`.
    pub fn add_mcp_server(&self, server: Value) -> Result<Value, HarnessError> {
        self.request("POST", "/api/mcp", "", Body::Json(&server))
    }

    /// `POST /api/mcp/:name/reconnect`.
    pub fn reconnect_mcp_server(&self, name: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/mcp/{}/reconnect", seg(name));
        self.request("POST", &path, "", Body::Empty)
    }

    /// `DELETE /api/mcp/:name`.
    pub fn remove_mcp_server(&self, name: &str) -> Result<Value, HarnessError> {
        let path = format!("/api/mcp/{}", seg(name));
        self.request("DELETE", &path, "", Body::Empty)
    }

    // --- plugin market ----------------------------------------------------------------

    /// `GET /api/plugin-market/indexes?language=`.
    pub fn list_market_indexes(&self, language: Option<&str>) -> Result<Value, HarnessError> {
        let query = query_string(&[("language", language.map(str::to_string))]);
        self.request("GET", "/api/plugin-market/indexes", &query, Body::Empty)
    }

    /// `POST /api/plugin-market/indexes` — body `{ urls }`.
    pub fn set_market_indexes(&self, urls: Vec<String>) -> Result<Value, HarnessError> {
        let body = serde_json::json!({ "urls": urls });
        self.request("POST", "/api/plugin-market/indexes", "", Body::Json(&body))
    }

    /// `POST /api/plugin-market/search` — body `{ url, query, language? }`.
    pub fn search_market(
        &self,
        url: &str,
        query: &str,
        language: Option<&str>,
    ) -> Result<Value, HarnessError> {
        let mut body = serde_json::Map::new();
        body.insert("url".into(), Value::String(url.to_string()));
        body.insert("query".into(), Value::String(query.to_string()));
        if let Some(language) = language {
            body.insert("language".into(), Value::String(language.to_string()));
        }
        self.request(
            "POST",
            "/api/plugin-market/search",
            "",
            Body::Json(&Value::Object(body)),
        )
    }

    /// `GET /api/plugin-market/detail?url=&name=&version=&language=`.
    pub fn market_entry_detail(
        &self,
        url: &str,
        name: &str,
        version: Option<&str>,
        language: Option<&str>,
    ) -> Result<Value, HarnessError> {
        let query = query_string(&[
            ("url", Some(url.to_string())),
            ("name", Some(name.to_string())),
            ("version", version.map(str::to_string)),
            ("language", language.map(str::to_string)),
        ]);
        self.request("GET", "/api/plugin-market/detail", &query, Body::Empty)
    }

    // --- providers & endpoint probe -----------------------------------------------------

    /// `GET /api/providers`.
    pub fn list_providers(&self) -> Result<Value, HarnessError> {
        self.request("GET", "/api/providers", "", Body::Empty)
    }

    /// `PUT /api/providers` — body `{ ops }` where ops are
    /// `{ op: "set" | "unset" | "set-key" | "unset-key", ... }`.
    pub fn update_providers(&self, ops: Value) -> Result<Value, HarnessError> {
        let body = serde_json::json!({ "ops": ops });
        self.request("PUT", "/api/providers", "", Body::Json(&body))
    }

    /// `POST /api/providers/activate` — body `{ route, model? }`.
    pub fn activate_provider(
        &self,
        route: &str,
        model: Option<&str>,
    ) -> Result<Value, HarnessError> {
        let mut body = serde_json::Map::new();
        body.insert("route".into(), Value::String(route.to_string()));
        if let Some(model) = model {
            body.insert("model".into(), Value::String(model.to_string()));
        }
        self.request(
            "POST",
            "/api/providers/activate",
            "",
            Body::Json(&Value::Object(body)),
        )
    }

    /// `GET /api/endpoint/models?baseURL=&apiKey=&route=&headers=<json>`.
    pub fn endpoint_models(
        &self,
        base_url: Option<&str>,
        api_key: Option<&str>,
        route: Option<&str>,
        headers: Option<Value>,
    ) -> Result<Value, HarnessError> {
        let headers = match headers {
            Some(value) => Some(serde_json::to_string(&value).map_err(|e| {
                HarnessError::transport(format!("headers not serializable: {}", e))
            })?),
            None => None,
        };
        let query = query_string(&[
            ("baseURL", base_url.map(str::to_string)),
            ("apiKey", api_key.map(str::to_string)),
            ("route", route.map(str::to_string)),
            ("headers", headers),
        ]);
        self.request("GET", "/api/endpoint/models", &query, Body::Empty)
    }
}

/// Parse a JSON document, returning `Null` for empty or malformed bodies
/// (mirrors the TS `JSON.parse` try/catch).
fn parse_json(text: &str) -> Value {
    if text.trim().is_empty() {
        return Value::Null;
    }
    serde_json::from_str(text).unwrap_or(Value::Null)
}

/// Lock a mutex, surviving poisoning (a panicking callback must not poison
/// the stream's shared state).
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

// ---------------------------------------------------------------------------
// Stream
// ---------------------------------------------------------------------------

type FrameCallback = Arc<dyn Fn(&Value) + Send + Sync>;

const READER_POLL: Duration = Duration::from_millis(200);
const WAIT_POLL: Duration = Duration::from_millis(10);

/// WebSocket stream client for the harness service (CONTRACT.md §3).
///
/// A background reader thread feeds an mpsc channel and a shared history
/// buffer. Frames are JSON objects discriminated by their `type` field;
/// malformed JSON frames are ignored.
pub struct HarnessStream {
    /// The URL this stream is connected to.
    pub url: String,
    outbound: mpsc::Sender<Message>,
    frame_rx: Mutex<Receiver<Value>>,
    history: Arc<Mutex<Vec<Value>>>,
    callbacks: Arc<Mutex<Vec<(u64, FrameCallback)>>>,
    next_callback_id: AtomicU64,
    closed: Arc<AtomicBool>,
}

impl HarnessStream {
    /// Connect with the default 10 s connect/handshake timeout.
    pub fn connect(url: &str) -> Result<HarnessStream, HarnessError> {
        Self::connect_with_timeout(url, Duration::from_secs(10))
    }

    /// Connect with an explicit connect/handshake timeout.
    pub fn connect_with_timeout(
        url: &str,
        timeout: Duration,
    ) -> Result<HarnessStream, HarnessError> {
        let (host, port) = parse_ws_url(url)?;
        let deadline = Instant::now() + timeout;
        let mut last_err = None;
        let mut stream = None;
        let addrs: Vec<_> = (host.as_str(), port)
            .to_socket_addrs()
            .map_err(|e| HarnessError::transport(format!("websocket connect failed: {}", e)))?
            .collect();
        for addr in addrs {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                break;
            }
            match std::net::TcpStream::connect_timeout(&addr, remaining) {
                Ok(tcp) => {
                    stream = Some(tcp);
                    break;
                }
                Err(e) => last_err = Some(e),
            }
        }
        let tcp = match stream {
            Some(tcp) => tcp,
            None => {
                return Err(match last_err {
                    Some(e) if Instant::now() >= deadline => {
                        HarnessError::transport(format!("websocket connect timeout: {}", e))
                    }
                    Some(e) => HarnessError::transport(format!("websocket connect failed: {}", e)),
                    None => HarnessError::transport("websocket connect timeout"),
                })
            }
        };
        tcp.set_nodelay(true).ok();
        // Generous read timeout during the handshake; dropped to the polling
        // window afterwards so `wait_for` can implement deadlines.
        tcp.set_read_timeout(Some(timeout.max(READER_POLL))).ok();
        tcp.set_write_timeout(Some(timeout.max(READER_POLL))).ok();

        let (ws, _response) = tungstenite::client::client(url, tcp)
            .map_err(|e| HarnessError::transport(format!("websocket connect failed: {}", e)))?;
        let tcp = ws.get_ref();
        tcp.set_read_timeout(Some(READER_POLL)).ok();
        tcp.set_write_timeout(Some(Duration::from_secs(30))).ok();

        let (outbound, outbound_rx) = mpsc::channel::<Message>();
        let (frame_tx, frame_rx) = mpsc::channel::<Value>();
        let history = Arc::new(Mutex::new(Vec::new()));
        let callbacks = Arc::new(Mutex::new(Vec::new()));
        let closed = Arc::new(AtomicBool::new(false));

        let reader_url = url.to_string();
        {
            let history = Arc::clone(&history);
            let callbacks = Arc::clone(&callbacks);
            let closed = Arc::clone(&closed);
            std::thread::Builder::new()
                .name(format!("harness-stream-reader <{}>", reader_url))
                .spawn(move || {
                    reader_loop(ws, outbound_rx, frame_tx, history, callbacks, closed);
                })
                .map_err(|e| {
                    HarnessError::transport(format!("websocket reader spawn failed: {}", e))
                })?;
        }

        Ok(HarnessStream {
            url: url.to_string(),
            outbound,
            frame_rx: Mutex::new(frame_rx),
            history,
            callbacks,
            next_callback_id: AtomicU64::new(0),
            closed,
        })
    }

    /// Snapshot of the frames received so far (re-read after awaits).
    pub fn frames(&self) -> Vec<Value> {
        lock(&self.history).clone()
    }

    /// Whether the stream has been closed (locally or by the peer).
    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::SeqCst)
    }

    /// Subscribe to every frame (buffered history is NOT replayed); returns
    /// an unsubscribe closure.
    pub fn on_frame<F: Fn(&Value) + Send + Sync + 'static>(
        &self,
        callback: F,
    ) -> Box<dyn FnOnce() + Send> {
        let id = self.next_callback_id.fetch_add(1, Ordering::SeqCst);
        lock(&self.callbacks).push((id, Arc::new(callback)));
        let callbacks = Arc::clone(&self.callbacks);
        Box::new(move || {
            lock(&callbacks).retain(|(cid, _)| *cid != id);
        })
    }

    /// Resolve with the first frame (from `from_index`, default 0) matching
    /// the predicate, scanning buffered frames first, or fail on timeout.
    pub fn wait_for<P: Fn(&Value) -> bool>(
        &self,
        predicate: P,
        timeout: Duration,
        from_index: usize,
    ) -> Result<Value, HarnessError> {
        {
            let history = lock(&self.history);
            for frame in history.iter().skip(from_index) {
                if predicate(frame) {
                    return Ok(frame.clone());
                }
            }
        }
        let deadline = Instant::now() + timeout;
        loop {
            match lock(&self.frame_rx).try_recv() {
                Ok(frame) => {
                    if predicate(&frame) {
                        return Ok(frame);
                    }
                }
                Err(TryRecvError::Empty) => {
                    if Instant::now() >= deadline {
                        return Err(HarnessError::transport(format!(
                            "waitFor timeout after {}ms",
                            timeout.as_millis()
                        )));
                    }
                    std::thread::sleep(WAIT_POLL);
                }
                Err(TryRecvError::Disconnected) => {
                    return Err(HarnessError::transport("websocket closed"));
                }
            }
            if Instant::now() >= deadline {
                return Err(HarnessError::transport(format!(
                    "waitFor timeout after {}ms",
                    timeout.as_millis()
                )));
            }
        }
    }

    /// Send `{"type":"ping"}` and resolve on the next pong (capturing the
    /// history length before sending, so a stale pong never satisfies it).
    pub fn ping(&self, timeout: Duration) -> Result<(), HarnessError> {
        let from_index = self.frames().len();
        self.send_frame(&serde_json::json!({ "type": "ping" }))?;
        self.wait_for(
            |frame| frame.get("type").and_then(Value::as_str) == Some("pong"),
            timeout,
            from_index,
        )?;
        Ok(())
    }

    /// Send a JSON frame to the service.
    pub fn send_frame(&self, frame: &Value) -> Result<(), HarnessError> {
        let text = serde_json::to_string(frame)
            .map_err(|e| HarnessError::transport(format!("frame not serializable: {}", e)))?;
        self.outbound
            .send(Message::text(text))
            .map_err(|_| HarnessError::transport("websocket closed"))
    }

    /// Close the stream (idempotent).
    pub fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        let _ = self.outbound.send(Message::Close(None));
    }
}

impl Drop for HarnessStream {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::SeqCst);
        let _ = self.outbound.send(Message::Close(None));
    }
}

fn finish(closed: &AtomicBool) {
    closed.store(true, Ordering::SeqCst);
}

/// Background reader: drains pending outbound messages, then polls the
/// socket. The 200 ms read timeout turns every read into a yield so the
/// deadline logic in `wait_for` works.
fn reader_loop(
    mut ws: WebSocket<std::net::TcpStream>,
    outbound: Receiver<Message>,
    frame_tx: std::sync::mpsc::Sender<Value>,
    history: Arc<Mutex<Vec<Value>>>,
    callbacks: Arc<Mutex<Vec<(u64, FrameCallback)>>>,
    closed: Arc<AtomicBool>,
) {
    loop {
        loop {
            match outbound.try_recv() {
                Ok(Message::Close(_)) => {
                    let _ = ws.send(Message::Close(None));
                    let _ = ws.flush();
                    return finish(&closed);
                }
                Ok(message) => {
                    if ws.send(message).is_err() {
                        return finish(&closed);
                    }
                    let _ = ws.flush();
                }
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => {
                    let _ = ws.close(None);
                    let _ = ws.flush();
                    return finish(&closed);
                }
            }
        }
        match ws.read() {
            Ok(message) => {
                let text = match message {
                    Message::Text(text) => Some(text.to_string()),
                    Message::Binary(bytes) => Some(String::from_utf8_lossy(&bytes).into_owned()),
                    Message::Close(_) => {
                        let _ = ws.close(None);
                        let _ = ws.flush();
                        return finish(&closed);
                    }
                    _ => None,
                };
                let Some(text) = text else { continue };
                // Ignore malformed frames, mirroring the host.
                let Ok(frame) = serde_json::from_str::<Value>(&text) else {
                    continue;
                };
                lock(&history).push(frame.clone());
                {
                    let callbacks = lock(&callbacks);
                    for (_, callback) in callbacks.iter() {
                        callback(&frame);
                    }
                }
                if frame_tx.send(frame).is_err() {
                    return finish(&closed);
                }
            }
            Err(WsError::Io(ref e))
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut => {}
            Err(_) => return finish(&closed),
        }
    }
}

/// Parse `ws://host[:port][/path]`; `wss` is unsupported (no TLS in this
/// dependency tree — the service binds to loopback).
fn parse_ws_url(url: &str) -> Result<(String, u16), HarnessError> {
    let rest = url
        .strip_prefix("ws://")
        .ok_or_else(|| HarnessError::transport(format!("websocket url invalid: {}", url)))?;
    let authority = rest.split(['/', '?']).next().unwrap_or(rest);
    if authority.is_empty() {
        return Err(HarnessError::transport(format!(
            "websocket url invalid: {}",
            url
        )));
    }
    let (host, port) = match authority.rsplit_once(':') {
        Some((host, port)) => {
            let port: u16 = port
                .parse()
                .map_err(|_| HarnessError::transport(format!("websocket url invalid: {}", url)))?;
            (host.to_string(), port)
        }
        None => (authority.to_string(), 80),
    };
    Ok((host, port))
}
