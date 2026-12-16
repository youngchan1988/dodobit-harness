// Full scenario against the wasm core (mock LLM), mirroring
// sdk/typescript-backend/conformance.ts. Run: cargo run --example conformance

use std::sync::{Arc, Mutex};
use std::time::Duration;

use harness_backend::{
    DecisionAnswer, EmitFrame, HarnessBackend, HarnessEvent, HarnessOptions,
    SendPart, Subscription,
};

struct Checks {
    checks: usize,
    failures: Vec<String>,
}

impl Checks {
    fn check(&mut self, condition: bool, label: &str) {
        if condition {
            self.checks += 1;
        } else {
            self.failures.push(label.to_string());
        }
    }
}

struct Collector {
    frames: Arc<Mutex<Vec<EmitFrame>>>,
    _sub: Subscription,
}

impl Collector {
    fn new(backend: &HarnessBackend) -> Self {
        let frames: Arc<Mutex<Vec<EmitFrame>>> = Arc::new(Mutex::new(Vec::new()));
        let sink = frames.clone();
        let sub = backend.on_event(move |frame| sink.lock().unwrap().push(frame));
        Self { frames, _sub: sub }
    }

    fn events(&self, session_id: &str) -> Vec<HarnessEvent> {
        self.frames
            .lock()
            .unwrap()
            .iter()
            .filter_map(|frame| match frame {
                EmitFrame::SessionEvent { session_id: id, event } if id == session_id => {
                    Some(event.clone())
                }
                _ => None,
            })
            .collect()
    }

    fn clear(&self) {
        self.frames.lock().unwrap().clear();
    }
}

fn png_1x1() -> Vec<u8> {
    let hex = "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489\
               0000000d49444154789c62000100000500010d0a2db40000000049454e44ae426082";
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect()
}

fn main() {
    let data_dir = std::env::temp_dir().join(format!("dodobit-rust-conformance-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&data_dir);
    let mut checks = Checks { checks: 0, failures: Vec::new() };

    let options = HarnessOptions {
        data_dir: data_dir.clone(),
        mock_delay_ms: 300,
        ..Default::default()
    };
    let backend = HarnessBackend::start(options).expect("boot");
    let collector = Collector::new(&backend);

    // 1. boot status
    let status = backend.status().unwrap();
    checks.check(status.initialized, "boot: initialized");
    checks.check(status.sessions == 0, "boot: no sessions");

    // 2. approval policy
    checks.check(backend.set_approval_policy("never").is_ok(), "policy: never");
    checks.check(backend.set_approval_policy("ask").is_ok(), "policy: ask");

    // 3. config swap
    backend
        .set_llm_config(serde_json::json!({"provider": "mock", "model": "mock-chat-2"}))
        .unwrap();
    checks.check(backend.status().unwrap().model == "mock-chat-2", "config: model swap");
    checks.check(backend.config().model.as_deref() == Some("mock-chat-2"), "config: getter");

    // 4. session with a seeded cwd
    let cwd = data_dir.join("project");
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::write(cwd.join("notes.txt"), "alpha\nbeta\n").unwrap();
    let session = backend.create_session(Some(cwd.to_str().unwrap())).unwrap();
    checks.check(!session.session_id.is_empty(), "session: created");
    let session_id = session.session_id.clone();

    // 5. echo turn streamed
    backend.set_approval_policy("never").unwrap();
    collector.clear();
    backend.send_message(&session_id, "你好 conformance").unwrap();
    let events = collector.events(&session_id);
    let kinds: Vec<&str> = events.iter().map(|event| event.kind.as_str()).collect();
    for expected in ["turn/start", "user/message", "assistant/message", "turn/end"] {
        checks.check(kinds.contains(&expected), &format!("turn: {expected}"));
    }
    checks.check(
        serde_json::to_string(&events).unwrap().contains("echo: 你好 conformance"),
        "turn: assistant echo text",
    );
    checks.check(
        collector
            .frames
            .lock()
            .unwrap()
            .iter()
            .any(|frame| matches!(frame, EmitFrame::AgentNotification { notification, .. } if notification.name == "assistant-stream")),
        "turn: assistant-stream notifications",
    );

    // 6. uploads + parts
    let png = png_1x1();
    let image = backend.upload_file(&png, "pixel.png", Some("image/png")).unwrap();
    let file = backend.upload_file(b"attachment body", "notes.txt", None).unwrap();
    backend
        .send_message_parts(
            &session_id,
            "look",
            &[
                SendPart::Image { receipt_id: image.receipt_id.clone() },
                SendPart::File { receipt_id: file.receipt_id.clone() },
            ],
        )
        .unwrap();
    let durable = serde_json::to_string(&backend.get_session_events(&session_id).unwrap()).unwrap();
    checks.check(durable.contains("sha256:"), "uploads: durable refs");
    checks.check(
        backend.get_attachment(&image.attachment.attachment_id, None).unwrap() == png,
        "uploads: image bytes round-trip",
    );

    // 7. rename
    backend.rename_session(&session_id, "conformance title").unwrap();
    checks.check(
        backend.list_sessions().unwrap().iter().any(|meta| meta.title.as_deref() == Some("conformance title")),
        "session: rename",
    );

    // 8. tool modes
    let other = backend.create_session(None).unwrap();
    checks.check(
        backend.set_tool_mode(&session_id, "ptc").is_ok(),
        "tool mode: ptc accepted",
    );
    checks.check(
        backend.set_tool_mode(&other.session_id, "native").is_ok(),
        "tool mode: native on a fresh session",
    );
    checks.check(
        backend.set_tool_mode(&session_id, "native").is_err(),
        "tool mode: re-declaring refuses",
    );

    // 9. references
    let references = backend.list_references(Some(&session_id), "").unwrap();
    checks.check(references.iter().any(|reference| reference.path == "notes.txt"), "references: seeded file");
    let narrowed = backend.list_references(Some(&session_id), "notes").unwrap();
    checks.check(narrowed.len() == 1, "references: query narrows");

    // 10. skill fixture (asserted after reboot)
    let skill_dir = data_dir.join("skills").join("greeter");
    std::fs::create_dir_all(&skill_dir).unwrap();
    std::fs::write(
        skill_dir.join("SKILL.md"),
        "---\nname: greeter\ndescription: Says hello\n---\nSay hello.\n",
    )
    .unwrap();

    // 11. fork
    let child = backend.fork_session(&session_id, None).unwrap();
    checks.check(child.session_id != session_id, "fork: child differs");
    checks.check(child.forked_from == session_id, "fork: references source");
    checks.check(child.inherited_events > 0, "fork: inherited prefix");

    // 12. decisions: allow executes the tool
    let _decision = backend.on_decision(|request| {
        if request.kind == "approval" {
            DecisionAnswer::allow()
        } else {
            DecisionAnswer::cancel()
        }
    });
    backend.send_message(&session_id, "/run 你好 decision").unwrap();
    let events = backend.get_session_events(&session_id).unwrap();
    checks.check(events.iter().any(|event| event.kind == "tool/call"), "decision: tool/call");
    checks.check(events.iter().any(|event| event.kind == "tool/result"), "decision: tool/result");
    drop(_decision);

    // 13. questions flow
    let _questions = backend.on_decision(|request| {
        if request.kind == "questions" {
            DecisionAnswer::answers(serde_json::json!([{"id": "q1", "selected": ["选项A"]}]))
        } else {
            DecisionAnswer::cancel()
        }
    });
    backend.send_message(&session_id, "/ask 你更喜欢哪个选项").unwrap();
    let events = backend.get_session_events(&session_id).unwrap();
    checks.check(
        serde_json::to_string(&events).unwrap().contains("选项A"),
        "questions: answer reached the tool",
    );
    drop(_questions);

    // 14. cancel mid-turn
    collector.clear();
    std::thread::scope(|scope| {
        scope.spawn(|| {
            std::thread::sleep(Duration::from_millis(100));
            backend.cancel();
        });
        backend.send_message(&session_id, "cancel me").unwrap();
    });
    let events = collector.events(&session_id);
    let last_turn_end = events.iter().rev().find(|event| event.kind == "turn/end");
    checks.check(
        last_turn_end
            .map(|event| serde_json::to_string(event).unwrap().contains("cancelled"))
            .unwrap_or(false),
        "cancel: turn/end mentions cancelled",
    );

    // 15. delete
    backend.delete_session(&other.session_id).unwrap();
    checks.check(
        !backend.list_sessions().unwrap().iter().any(|meta| meta.id == other.session_id),
        "session: delete",
    );

    // 16. compact
    checks.check(backend.compact_session(&session_id).is_ok(), "session: compact");

    // 17. close + reopen
    backend.close();
    let reopened = HarnessBackend::start(HarnessOptions {
        data_dir: data_dir.clone(),
        ..Default::default()
    })
    .expect("reopen");
    let status = reopened.status().unwrap();
    checks.check(status.sessions >= 2, "persistence: sessions restored");
    checks.check(
        reopened.list_skills(None).unwrap().iter().any(|skill| skill.name == "greeter"),
        "persistence: skill catalog",
    );
    checks.check(
        !reopened.get_session_events(&session_id).unwrap().is_empty(),
        "persistence: events intact",
    );
    reopened.close();
    let _ = std::fs::remove_dir_all(&data_dir);

    println!(
        "[conformance] {} checks, {} failures",
        checks.checks,
        checks.failures.len()
    );
    for failure in &checks.failures {
        eprintln!("  FAILED: {failure}");
    }
    if !checks.failures.is_empty() {
        std::process::exit(1);
    }
}
