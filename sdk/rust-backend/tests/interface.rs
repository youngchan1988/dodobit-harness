// Interface parity: every public operation is callable with its documented
// shape. This is a compile-time gate as much as a test: removing or changing a
// facade method breaks this file.

use harness_backend::{DecisionAnswer, HarnessBackend, HarnessOptions, SendPart};

#[test]
fn facade_exposes_all_operations() {
    let dir = tempfile::tempdir().unwrap();
    let backend = HarnessBackend::start(HarnessOptions {
        data_dir: dir.path().to_path_buf(),
        ..Default::default()
    })
    .unwrap();

    // system
    let _ = backend.status();
    let _ = backend.last_status();
    let _ = backend.config();
    let _ = backend.data_dir();
    let _ = backend.set_llm_config(serde_json::json!({ "model": "mock-chat" }));
    let _ = backend.set_approval_policy("never");

    // sessions
    let session = backend.create_session(None).unwrap();
    let _ = backend.set_tool_mode(&session.session_id, "native");
    let _ = backend.list_sessions();
    let _ = backend.get_session_events(&session.session_id);
    let _ = backend.send_message(&session.session_id, "hello");
    let _ = backend.send_message_parts(
        &session.session_id,
        "text",
        &[SendPart::Text { text: "inline".to_string() }],
    );
    let _ = backend.rename_session(&session.session_id, "title");
    let _ = backend.fork_session(&session.session_id, None);
    let _ = backend.compact_session(&session.session_id);
    let _ = backend.list_skills(None);

    // uploads / references
    let upload = backend.upload_file(b"data", "f.txt", None).unwrap();
    let _ = backend.get_attachment(&upload.attachment.attachment_id, Some("f.txt"));
    let _ = backend.list_references(Some(&session.session_id), "");

    // live surfaces
    let events = backend.on_event(|_frame| {});
    let decisions = backend.on_decision(|_request| DecisionAnswer::cancel());
    backend.cancel();
    drop(events);
    drop(decisions);

    let _ = backend.delete_session(&session.session_id);
    backend.close();
}
