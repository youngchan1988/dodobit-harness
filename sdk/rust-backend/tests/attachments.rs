// Attachments and references: uploads are stored content-addressed, resolved
// into parts turns, and read back by id/name.

use std::sync::{Arc, Mutex};

use harness_backend::{
    EmitFrame, HarnessBackend, HarnessOptions, SendPart, Subscription,
};

fn start(dir: &tempfile::TempDir) -> HarnessBackend {
    HarnessBackend::start(HarnessOptions {
        data_dir: dir.path().to_path_buf(),
        ..Default::default()
    })
    .expect("boot")
}

fn png_1x1() -> Vec<u8> {
    let hex = "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489\
               0000000d49444154789c62000100000500010d0a2db40000000049454e44ae426082";
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect()
}

#[test]
fn upload_image_part_turn_and_read_back() {
    let dir = tempfile::tempdir().unwrap();
    let backend = start(&dir);
    let frames: Arc<Mutex<Vec<EmitFrame>>> = Arc::new(Mutex::new(Vec::new()));
    let sink = frames.clone();
    let _sub: Subscription = backend.on_event(move |frame| sink.lock().unwrap().push(frame));

    let session = backend.create_session(None).unwrap();
    let png = png_1x1();
    let upload = backend.upload_file(&png, "pixel.png", Some("image/png")).unwrap();
    assert_eq!(upload.receipt_id, "r1");
    assert!(upload.attachment.attachment_id.starts_with("sha256:"));
    assert_eq!(upload.attachment.media_type.as_deref(), Some("image/png"));
    assert_eq!(upload.attachment.width, Some(1));
    assert_eq!(upload.attachment.height, Some(1));

    let turn = backend
        .send_message_parts(
            &session.session_id,
            "look at this",
            &[SendPart::Image { receipt_id: upload.receipt_id.clone() }],
        )
        .unwrap();
    assert_eq!(turn.status, "idle");

    let events = backend.get_session_events(&session.session_id).unwrap();
    let durable = serde_json::to_string(&events).unwrap();
    assert!(durable.contains("sha256:"), "durable log lacks the attachment ref");

    let bytes = backend.get_attachment(&upload.attachment.attachment_id, None).unwrap();
    assert_eq!(bytes, png);
}

#[test]
fn upload_file_reads_back_by_name_and_alone() {
    let dir = tempfile::tempdir().unwrap();
    let backend = start(&dir);
    let upload = backend.upload_file(b"hello file", "dir/notes.txt", None).unwrap();
    assert_eq!(upload.attachment.name.as_deref(), Some("notes.txt"));
    let by_name = backend
        .get_attachment(&upload.attachment.attachment_id, Some("notes.txt"))
        .unwrap();
    assert_eq!(by_name, b"hello file");
    // Exactly one leaf is stored under the digest, so no name is needed.
    let nameless = backend.get_attachment(&upload.attachment.attachment_id, None).unwrap();
    assert_eq!(nameless, b"hello file");
}

#[test]
fn unknown_receipt_is_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let backend = start(&dir);
    let session = backend.create_session(None).unwrap();
    let error = backend
        .send_message_parts(
            &session.session_id,
            "",
            &[SendPart::Image { receipt_id: "r99".to_string() }],
        )
        .unwrap_err();
    assert!(error.message.contains("unknown receipt"));
}

#[test]
fn references_list_session_cwd() {
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().join("project");
    std::fs::create_dir_all(cwd.join("src")).unwrap();
    std::fs::write(cwd.join("README.md"), "docs").unwrap();
    std::fs::write(cwd.join("src/main.rs"), "fn main() {}").unwrap();
    let backend = start(&dir);
    let session = backend.create_session(Some(cwd.to_str().unwrap())).unwrap();
    let all = backend.list_references(Some(&session.session_id), "").unwrap();
    let paths: Vec<&str> = all.iter().map(|candidate| candidate.path.as_str()).collect();
    assert!(paths.contains(&"README.md"), "{paths:?}");
    assert!(paths.contains(&"src/main.rs"), "{paths:?}");
    let narrowed = backend.list_references(Some(&session.session_id), "main").unwrap();
    assert_eq!(narrowed.len(), 1);
    assert_eq!(narrowed[0].path, "src/main.rs");
}
