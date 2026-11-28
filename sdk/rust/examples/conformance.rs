//! Conformance runner (sdk/CONTRACT.md §4): drives a live harness host (mock
//! LLM) through the shared scenario, mirroring `sdk/typescript/conformance.ts`
//! step-for-step. Env: HARNESS_SERVICE_URL.

use std::fs;
use std::process;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use harness_client::{HarnessClient, HarnessError, HarnessStream, UploadOptions};
use serde_json::{json, Value};

fn main() {
    let base_url = match std::env::var("HARNESS_SERVICE_URL") {
        Ok(url) => url,
        Err(_) => {
            eprintln!("HARNESS_SERVICE_URL is required (e.g. http://127.0.0.1:31080)");
            process::exit(2);
        }
    };

    let failures: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let client = HarnessClient::new(&base_url);

    let assert = |condition: bool, message: &str| {
        if condition {
            println!("ok: {}", message);
        } else {
            failures.lock().unwrap().push(message.to_string());
            eprintln!("FAIL: {}", message);
        }
    };

    // An unexpected adapter error aborts the run (mirrors the TS runner, where
    // an unhandled throw crashes with a non-zero exit and a message on stderr).
    fn must(result: Result<Value, HarnessError>, step: &str) -> Value {
        match result {
            Ok(value) => value,
            Err(error) => {
                eprintln!("FAIL: unexpected adapter error in {}: {}", step, error);
                process::exit(1);
            }
        }
    }

    fn must_vec(result: Result<Vec<Value>, HarnessError>, step: &str) -> Vec<Value> {
        match result {
            Ok(value) => value,
            Err(error) => {
                eprintln!("FAIL: unexpected adapter error in {}: {}", step, error);
                process::exit(1);
            }
        }
    }

    fn must_bytes(result: Result<Vec<u8>, HarnessError>, step: &str) -> Vec<u8> {
        match result {
            Ok(bytes) => bytes,
            Err(error) => {
                eprintln!("FAIL: unexpected adapter error in {}: {}", step, error);
                process::exit(1);
            }
        }
    }

    fn frame_text(frame: &Value) -> String {
        serde_json::to_string(frame).unwrap_or_default()
    }

    /// `String(frame['id'])` equivalent: decision ids arrive as JSON numbers.
    fn id_string(value: &Value) -> String {
        match value.get("id") {
            Some(Value::String(text)) => text.clone(),
            Some(Value::Number(number)) => number.to_string(),
            _ => String::new(),
        }
    }

    fn frame_type(frame: &Value) -> &str {
        frame.get("type").and_then(Value::as_str).unwrap_or("")
    }

    /// The inner event kind of a session-event frame or a durable event
    /// (`event.type ?? event.eventType` in the TS runner).
    fn event_kind(value: &Value) -> String {
        let event = value.get("event").unwrap_or(value);
        event
            .get("type")
            .or_else(|| event.get("eventType"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    }

    let is_session_event = |frame: &Value, session_id: &str, kind: &str| {
        frame_type(frame) == "session-event"
            && frame.get("sessionId").and_then(Value::as_str) == Some(session_id)
            && event_kind(frame) == kind
    };

    // 1. health + status (health() returns the unwrapped status fields)
    let health = must(client.health(), "health");
    let sessions_ok = health
        .get("sessions")
        .and_then(Value::as_i64)
        .map(|sessions| sessions >= 0)
        .unwrap_or(false);
    assert(
        health.get("initialized") == Some(&Value::Bool(true)) && sessions_ok,
        &format!(
            "health reports the harness status ({})",
            frame_text(&health)
        ),
    );
    let status = must(client.status(), "status");
    assert(
        !frame_text(&status).is_empty(),
        "status answers with payload",
    );

    // 2. config + policy
    let config = must(client.get_config(), "config");
    assert(
        config.get("mode").and_then(Value::as_str) == Some("mock"),
        &format!(
            "config reports mock mode ({})",
            config.get("mode").and_then(Value::as_str).unwrap_or("?")
        ),
    );
    // Toggle the policy and land on "ask" — the decision steps below rely on
    // the approval gate being active.
    must(client.set_policy("ask"), "set policy ask");
    must(client.set_policy("never"), "set policy never");
    must(client.set_policy("ask"), "set policy ask");
    println!("ok: policy toggled ask → never → ask");

    // 3. websocket: hello + ping/pong
    let ws_url = format!("{}/ws", base_url.replacen("http", "ws", 1));
    let stream = match HarnessStream::connect(&ws_url) {
        Ok(stream) => stream,
        Err(error) => {
            eprintln!("FAIL: websocket connect failed: {}", error);
            process::exit(1);
        }
    };

    let run = || -> Result<(), HarnessError> {
        let hello = stream.wait_for(
            |frame| frame.get("type").and_then(Value::as_str) == Some("hello"),
            Duration::from_secs(5),
            0,
        )?;
        assert(
            hello.get("mode").and_then(Value::as_str) == Some("mock"),
            &format!("hello frame received ({})", frame_text(&hello)),
        );
        stream.ping(Duration::from_secs(5))?;
        println!("ok: ping answered with pong");

        // 4. session on a seeded workspace
        let workspace = std::env::temp_dir().join(format!(
            "dodobit-sdk-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        fs::create_dir_all(&workspace).expect("mkdtemp workspace");
        fs::write(workspace.join("notes.txt"), "hello world\nsecond line\n")
            .expect("seed notes.txt");
        let workspace_path = workspace.to_string_lossy().into_owned();
        let created = must(client.create_session(&workspace_path), "create session");
        let session_id = created
            .get("sessionId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        assert(
            !session_id.is_empty(),
            &format!("session created ({})", session_id),
        );

        // 5. message turn with live WS streaming
        must(
            client.send_message(&session_id, "你好 adapter"),
            "send message",
        );
        stream.wait_for(
            |frame| is_session_event(frame, &session_id, "turn/start"),
            Duration::from_secs(8),
            0,
        )?;
        let assistant = stream.wait_for(
            |frame| {
                is_session_event(frame, &session_id, "assistant/message")
                    && frame_text(frame).contains("echo: 你好 adapter")
            },
            Duration::from_secs(8),
            0,
        )?;
        assert(
            frame_text(&assistant).contains("你好 adapter"),
            "assistant echo streamed over WS",
        );
        stream.wait_for(
            |frame| is_session_event(frame, &session_id, "turn/end"),
            Duration::from_secs(8),
            0,
        )?;
        println!("ok: turn lifecycle streamed (turn/start → assistant/message → turn/end)");
        let events = must_vec(client.get_session_events(&session_id), "session events");
        let event_types: Vec<String> = events.iter().map(event_kind).collect();
        assert(
            event_types.iter().any(|kind| kind == "user/message")
                && event_types.iter().any(|kind| kind == "assistant/message"),
            &format!("durable events recorded ({})", event_types.join(",")),
        );

        // 6. uploads + parts + attachment read-back
        let tiny_png: &[u8] = &[
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
            0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00,
            0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78,
            0xDA, 0x63, 0xFC, 0xCF, 0xC0, 0x50, 0x0F, 0x00, 0x04, 0x85, 0x01, 0x80, 0x84, 0xA9,
            0x8C, 0x21, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
        ];
        let file_receipt = must(
            client.upload_file(
                "attachment file body".as_bytes(),
                "notes-upload.txt",
                UploadOptions {
                    session_id: Some(&session_id),
                    media_type: None,
                },
            ),
            "upload file",
        );
        let image_receipt = must(
            client.upload_file(
                tiny_png,
                "pixel.png",
                UploadOptions {
                    session_id: Some(&session_id),
                    media_type: Some("image/png"),
                },
            ),
            "upload image",
        );
        let file_ref = file_receipt
            .get("attachment")
            .cloned()
            .unwrap_or(Value::Null);
        let image_ref = image_receipt
            .get("attachment")
            .cloned()
            .unwrap_or(Value::Null);
        assert(
            file_receipt
                .get("receiptId")
                .map(Value::is_string)
                .unwrap_or(false)
                && file_ref.get("name").and_then(Value::as_str) == Some("notes-upload.txt"),
            &format!("file upload receipt ({})", frame_text(&file_receipt)),
        );
        assert(
            image_ref.get("mediaType").and_then(Value::as_str) == Some("image/png"),
            &format!(
                "image upload staged as png ({})",
                frame_text(&image_receipt)
            ),
        );
        must(
            client.send_message_parts(
                &session_id,
                "看这张图",
                json!([
                    { "type": "text", "text": "看这张图" },
                    { "type": "image", "receiptId": image_receipt["receiptId"].clone() },
                    { "type": "file", "receiptId": file_receipt["receiptId"].clone() },
                ]),
            ),
            "send message parts",
        );
        stream.wait_for(
            |frame| is_session_event(frame, &session_id, "turn/end"),
            Duration::from_secs(8),
            0,
        )?;
        let parts_events = must_vec(client.get_session_events(&session_id), "parts events");
        let image_attachment_id = image_ref
            .get("attachmentId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let user_parts = parts_events.iter().find(|event| {
            event.get("type").and_then(Value::as_str) == Some("user/message")
                && frame_text(event).contains(&image_attachment_id)
        });
        assert(
            user_parts
                .map(|event| frame_text(event).contains("notes-upload.txt"))
                .unwrap_or(false),
            "durable parts event carries both attachment refs",
        );
        let round_trip = must_bytes(
            client.get_attachment(&image_attachment_id),
            "attachment read-back",
        );
        assert(
            round_trip.as_slice() == tiny_png,
            "attachment read-back round-trips the bytes",
        );

        // 7. rename reflected in the listing + session/title frame
        must(
            client.rename_session(&session_id, "适配器会话"),
            "rename session",
        );
        let listed = must_vec(client.list_sessions(), "list sessions");
        let renamed_row = listed
            .iter()
            .find(|session| session.get("id").and_then(Value::as_str) == Some(session_id.as_str()));
        assert(
            renamed_row
                .map(|session| session.get("title").and_then(Value::as_str) == Some("适配器会话"))
                .unwrap_or(false),
            &format!(
                "listing shows the renamed title ({})",
                renamed_row.map(frame_text).unwrap_or_default()
            ),
        );
        stream.wait_for(
            |frame| frame_type(frame) == "session-event" && event_kind(frame) == "session/title",
            Duration::from_secs(8),
            0,
        )?;
        println!("ok: rename streamed as session/title");

        // 8. tool mode — the presentation is a per-session composition choice,
        // so switching back on the same session refuses; a fresh session takes
        // native.
        must(
            client.set_tool_mode(&session_id, "ptc"),
            "set tool mode ptc",
        );
        let native_session = must(client.create_session(""), "fresh native session");
        let native_session_id = native_session
            .get("sessionId")
            .and_then(Value::as_str)
            .unwrap_or("");
        must(
            client.set_tool_mode(native_session_id, "native"),
            "fresh session takes native",
        );
        println!("ok: tool-mode ptc set; a fresh session takes native");

        // 9. references
        let all_refs = must_vec(
            client.list_references(Some(&session_id), ""),
            "list references",
        );
        let ref_paths: Vec<String> = all_refs
            .iter()
            .map(|reference| {
                reference
                    .get("path")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string()
            })
            .collect();
        assert(
            ref_paths.iter().any(|path| path == "notes.txt"),
            &format!("references list the seeded file ({})", ref_paths.join(",")),
        );
        let filtered = must_vec(
            client.list_references(Some(&session_id), "notes"),
            "filter references",
        );
        assert(
            !filtered.is_empty()
                && filtered.iter().all(|reference| {
                    reference
                        .get("path")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .contains("notes")
                }),
            &format!(
                "reference query filters ({})",
                frame_text(&Value::Array(filtered.clone()))
            ),
        );

        // 10. skills: create → catalog → delete
        let created_skill = must(
            client.create_skill(json!({
                "name": "sdk-greeter",
                "description": "Says hello from the sdk conformance run",
            })),
            "create skill",
        );
        assert(
            created_skill.get("ok") != Some(&Value::Bool(false)),
            &format!("skill created ({})", frame_text(&created_skill)),
        );
        let catalog = must_vec(client.list_skills(Some(&session_id)), "list skills");
        assert(
            catalog
                .iter()
                .any(|skill| skill.get("name").and_then(Value::as_str) == Some("sdk-greeter")),
            "created skill appears in the catalog",
        );
        let managed = must(client.list_managed_skills(), "managed skills");
        assert(
            frame_text(&managed).contains("sdk-greeter"),
            "managed browse list sees the skill",
        );
        must(client.delete_skill("sdk-greeter"), "delete skill");
        let catalog_after = must_vec(client.list_skills(Some(&session_id)), "skills after delete");
        assert(
            !catalog_after
                .iter()
                .any(|skill| skill.get("name").and_then(Value::as_str) == Some("sdk-greeter")),
            "deleted skill leaves the catalog",
        );

        // 11. workspaces — a session joins a workspace account at creation time
        // (same cwd), so the workspace must exist before the member session.
        let workspace_created = must(client.create_workspace(&workspace_path), "create workspace");
        let workspace_id = workspace_created
            .pointer("/workspace/id")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        assert(
            !workspace_id.is_empty(),
            &format!("workspace created ({})", frame_text(&workspace_created)),
        );
        must(
            client.rename_workspace(&workspace_id, "SDK 工作区"),
            "rename workspace",
        );
        let member_session = must(client.create_session(&workspace_path), "member session");
        let member_session_id = member_session
            .get("sessionId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        must(
            client.insert_session_before(&workspace_id, &member_session_id, None),
            "insert session before",
        );
        must(
            client.reorder_workspace(&workspace_id, None),
            "reorder workspace",
        );
        let workspaces = must(client.list_workspaces(), "list workspaces");
        let workspaces_json = frame_text(&workspaces);
        assert(
            workspaces_json.contains("SDK 工作区") && workspaces_json.contains(&member_session_id),
            "workspace rename + session membership visible in the listing",
        );
        must(client.delete_workspace(&workspace_id), "delete workspace");
        println!("ok: workspace lifecycle complete");

        // 12. fork
        let forked = must(client.fork_session(&session_id, None), "fork session");
        let child_id = forked
            .get("sessionId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        assert(
            !child_id.is_empty() && child_id != session_id,
            &format!("session forked ({})", child_id),
        );
        let child_events = must_vec(client.get_session_events(&child_id), "child events");
        assert(
            child_events
                .iter()
                .any(|event| event.get("type").and_then(Value::as_str) == Some("user/message")),
            "forked child inherits the conversation prefix",
        );

        // 13. decisions: approval allow + reject. Runs on a fresh native-mode
        // session (the ptc presentation from step 8 never reaches host_echo).
        // Note decision-request frames carry no usable sessionId (""), so no
        // filtering.
        let decision_session = must(client.create_session(""), "decision session");
        let decision_id = decision_session
            .get("sessionId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let decision_cursor = || stream.frames().len();
        let next_decision = |from_index: usize| -> Result<Value, HarnessError> {
            stream.wait_for(
                |frame| frame_type(frame) == "decision-request",
                Duration::from_secs(15),
                from_index,
            )
        };

        let cursor = decision_cursor();
        let allow_client = client.clone();
        let allow_session = decision_id.clone();
        let allow_run =
            std::thread::spawn(move || allow_client.send_message(&allow_session, "/run 审批回声"));
        let approval = must(next_decision(cursor), "approval decision request");
        assert(
            approval.get("kind").and_then(Value::as_str) == Some("approval")
                && approval.pointer("/body/toolName").and_then(Value::as_str) == Some("host_echo"),
            &format!("approval decision requested ({})", frame_text(&approval)),
        );
        let approval_id = id_string(&approval);
        must(
            client.answer_decision(&approval_id, json!({ "action": "allow" })),
            "answer decision allow",
        );
        let allow_result = allow_run
            .join()
            .unwrap_or_else(|_| Err(HarnessError::transport("sendMessage thread panicked")));
        let allow_result = must(allow_result, "approved turn");
        assert(
            allow_result.get("ok") != Some(&Value::Bool(false)),
            &format!("approved turn completed ({})", frame_text(&allow_result)),
        );
        stream.wait_for(
            |frame| {
                is_session_event(frame, &decision_id, "assistant/message")
                    && frame_text(frame).contains("审批回声")
            },
            Duration::from_secs(8),
            0,
        )?;
        println!("ok: approval allow flow completed");

        let cursor = decision_cursor();
        let reject_client = client.clone();
        let reject_session = decision_id.clone();
        let reject_run = std::thread::spawn(move || {
            reject_client.send_message(&reject_session, "/run 不要通过")
        });
        let rejection = must(next_decision(cursor), "second approval request");
        assert(
            rejection.get("kind").and_then(Value::as_str) == Some("approval"),
            "second approval requested",
        );
        let rejection_id = id_string(&rejection);
        must(
            client.answer_decision(&rejection_id, json!({ "action": "reject" })),
            "answer decision reject",
        );
        let reject_result = reject_run
            .join()
            .unwrap_or_else(|_| Err(HarnessError::transport("sendMessage thread panicked")));
        let reject_result = must(reject_result, "rejected turn");
        assert(
            reject_result.get("ok") != Some(&Value::Bool(false)),
            "rejected turn still completes",
        );
        stream.wait_for(
            |frame| {
                is_session_event(frame, &decision_id, "assistant/message")
                    && frame_text(frame).contains("tool:")
            },
            Duration::from_secs(8),
            0,
        )?;
        println!("ok: approval reject flow completed");

        // 14. cancel mid-turn
        let cancelled_client = client.clone();
        let cancelled_session = decision_id.clone();
        let cancelled_run =
            std::thread::spawn(move || cancelled_client.send_message(&cancelled_session, "别跑完"));
        stream.wait_for(
            |frame| is_session_event(frame, &decision_id, "turn/start"),
            Duration::from_secs(8),
            0,
        )?;
        must(client.cancel_session(&decision_id), "cancel session");
        let cancelled_result = cancelled_run
            .join()
            .unwrap_or_else(|_| Err(HarnessError::transport("sendMessage thread panicked")));
        let cancelled_result = must(cancelled_result, "cancelled call");
        assert(
            cancelled_result.get("ok") != Some(&Value::Bool(false)),
            "cancelled call returns ok",
        );
        let cancel_events = must_vec(client.get_session_events(&decision_id), "cancel events");
        let last_turn_end = cancel_events
            .iter()
            .rev()
            .find(|event| event_kind(event) == "turn/end");
        assert(
            last_turn_end
                .map(|event| frame_text(event).contains("cancelled"))
                .unwrap_or(false),
            &format!(
                "cancelled turn surfaces the abort ({})",
                last_turn_end.map(frame_text).unwrap_or_default()
            ),
        );

        // 15. delete
        must(client.delete_session(&session_id), "delete session");
        let listed_after_delete = must_vec(client.list_sessions(), "list after delete");
        assert(
            !listed_after_delete.iter().any(|session| {
                session.get("id").and_then(Value::as_str) == Some(session_id.as_str())
            }),
            "deleted session gone from the listing",
        );
        stream.wait_for(
            |frame| {
                frame_type(frame) == "session-deleted"
                    && frame.get("sessionId").and_then(Value::as_str) == Some(session_id.as_str())
            },
            Duration::from_secs(5),
            0,
        )?;
        println!("ok: delete broadcast received");

        // 16. remaining listings
        // The TS runner asserts Array.isArray(listPlugins()); Vec<Value> makes
        // that hold by construction, so reaching here (must_vec did not exit)
        // is the check.
        let plugins = must_vec(client.list_plugins(None), "plugins listing");
        let _ = plugins;
        assert(true, "plugins listing ok");
        let mcp = must(client.list_mcp_servers(), "mcp listing");
        assert(
            mcp.get("servers").map(Value::is_array).unwrap_or(false),
            "mcp listing ok",
        );
        let market = must(client.list_market_indexes(None), "market indexes listing");
        assert(
            market.get("indexes").map(Value::is_array).unwrap_or(false),
            "market indexes listing ok",
        );
        println!("ok: plugin/mcp/market listings answer");

        // 17. providers + endpoint probe failure path
        let providers = must(client.list_providers(), "providers listing");
        assert(
            providers
                .get("providers")
                .map(Value::is_array)
                .unwrap_or(false),
            "providers listing ok",
        );
        must(
            client.update_providers(json!([
                { "op": "set", "route": "sdk-conformance", "profile": { "baseUrl": "https://sdk.example/v1" } },
            ])),
            "set provider profile",
        );
        let providers_after_set = must(client.list_providers(), "providers after set");
        assert(
            frame_text(&providers_after_set).contains("sdk-conformance"),
            "provider profile stored",
        );
        must(
            client.update_providers(json!([
                { "op": "unset", "route": "sdk-conformance" },
            ])),
            "unset provider profile",
        );
        let providers_after_unset = must(client.list_providers(), "providers after unset");
        assert(
            !frame_text(&providers_after_unset).contains("sdk-conformance"),
            "provider profile removed",
        );
        let probe_error = match client.endpoint_models(Some("http://127.0.0.1:1"), None, None, None)
        {
            Ok(_) => String::new(),
            Err(error) => error.message,
        };
        assert(
            probe_error.contains("could not reach"),
            &format!("unreachable endpoint probe fails ({})", probe_error),
        );
        println!("ok: providers + endpoint probe behavior verified");

        Ok(())
    };

    let result = run();
    stream.close();
    if let Err(error) = result {
        eprintln!("FAIL: unexpected adapter error: {}", error);
        process::exit(1);
    }

    let failures = failures.lock().unwrap();
    if !failures.is_empty() {
        eprintln!("\n{} conformance failure(s):", failures.len());
        for failure in failures.iter() {
            eprintln!(" - {}", failure);
        }
        process::exit(1);
    }
    println!("\nconformance: all checks passed");
}
