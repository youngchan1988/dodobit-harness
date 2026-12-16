//! The public facade: typed methods over the harness wasm core.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;

use serde_json::{json, Value};

use crate::errors::HarnessError;
use crate::runtime::attachments;
use crate::runtime::host::{self, Command, HostOptions, HostThread, Inner};
use crate::types::*;

/// Options for [`HarnessBackend::start`].
pub struct HarnessOptions {
    /// Session JSONL files, attachments and the writable skill root live here.
    pub data_dir: PathBuf,
    /// Override the bundled core (`vendor/harness.wasm`).
    pub wasm_path: Option<PathBuf>,
    /// Initial harness config (route, compaction threshold, boot manifests).
    pub config: HarnessConfig,
    /// Pause before each mock LLM answer, so embedders can observe mid-turn events.
    pub mock_delay_ms: u64,
    /// How long boot may take before `start` fails (default 30 s).
    pub boot_timeout_ms: u64,
    /// Worker log sink (wasm console output and lifecycle logs).
    pub logger: Option<Arc<dyn Fn(&str) + Send + Sync>>,
    /// OpenAI-mode retry and deadline knobs.
    pub max_llm_retries: u32,
    pub llm_retry_base_ms: u64,
    pub llm_timeout_ms: u64,
}

impl Default for HarnessOptions {
    fn default() -> Self {
        Self {
            data_dir: std::env::temp_dir().join("dodobit-harness"),
            wasm_path: None,
            config: HarnessConfig::default(),
            mock_delay_ms: 0,
            boot_timeout_ms: host::DEFAULT_BOOT_TIMEOUT_MS,
            logger: None,
            max_llm_retries: env_u32("DODOBIT_LLM_MAX_RETRIES", 3),
            llm_retry_base_ms: env_u64("DODOBIT_LLM_RETRY_BASE_MS", 500),
            llm_timeout_ms: env_u64("DODOBIT_LLM_TIMEOUT_MS", 300_000),
        }
    }
}

enum SubKind {
    Event(u64),
    Decision,
}

/// Handle returned by `on_event`/`on_decision`; dropping it unsubscribes.
pub struct Subscription {
    inner: Arc<Inner>,
    kind: SubKind,
}

impl Drop for Subscription {
    fn drop(&mut self) {
        match self.kind {
            SubKind::Event(id) => {
                self.inner
                    .event_listeners
                    .lock()
                    .unwrap()
                    .retain(|(listener_id, _)| *listener_id != id);
            }
            SubKind::Decision => {
                *self.inner.decision_handler.lock().unwrap() = None;
            }
        }
    }
}

/// An embedded harness instance: one wasm store on one host thread.
pub struct HarnessBackend {
    inner: Arc<Inner>,
    data_dir: PathBuf,
    host: Mutex<Option<HostThread>>,
    receipts: Mutex<HashMap<String, AttachmentRef>>,
    receipt_seq: AtomicU64,
}

impl HarnessBackend {
    /// Boots the core and runs `abi_init`.
    pub fn start(options: HarnessOptions) -> Result<Self, HarnessError> {
        let data_dir = options.data_dir.clone();
        let host_thread = host::spawn_host(HostOptions {
            data_dir: data_dir.clone(),
            wasm_path: options.wasm_path.clone(),
            config: options.config,
            mock_delay_ms: options.mock_delay_ms,
            boot_timeout_ms: options.boot_timeout_ms,
            logger: options.logger,
            max_llm_retries: options.max_llm_retries,
            llm_retry_base_ms: options.llm_retry_base_ms,
            llm_timeout_ms: options.llm_timeout_ms,
        })?;
        let inner = host_thread.inner.clone();
        Ok(Self {
            inner,
            data_dir,
            host: Mutex::new(Some(host_thread)),
            receipts: Mutex::new(HashMap::new()),
            receipt_seq: AtomicU64::new(0),
        })
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    /// Last status snapshot pushed after a call (no round trip).
    pub fn last_status(&self) -> Option<StatusInfo> {
        self.inner.status.lock().unwrap().clone()
    }

    /// Start config plus every `set_llm_config` patch.
    pub fn config(&self) -> HarnessConfig {
        self.inner.config.lock().unwrap().clone()
    }

    pub fn status(&self) -> Result<StatusInfo, HarnessError> {
        let value = self.call("abi_status", &[String::new()])?;
        Ok(serde_json::from_value(value)?)
    }

    pub fn set_llm_config(&self, patch: Value) -> Result<Value, HarnessError> {
        self.config_command(patch)
    }

    pub fn set_approval_policy(&self, policy: &str) -> Result<Value, HarnessError> {
        self.call(
            "abi_set_approval_policy",
            &[json!({ "policy": policy }).to_string()],
        )
    }

    pub fn set_tool_mode(&self, session_id: &str, mode: &str) -> Result<Value, HarnessError> {
        self.call("abi_set_tool_mode", &[session_id.to_string(), mode.to_string()])
    }

    pub fn create_session(&self, cwd: Option<&str>) -> Result<CreateSessionResult, HarnessError> {
        let value = self.call("abi_create_session", &[cwd.unwrap_or("").to_string()])?;
        Ok(serde_json::from_value(value)?)
    }

    pub fn list_sessions(&self) -> Result<Vec<SessionMeta>, HarnessError> {
        let value = self.call("abi_list_sessions", &[String::new()])?;
        Ok(serde_json::from_value(value)?)
    }

    pub fn get_session_events(&self, session_id: &str) -> Result<Vec<HarnessEvent>, HarnessError> {
        let value = self.call("abi_get_session", &[session_id.to_string()])?;
        Ok(serde_json::from_value(value)?)
    }

    pub fn send_message(&self, session_id: &str, text: &str) -> Result<TurnResult, HarnessError> {
        let value = self.call("abi_send_message", &[session_id.to_string(), text.to_string()])?;
        Ok(serde_json::from_value(value)?)
    }

    /// Multi-part entry. Receipt ids resolve into durable attachment refs
    /// before the call; `text` rides as the leading text part.
    pub fn send_message_parts(
        &self,
        session_id: &str,
        text: &str,
        parts: &[SendPart],
    ) -> Result<TurnResult, HarnessError> {
        let mut blocks: Vec<Value> = Vec::new();
        if !text.is_empty() {
            blocks.push(json!({ "type": "text", "text": text }));
        }
        for part in parts {
            match part {
                SendPart::Text { text } => blocks.push(json!({ "type": "text", "text": text })),
                SendPart::Image { receipt_id } => {
                    let reference = self.receipt(receipt_id)?;
                    blocks.push(json!({ "type": "image", "attachment": reference }));
                }
                SendPart::File { receipt_id } => {
                    let reference = self.receipt(receipt_id)?;
                    blocks.push(json!({ "type": "file", "attachment": reference }));
                }
            }
        }
        if blocks.is_empty() {
            return Err(HarnessError::new("parts must not be empty"));
        }
        let value = self.call(
            "abi_send_message_parts",
            &[session_id.to_string(), Value::Array(blocks).to_string()],
        )?;
        Ok(serde_json::from_value(value)?)
    }

    /// Stores bytes content-addressed and registers an in-memory receipt
    /// (valid until close). With `media_type` the upload is staged as an
    /// image; otherwise it is a verbatim file.
    pub fn upload_file(
        &self,
        bytes: &[u8],
        name: &str,
        media_type: Option<&str>,
    ) -> Result<UploadResult, HarnessError> {
        let reference = match media_type {
            Some(media_type) => {
                attachments::store_image(&self.data_dir, bytes, Some(name), Some(media_type))
                    .map_err(HarnessError::new)?
            }
            None => {
                let (reference, _path) = attachments::store_file(&self.data_dir, bytes, name)
                    .map_err(HarnessError::new)?;
                reference
            }
        };
        let seq = self.receipt_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let receipt_id = format!("r{seq}");
        self.receipts
            .lock()
            .unwrap()
            .insert(receipt_id.clone(), reference.clone());
        Ok(UploadResult { receipt_id, attachment: reference })
    }

    /// Reads stored attachment bytes back (id, plus `name` to pick one of
    /// several file names).
    pub fn get_attachment(
        &self,
        attachment_id: &str,
        name: Option<&str>,
    ) -> Result<Vec<u8>, HarnessError> {
        let path = attachments::resolve_attachment_path(&self.data_dir, attachment_id, name)
            .ok_or_else(|| HarnessError::new(format!("no such attachment: {attachment_id}")))?;
        std::fs::read(path)
            .map_err(|_| HarnessError::new(format!("no such attachment: {attachment_id}")))
    }

    /// File-reference candidates for the `@` menu under the session cwd.
    pub fn list_references(
        &self,
        session_id: Option<&str>,
        query: &str,
    ) -> Result<Vec<ReferenceCandidate>, HarnessError> {
        let cwd = match session_id {
            Some(id) => self
                .list_sessions()?
                .into_iter()
                .find(|session| session.id == id)
                .and_then(|session| session.cwd)
                .unwrap_or_default(),
            None => String::new(),
        };
        if cwd.is_empty() {
            return Ok(Vec::new());
        }
        let sender = self
            .inner
            .command_tx
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| HarnessError::new("backend closed"))?;
        let (reply_tx, reply_rx) = mpsc::channel();
        sender
            .send(Command::References { cwd, query: query.to_string(), reply: reply_tx })
            .map_err(|_| HarnessError::new("backend closed"))?;
        reply_rx
            .recv()
            .map_err(|_| HarnessError::new("backend closed"))
    }

    fn receipt(&self, receipt_id: &str) -> Result<AttachmentRef, HarnessError> {
        self.receipts
            .lock()
            .unwrap()
            .get(receipt_id)
            .cloned()
            .ok_or_else(|| HarnessError::new(format!("unknown receipt: {receipt_id}")))
    }

    pub fn rename_session(&self, session_id: &str, title: &str) -> Result<Value, HarnessError> {
        self.call(
            "abi_rename_session",
            &[session_id.to_string(), title.to_string()],
        )
    }

    pub fn delete_session(&self, session_id: &str) -> Result<Value, HarnessError> {
        self.call("abi_delete_session", &[session_id.to_string()])
    }

    pub fn fork_session(&self, session_id: &str, boundary: Option<u64>) -> Result<ForkResult, HarnessError> {
        let value = self.call(
            "abi_fork_session",
            &[
                session_id.to_string(),
                boundary.map(|b| b.to_string()).unwrap_or_default(),
            ],
        )?;
        Ok(serde_json::from_value(value)?)
    }

    pub fn compact_session(&self, session_id: &str) -> Result<Value, HarnessError> {
        self.call("abi_compact_session", &[session_id.to_string()])
    }

    pub fn list_skills(&self, session_id: Option<&str>) -> Result<Vec<SkillEntry>, HarnessError> {
        let value = self.call("abi_list_skills", &[session_id.unwrap_or("").to_string()])?;
        Ok(serde_json::from_value(value)?)
    }

    /// Registers an event listener; the returned handle unsubscribes on drop.
    pub fn on_event<F>(&self, listener: F) -> Subscription
    where
        F: Fn(EmitFrame) + Send + Sync + 'static,
    {
        let id = self.inner.next_listener_id.fetch_add(1, Ordering::SeqCst);
        self.inner
            .event_listeners
            .lock()
            .unwrap()
            .push((id, Arc::new(listener)));
        Subscription { inner: self.inner.clone(), kind: SubKind::Event(id) }
    }

    /// Registers the approval/question handler (one at a time).
    pub fn on_decision<F>(&self, handler: F) -> Subscription
    where
        F: Fn(DecisionRequest) -> DecisionAnswer + Send + Sync + 'static,
    {
        *self.inner.decision_handler.lock().unwrap() = Some(Arc::new(handler));
        Subscription { inner: self.inner.clone(), kind: SubKind::Decision }
    }

    /// Sets the cancel flag the LLM seam checks at its next dispatch boundary.
    pub fn cancel(&self) {
        self.inner.cancelled.store(true, Ordering::SeqCst);
    }

    /// Stops the backend. In-flight calls keep running on the host thread; the
    /// thread is detached after a grace period rather than waited on forever.
    pub fn close(&self) {
        if self.inner.closed.swap(true, Ordering::SeqCst) {
            return;
        }
        self.inner.cancelled.store(true, Ordering::SeqCst);
        let Some(mut host) = self.host.lock().unwrap().take() else {
            return;
        };
        let sender = self.inner.command_tx.lock().unwrap().take();
        if let Some(sender) = sender {
            let (reply_tx, reply_rx) = mpsc::channel();
            let _ = sender.send(Command::Shutdown { reply: reply_tx });
            let _ = reply_rx.recv_timeout(Duration::from_secs(5));
        }
        let finished = host.done.recv_timeout(Duration::from_secs(5)).is_ok();
        if let Some(handle) = host.handle.take() {
            if finished {
                let _ = handle.join();
            }
        }
    }

    fn call(&self, function: &str, args: &[String]) -> Result<Value, HarnessError> {
        if self.inner.closed.load(Ordering::SeqCst) {
            return Err(HarnessError::new("backend closed"));
        }
        let _guard = self.inner.call_lock.lock().unwrap();
        let sender = self
            .inner
            .command_tx
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| HarnessError::new("backend closed"))?;
        let (reply_tx, reply_rx) = mpsc::channel();
        sender
            .send(Command::Call { function: function.to_string(), args: args.to_vec(), reply: reply_tx })
            .map_err(|_| HarnessError::new("backend closed"))?;
        reply_rx
            .recv()
            .map_err(|_| HarnessError::new("backend closed"))?
    }

    fn config_command(&self, patch: Value) -> Result<Value, HarnessError> {
        if self.inner.closed.load(Ordering::SeqCst) {
            return Err(HarnessError::new("backend closed"));
        }
        let _guard = self.inner.call_lock.lock().unwrap();
        let sender = self
            .inner
            .command_tx
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| HarnessError::new("backend closed"))?;
        let (reply_tx, reply_rx) = mpsc::channel();
        sender
            .send(Command::Config { patch, reply: reply_tx })
            .map_err(|_| HarnessError::new("backend closed"))?;
        reply_rx
            .recv()
            .map_err(|_| HarnessError::new("backend closed"))?
    }
}

fn env_u32(name: &str, fallback: u32) -> u32 {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(fallback)
}

fn env_u64(name: &str, fallback: u64) -> u64 {
    std::env::var(name).ok().and_then(|value| value.parse().ok()).unwrap_or(fallback)
}
