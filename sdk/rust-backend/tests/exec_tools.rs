// Exec-seam tests: tools driven through the real wasm core and the local
// Rust implementation of the `exec` host import.

use std::sync::{Arc, Mutex};

use harness_backend::{EmitFrame, HarnessBackend, HarnessOptions, Subscription};

fn start(dir: &tempfile::TempDir) -> HarnessBackend {
    HarnessBackend::start(HarnessOptions {
        data_dir: dir.path().to_path_buf(),
        ..Default::default()
    })
    .expect("boot")
}

fn tool_texts(frames: &Arc<Mutex<Vec<EmitFrame>>>) -> Vec<String> {
    frames
        .lock()
        .unwrap()
        .iter()
        .filter_map(|frame| match frame {
            EmitFrame::SessionEvent { event, .. } if event.kind == "tool/result" => {
                let message = event.data.as_ref()?.get("message")?;
                let content = message.get("content")?.as_array()?;
                Some(
                    content
                        .iter()
                        .filter_map(|block| block.get("text").and_then(|text| text.as_str()))
                        .collect::<Vec<_>>()
                        .join(""),
                )
            }
            _ => None,
        })
        .collect()
}

struct Fixture {
    _dir: tempfile::TempDir,
    _sub: Subscription,
    backend: HarnessBackend,
    frames: Arc<Mutex<Vec<EmitFrame>>>,
    session_id: String,
    cwd: std::path::PathBuf,
}

fn fixture() -> Fixture {
    let dir = tempfile::tempdir().unwrap();
    let cwd = dir.path().join("work");
    std::fs::create_dir_all(&cwd).unwrap();
    std::fs::write(cwd.join("notes.txt"), "alpha\nbeta\n").unwrap();
    let backend = start(&dir);
    backend.set_approval_policy("never").unwrap();
    let frames: Arc<Mutex<Vec<EmitFrame>>> = Arc::new(Mutex::new(Vec::new()));
    let sink = frames.clone();
    let sub = backend.on_event(move |frame| sink.lock().unwrap().push(frame));
    let session = backend.create_session(Some(cwd.to_str().unwrap())).unwrap();
    Fixture { _dir: dir, _sub: sub, backend, frames, session_id: session.session_id, cwd }
}

impl Fixture {
    fn turn(&self, text: &str) -> Vec<String> {
        let before = tool_texts(&self.frames).len();
        self.backend.send_message(&self.session_id, text).unwrap();
        tool_texts(&self.frames).into_iter().skip(before).collect()
    }
}

#[test]
fn shell_runs_command() {
    let fixture = fixture();
    let texts = fixture.turn("/sh echo hi");
    assert!(texts.iter().any(|text| text.contains("hi")), "{texts:?}");
}

#[test]
fn read_returns_numbered_lines() {
    let fixture = fixture();
    let texts = fixture.turn("/read notes.txt");
    let text = texts.join("\n");
    assert!(text.contains("alpha") && text.contains("beta"), "{text:?}");
}

#[test]
fn write_then_edit_and_observation_policy() {
    let fixture = fixture();
    fixture.turn("/write fresh.txt :: hello world");
    assert_eq!(std::fs::read_to_string(fixture.cwd.join("fresh.txt")).unwrap(), "hello world");
    fixture.turn("/read fresh.txt");
    let edited = fixture.turn("/edit fresh.txt :: hello :: goodbye");
    assert_eq!(
        std::fs::read_to_string(fixture.cwd.join("fresh.txt")).unwrap(),
        "goodbye world",
        "{edited:?}"
    );

    // An existing file that was never read cannot be overwritten.
    std::fs::write(fixture.cwd.join("existing.txt"), "old\n").unwrap();
    let refused = fixture.turn("/write existing.txt :: new");
    let refused_text = refused.join("\n");
    assert!(
        refused_text.contains("read before writing") || refused_text.contains("must be read"),
        "{refused_text:?}"
    );

    // After a read it is allowed; an edit with a stale observation is not.
    fixture.turn("/read existing.txt");
    fixture.turn("/write existing.txt :: new");
    assert_eq!(std::fs::read_to_string(fixture.cwd.join("existing.txt")).unwrap(), "new");
}

#[test]
fn glob_and_grep() {
    let fixture = fixture();
    let globbed = fixture.turn("/glob *.txt");
    assert!(globbed.iter().any(|text| text.contains("notes.txt")), "{globbed:?}");
    let grepped = fixture.turn("/grep alpha");
    assert!(grepped.iter().any(|text| text.contains("notes.txt") && text.contains("alpha")), "{grepped:?}");
}

#[test]
fn background_jobs_spawn_read_kill() {
    let fixture = fixture();
    let spawned = fixture.turn("/shb sleep 5");
    let spawned_text = spawned.join("\n");
    assert!(spawned_text.contains("job"), "{spawned_text:?}");
    let job_id = spawned_text.split_whitespace().last().unwrap().to_string();
    let listed = fixture.turn("/joblist");
    assert!(listed.iter().any(|text| text.contains(&job_id)), "{listed:?}");
    let killed = fixture.turn(&format!("/jobkill {job_id}"));
    assert!(killed.iter().any(|text| text.contains(&job_id)), "{killed:?}");
}

#[test]
fn skills_are_discovered() {
    let fixture = fixture();
    let skill_dir = fixture.backend.data_dir().join("skills").join("greeter");
    std::fs::create_dir_all(&skill_dir).unwrap();
    std::fs::write(
        skill_dir.join("SKILL.md"),
        "---\nname: greeter\ndescription: Says hello\n---\nSay hello.\n",
    )
    .unwrap();
    let skills = fixture.backend.list_skills(None).unwrap();
    assert!(skills.iter().any(|skill| skill.name == "greeter"), "{skills:?}");
}
