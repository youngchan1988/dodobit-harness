// Boot and core-turn integration tests against the real wasm core.

use std::sync::{Arc, Mutex};

use harness_backend::{DecisionAnswer, EmitFrame, HarnessBackend, HarnessOptions};

fn start(dir: &tempfile::TempDir) -> HarnessBackend {
    HarnessBackend::start(HarnessOptions {
        data_dir: dir.path().to_path_buf(),
        ..Default::default()
    })
    .expect("boot")
}

#[test]
fn boot_and_status() {
    let dir = tempfile::tempdir().unwrap();
    let backend = start(&dir);
    let status = backend.status().unwrap();
    assert!(status.initialized);
    assert_eq!(status.sessions, 0);
    assert!(status.plugin_tools.is_empty());
    assert!(backend.last_status().is_some());
    backend.close();
}

#[test]
fn echo_turn_streams_events() {
    let dir = tempfile::tempdir().unwrap();
    let backend = start(&dir);
    let frames: Arc<Mutex<Vec<EmitFrame>>> = Arc::new(Mutex::new(Vec::new()));
    let sink = frames.clone();
    let _sub = backend.on_event(move |frame| sink.lock().unwrap().push(frame));

    let session = backend.create_session(None).unwrap();
    assert!(!session.session_id.is_empty());
    let turn = backend.send_message(&session.session_id, "你好 harness").unwrap();
    assert_eq!(turn.status, "idle");

    let events = backend.get_session_events(&session.session_id).unwrap();
    let kinds: Vec<&str> = events.iter().map(|event| event.kind.as_str()).collect();
    for expected in ["turn/start", "user/message", "assistant/message", "turn/end"] {
        assert!(kinds.contains(&expected), "missing {expected} in {kinds:?}");
    }
    assert!(frames.lock().unwrap().iter().any(|frame| matches!(
        frame,
        EmitFrame::AgentNotification { notification, .. } if notification.name == "assistant-stream"
    )));
    backend.close();
}

#[test]
fn approval_decision_completes_turn() {
    let dir = tempfile::tempdir().unwrap();
    let backend = start(&dir);
    let _decision = backend.on_decision(|request| {
        if request.kind == "approval" {
            DecisionAnswer::allow()
        } else {
            DecisionAnswer::cancel()
        }
    });
    let session = backend.create_session(None).unwrap();
    let turn = backend.send_message(&session.session_id, "/run 你好 decision").unwrap();
    assert_eq!(turn.status, "idle");
    let events = backend.get_session_events(&session.session_id).unwrap();
    assert!(events.iter().any(|event| event.kind == "tool/call"));
    assert!(events.iter().any(|event| event.kind == "tool/result"));
    backend.close();
}

#[test]
fn sessions_list_rename_delete() {
    let dir = tempfile::tempdir().unwrap();
    let backend = start(&dir);
    let session = backend.create_session(None).unwrap();
    backend.send_message(&session.session_id, "first message").unwrap();

    let sessions = backend.list_sessions().unwrap();
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0].id, session.session_id);

    backend.rename_session(&session.session_id, "标题").unwrap();
    let sessions = backend.list_sessions().unwrap();
    assert_eq!(sessions[0].title.as_deref(), Some("标题"));

    backend.delete_session(&session.session_id).unwrap();
    assert!(backend.list_sessions().unwrap().is_empty());
    backend.close();
}

#[test]
fn close_rejects_later_calls() {
    let dir = tempfile::tempdir().unwrap();
    let backend = start(&dir);
    backend.close();
    backend.close();
    assert!(backend.status().is_err());
}
