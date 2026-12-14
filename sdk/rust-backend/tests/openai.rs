// OpenAI-compatible mode against a local SSE stub server (no external
// network): streaming text, retry policy, and attachment resolution.

use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};
use std::thread;

use harness_backend::{HarnessBackend, HarnessConfig, HarnessOptions, SendPart};

struct Stub {
    url: String,
    bodies: Arc<Mutex<Vec<String>>>,
}

fn stub(responses: Vec<(u16, &'static str)>) -> Stub {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let bodies: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let sink = bodies.clone();
    thread::spawn(move || {
        for (status, body) in responses {
            let Ok((mut stream, _)) = listener.accept() else { return };
            let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(5)));
            let mut raw = Vec::new();
            let mut buffer = [0u8; 4096];
            let header_end = loop {
                let read = stream.read(&mut buffer).unwrap_or(0);
                if read == 0 {
                    return;
                }
                raw.extend_from_slice(&buffer[..read]);
                if let Some(position) = raw.windows(4).position(|window| window == b"\r\n\r\n") {
                    break position + 4;
                }
            };
            let headers = String::from_utf8_lossy(&raw[..header_end]).to_string();
            let length: usize = headers
                .lines()
                .find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    if name.eq_ignore_ascii_case("content-length") {
                        value.trim().parse().ok()
                    } else {
                        None
                    }
                })
                .unwrap_or(0);
            while raw.len() < header_end + length {
                let read = stream.read(&mut buffer).unwrap_or(0);
                if read == 0 {
                    break;
                }
                raw.extend_from_slice(&buffer[..read]);
            }
            let end = (header_end + length).min(raw.len());
            sink.lock()
                .unwrap()
                .push(String::from_utf8_lossy(&raw[header_end..end]).to_string());
            let content_type = if status == 200 { "text/event-stream" } else { "application/json" };
            let response = format!(
                "HTTP/1.1 {status} X\r\ncontent-type: {content_type}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Stub { url: format!("http://{addr}"), bodies }
}

fn sse_text() -> &'static str {
    "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n\
     data: {\"choices\":[{\"delta\":{\"content\":\" world\"}}]}\n\n\
     data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n\
     data: {\"choices\":[],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":5,\"total_tokens\":8}}\n\n\
     data: [DONE]\n\n"
}

fn options(dir: &tempfile::TempDir, url: &str) -> HarnessOptions {
    HarnessOptions {
        data_dir: dir.path().to_path_buf(),
        config: HarnessConfig {
            mode: Some("openai".to_string()),
            base_url: Some(url.to_string()),
            api_key: Some("test-key".to_string()),
            model: Some("stub-model".to_string()),
            ..Default::default()
        },
        llm_retry_base_ms: 10,
        llm_timeout_ms: 10_000,
        ..Default::default()
    }
}

#[test]
fn streams_text_from_provider() {
    let dir = tempfile::tempdir().unwrap();
    let stub = stub(vec![(200, sse_text())]);
    let backend = HarnessBackend::start(options(&dir, &stub.url)).unwrap();
    let session = backend.create_session(None).unwrap();
    let turn = backend.send_message(&session.session_id, "hi").unwrap();
    assert_eq!(turn.status, "idle");
    let events = backend.get_session_events(&session.session_id).unwrap();
    let durable = serde_json::to_string(&events).unwrap();
    assert!(durable.contains("Hello world"), "{durable}");
    assert_eq!(stub.bodies.lock().unwrap().len(), 1);
    let body: serde_json::Value =
        serde_json::from_str(&stub.bodies.lock().unwrap()[0]).unwrap();
    assert_eq!(body["stream"], true);
    assert_eq!(body["model"], "stub-model");
}

#[test]
fn retries_5xx_then_succeeds() {
    let dir = tempfile::tempdir().unwrap();
    let stub = stub(vec![(500, "{\"error\":{\"message\":\"boom\"}}"), (200, sse_text())]);
    let backend = HarnessBackend::start(options(&dir, &stub.url)).unwrap();
    let session = backend.create_session(None).unwrap();
    backend.send_message(&session.session_id, "hi").unwrap();
    assert_eq!(stub.bodies.lock().unwrap().len(), 2);
}

#[test]
fn does_not_retry_4xx() {
    let dir = tempfile::tempdir().unwrap();
    let stub = stub(vec![(400, "{\"error\":{\"message\":\"bad request\"}}")]);
    let backend = HarnessBackend::start(options(&dir, &stub.url)).unwrap();
    let session = backend.create_session(None).unwrap();
    let _ = backend.send_message(&session.session_id, "hi");
    assert_eq!(stub.bodies.lock().unwrap().len(), 1);
}

#[test]
fn image_attachment_becomes_image_url() {
    let dir = tempfile::tempdir().unwrap();
    let stub = stub(vec![(200, sse_text())]);
    let backend = HarnessBackend::start(options(&dir, &stub.url)).unwrap();
    let session = backend.create_session(None).unwrap();
    let png = vec![
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f,
        0x15, 0xc4, 0x89,
    ];
    let upload = backend.upload_file(&png, "pixel.png", Some("image/png")).unwrap();
    backend
        .send_message_parts(
            &session.session_id,
            "look",
            &[SendPart::Image { receipt_id: upload.receipt_id }],
        )
        .unwrap();
    let bodies = stub.bodies.lock().unwrap();
    assert!(bodies[0].contains("image_url"), "{}", bodies[0]);
    assert!(bodies[0].contains("data:image/png;base64,"), "{}", bodies[0]);
}
