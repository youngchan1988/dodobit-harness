// Cross-backend interop: write a session in Rust, then let Go/Dart reopen it.
// Usage: cargo run --example interop -- <dataDir> <write|check>

use harness_backend::{HarnessBackend, HarnessOptions};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().collect();
    let data_dir = args.get(1).expect("dataDir").clone();
    let mode = args.get(2).expect("write|check").clone();
    let backend = HarnessBackend::start(HarnessOptions {
        data_dir: data_dir.into(),
        ..Default::default()
    })?;
    match mode.as_str() {
        "write" => {
            let session = backend.create_session(None)?;
            backend.send_message(&session.session_id, "cross-backend interop")?;
            println!("{}", session.session_id);
        }
        "check" => {
            let sessions = backend.list_sessions()?;
            assert!(!sessions.is_empty(), "no sessions restored");
            let events = backend.get_session_events(&sessions[0].id)?;
            assert!(
                events.iter().any(|event| event.kind == "user/message"),
                "no user/message restored"
            );
            println!("ok: {} sessions, {} events", sessions.len(), events.len());
        }
        other => panic!("unknown mode {other}"),
    }
    backend.close();
    Ok(())
}
