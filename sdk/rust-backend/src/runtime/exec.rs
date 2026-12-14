//! Local execution seam, ported from
//! `sdk/typescript-backend/src/runtime/exec.ts`.
//!
//! One JSON request in (`{op, cwd, ...}`), one envelope out
//! (`{ok:true,data}` or `{ok:false,error}`). Ops: shell, read, write, edit,
//! glob, grep, job_spawn/job_read/job_kill, skill_roots/skill_list_dir/
//! skill_read_text, plugin_tool; ptc_run and mcp_tool refuse.

use std::collections::HashMap;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime};

use regex::Regex;
use serde_json::{json, Value};
use similar::TextDiff;

use super::util::sha256_hex;

const SHELL_DEFAULT_TIMEOUT_MS: u64 = 120_000;
const SHELL_MAX_TIMEOUT_MS: u64 = 600_000;
const SHELL_MAX_STREAM_BYTES: usize = 64 * 1024;
const READ_MAX_BYTES: usize = 51_200;
const READ_MAX_LINES: usize = 2000;
const READ_MAX_LINE_LENGTH: usize = 2000;
const GLOB_MAX_RESULTS: usize = 100;
const GREP_MAX_MATCHES: usize = 250;
const GREP_MAX_LINE_CHARS: usize = 2000;
const GREP_MAX_FILE_BYTES: u64 = 1024 * 1024;
const JOB_LIVE_BYTES: usize = 256 * 1024;
const DIFF_MAX_LINES: usize = 600;
const SKIP_DIRS: &[&str] = &[".git", "node_modules", ".venv", "__pycache__", "dist", "target"];

struct StreamWindow {
    base: usize,
    data: Vec<u8>,
    lossy: bool,
}

struct Job {
    child: Child,
    stdout: Arc<Mutex<StreamWindow>>,
    stderr: Arc<Mutex<StreamWindow>>,
}

pub(crate) struct ExecSeam {
    skill_roots: Vec<Value>,
    observed: HashMap<PathBuf, String>,
    jobs: HashMap<String, Job>,
    next_job: u64,
}

impl ExecSeam {
    pub(crate) fn new(data_dir: PathBuf) -> Self {
        let home = home_dir();
        let skill_roots = vec![
            json!({"path": data_dir.join("skills").display().to_string(), "source": "custom", "rank": 300, "writable": true}),
            json!({"path": home.join(".dsh/skills").display().to_string(), "source": "user", "rank": 400, "writable": false}),
            json!({"path": home.join(".agents/skills").display().to_string(), "source": "user", "rank": 500, "writable": false}),
        ];
        Self {
            skill_roots,
            observed: HashMap::new(),
            jobs: HashMap::new(),
            next_job: 0,
        }
    }

    pub(crate) fn exec(&mut self, raw: &str) -> String {
        let request: Value = serde_json::from_str(raw).unwrap_or_else(|_| json!({}));
        let op = request.get("op").and_then(Value::as_str).unwrap_or("");
        let base = request
            .get("cwd")
            .and_then(Value::as_str)
            .filter(|cwd| !cwd.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(home_dir);
        let result: Result<Value, String> = match op {
            "shell" => self.shell(&request, &base),
            "read" => self.read(&request, &base),
            "write" => self.write(&request, &base),
            "edit" => self.edit(&request, &base),
            "glob" => self.glob(&request, &base),
            "grep" => self.grep(&request, &base),
            "job_spawn" => self.job_spawn(&request, &base),
            "job_read" => self.job_read(&request),
            "job_kill" => self.job_kill(&request),
            "skill_roots" => Ok(json!({ "roots": self.skill_roots })),
            "skill_list_dir" => self.skill_list_dir(&request),
            "skill_read_text" => self.skill_read_text(&request),
            "plugin_tool" => {
                let entry = request.get("entryId").and_then(Value::as_str).unwrap_or("");
                Err(format!("no plugin handler for {entry}"))
            }
            "ptc_run" => Err(
                "ptc sandbox is not available in this backend build".to_string(),
            ),
            "mcp_tool" => Err(
                "mcp proxy tools are not available in this backend build".to_string(),
            ),
            other => Err(format!("unknown op: {other}")),
        };
        match result {
            Ok(data) => json!({ "ok": true, "data": data }).to_string(),
            Err(error) => json!({ "ok": false, "error": error }).to_string(),
        }
    }

    /// File-reference candidates for the `@` menu: relative paths under
    /// `cwd`, substring-filtered by `query`.
    pub(crate) fn list_references(&mut self, cwd: &Path, query: &str, max: usize) -> Vec<Value> {
        let needle = query.to_lowercase();
        let mut out = Vec::new();
        collect_references(cwd, "", &needle, max, &mut out);
        out
    }

    /// Reaps background jobs (called on backend shutdown).
    pub(crate) fn dispose(&mut self) {
        let jobs: Vec<Job> = self.jobs.drain().map(|(_, job)| job).collect();
        for job in &jobs {
            signal_group(job.child.id() as i32, libc::SIGTERM);
        }
        thread::sleep(Duration::from_millis(200));
        for mut job in jobs {
            signal_group(job.child.id() as i32, libc::SIGKILL);
            let _ = job.child.wait();
        }
    }

    // --- shell -------------------------------------------------------------

    fn shell(&mut self, request: &Value, base: &Path) -> Result<Value, String> {
        let command = required_str(request, "command")?;
        let timeout_ms = request
            .get("timeoutMs")
            .and_then(Value::as_u64)
            .unwrap_or(SHELL_DEFAULT_TIMEOUT_MS)
            .min(SHELL_MAX_TIMEOUT_MS);
        let workdir = request
            .get("workdir")
            .and_then(Value::as_str)
            .map(|dir| resolve(base, dir))
            .unwrap_or_else(|| base.to_path_buf());
        run_shell(command, &workdir, timeout_ms)
    }

    // --- filesystem --------------------------------------------------------

    fn read(&mut self, request: &Value, base: &Path) -> Result<Value, String> {
        let path = resolve(base, required_str(request, "path")?);
        let offset = request.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
        let limit = request
            .get("limit")
            .and_then(Value::as_u64)
            .unwrap_or(READ_MAX_LINES as u64)
            .min(READ_MAX_LINES as u64) as usize;
        let max_line = request
            .get("maxLineLength")
            .and_then(Value::as_u64)
            .unwrap_or(READ_MAX_LINE_LENGTH as u64) as usize;
        let content = fs::read_to_string(&path).map_err(|error| format!("{error}: {}", path.display()))?;
        let hash = sha256_hex(content.as_bytes());
        let all_lines: Vec<&str> = content.lines().collect();
        let mut bytes = 0usize;
        let mut lines = Vec::new();
        let mut truncated = false;
        for line in all_lines.iter().skip(offset).take(limit) {
            let clipped = truncate_chars(line, max_line);
            bytes += clipped.len() + 1;
            if bytes > READ_MAX_BYTES {
                truncated = true;
                break;
            }
            lines.push(clipped);
        }
        self.observed.insert(canonical(&path), hash.clone());
        Ok(json!({
            "path": path.display().to_string(),
            "lines": lines,
            "startLine": offset + 1,
            "totalLines": all_lines.len(),
            "bytesTruncated": truncated,
            "hash": hash,
        }))
    }

    fn write(&mut self, request: &Value, base: &Path) -> Result<Value, String> {
        let path = resolve(base, required_str(request, "path")?);
        let content = required_str(request, "content")?.to_string();
        let key = canonical(&path);
        let existed = path.exists();
        let old = if existed {
            fs::read_to_string(&path).unwrap_or_default()
        } else {
            String::new()
        };
        if existed {
            self.require_observed(&key, &path, &old)?;
        }
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
        write_private(&path, &content)?;
        let hash = sha256_hex(content.as_bytes());
        self.observed.insert(key, hash.clone());
        Ok(json!({
            "path": path.display().to_string(),
            "created": !existed,
            "hash": hash,
            "diff": compute_diff(&old, &content, &path),
        }))
    }

    fn edit(&mut self, request: &Value, base: &Path) -> Result<Value, String> {
        let path = resolve(base, required_str(request, "path")?);
        let old_string = required_str(request, "oldString")?.to_string();
        let new_string = required_str(request, "newString")?.to_string();
        let replace_all = request.get("replaceAll").and_then(Value::as_bool).unwrap_or(false);
        if old_string.is_empty() {
            return Err("oldString must not be empty".to_string());
        }
        if old_string == new_string {
            return Err("oldString and newString are identical".to_string());
        }
        let key = canonical(&path);
        let content = fs::read_to_string(&path).map_err(|error| format!("{error}: {}", path.display()))?;
        self.require_observed(&key, &path, &content)?;
        let count = content.matches(&old_string).count();
        if count == 0 {
            return Err(format!("oldString not found in {}", path.display()));
        }
        if count > 1 && !replace_all {
            return Err(format!(
                "oldString matches {count} places in {}; pass replaceAll to replace them all",
                path.display()
            ));
        }
        let updated = if replace_all {
            content.replace(&old_string, &new_string)
        } else {
            content.replacen(&old_string, &new_string, 1)
        };
        write_private(&path, &updated)?;
        let hash = sha256_hex(updated.as_bytes());
        self.observed.insert(key, hash.clone());
        Ok(json!({
            "path": path.display().to_string(),
            "count": count,
            "hash": hash,
            "diff": compute_diff(&content, &updated, &path),
        }))
    }

    fn require_observed(&self, key: &Path, path: &Path, current: &str) -> Result<(), String> {
        let observed = self
            .observed
            .get(key)
            .ok_or_else(|| format!("file must be read before writing: {}", path.display()))?;
        if *observed != sha256_hex(current.as_bytes()) {
            return Err(format!("file changed since it was read: {}", path.display()));
        }
        Ok(())
    }

    fn glob(&mut self, request: &Value, base: &Path) -> Result<Value, String> {
        let pattern = required_str(request, "pattern")?;
        let root = request
            .get("path")
            .and_then(Value::as_str)
            .map(|path| resolve(base, path))
            .unwrap_or_else(|| base.to_path_buf());
        let max = request
            .get("maxResults")
            .and_then(Value::as_u64)
            .unwrap_or(GLOB_MAX_RESULTS as u64)
            .min(GLOB_MAX_RESULTS as u64) as usize;
        let matcher = glob_regex(pattern, !pattern.contains('/'))?;
        let mut matches: Vec<(PathBuf, String, SystemTime)> = Vec::new();
        walk_files(&root, &mut |full, relative| {
            let target = if matcher.basename_only {
                full.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default()
            } else {
                relative.clone()
            };
            if matcher.regex.is_match(&target) {
                let modified = fs::metadata(full)
                    .and_then(|meta| meta.modified())
                    .unwrap_or(SystemTime::UNIX_EPOCH);
                matches.push((full.to_path_buf(), relative, modified));
            }
            true
        });
        matches.sort_by(|a, b| b.2.cmp(&a.2));
        let total = matches.len();
        let files: Vec<String> = matches.into_iter().take(max).map(|(_, relative, _)| relative).collect();
        Ok(json!({ "files": files, "total": total, "truncated": total > max }))
    }

    fn grep(&mut self, request: &Value, base: &Path) -> Result<Value, String> {
        let pattern = required_str(request, "pattern")?;
        let regex = Regex::new(pattern).map_err(|error| format!("invalid pattern: {error}"))?;
        let root = request
            .get("path")
            .and_then(Value::as_str)
            .map(|path| resolve(base, path))
            .unwrap_or_else(|| base.to_path_buf());
        let include = match request.get("include").and_then(Value::as_str) {
            Some(pattern) => Some(glob_regex(pattern, true)?),
            None => None,
        };
        let max = request
            .get("maxMatches")
            .and_then(Value::as_u64)
            .unwrap_or(GREP_MAX_MATCHES as u64)
            .min(GREP_MAX_MATCHES as u64) as usize;
        let mut matches = Vec::new();
        let mut files_searched = 0usize;
        let mut truncated = false;
        walk_files(&root, &mut |full, relative| {
            if matches.len() >= max {
                truncated = true;
                return false;
            }
            let name = full.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
            if let Some(include) = &include {
                if !include.regex.is_match(&name) {
                    return true;
                }
            }
            let Ok(metadata) = fs::metadata(full) else { return true };
            if !metadata.is_file() || metadata.len() > GREP_MAX_FILE_BYTES {
                return true;
            }
            let Ok(bytes) = fs::read(full) else { return true };
            if bytes.iter().take(8192).any(|byte| *byte == 0) {
                return true;
            }
            files_searched += 1;
            let text = String::from_utf8_lossy(&bytes);
            for (index, line) in text.lines().enumerate() {
                if regex.is_match(line) {
                    matches.push(json!({
                        "file": relative,
                        "line": index + 1,
                        "text": truncate_chars(line, GREP_MAX_LINE_CHARS),
                    }));
                    if matches.len() >= max {
                        truncated = true;
                        return false;
                    }
                }
            }
            true
        });
        Ok(json!({
            "matches": matches,
            "total": files_searched,
            "truncated": truncated,
            "filesSearched": files_searched,
        }))
    }

    // --- background jobs ---------------------------------------------------

    fn job_spawn(&mut self, request: &Value, base: &Path) -> Result<Value, String> {
        use std::os::unix::process::CommandExt;
        let command = required_str(request, "command")?;
        let workdir = request
            .get("workdir")
            .and_then(Value::as_str)
            .map(|dir| resolve(base, dir))
            .unwrap_or_else(|| base.to_path_buf());
        let mut child = Command::new("/bin/bash")
            .arg("-c")
            .arg(command)
            .current_dir(&workdir)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .spawn()
            .map_err(|error| error.to_string())?;
        let stdout = capture_job(child.stdout.take());
        let stderr = capture_job(child.stderr.take());
        let id = format!("job-{}", self.next_job + 1);
        self.next_job += 1;
        self.jobs.insert(id.clone(), Job { child, stdout, stderr });
        Ok(json!({ "jobId": id, "cwd": workdir.display().to_string() }))
    }

    fn job_read(&mut self, request: &Value) -> Result<Value, String> {
        let id = required_str(request, "jobId")?.to_string();
        let channel = request.get("channel").and_then(Value::as_str).unwrap_or("stdout");
        let from = request.get("from").and_then(Value::as_u64).unwrap_or(0) as usize;
        let job = self.jobs.get_mut(&id).ok_or_else(|| format!("unknown job: {id}"))?;
        let (exited, exit_code, signal) = match job.child.try_wait() {
            Ok(Some(status)) => (true, status.code(), status_signal(&status)),
            Ok(None) => (false, None, None),
            Err(_) => (true, None, None),
        };
        let window = if channel == "stderr" { &job.stderr } else { &job.stdout };
        let window = window.lock().unwrap();
        let absolute = window.base + window.data.len();
        let text = if from >= window.base {
            String::from_utf8_lossy(&window.data[(from - window.base).min(window.data.len())..]).into_owned()
        } else {
            String::from_utf8_lossy(&window.data).into_owned()
        };
        Ok(json!({
            "text": text,
            "nextOffset": absolute,
            "lossy": window.lossy || from < window.base,
            "exited": exited,
            "exitCode": exit_code,
            "signal": signal,
        }))
    }

    fn job_kill(&mut self, request: &Value) -> Result<Value, String> {
        let id = required_str(request, "jobId")?.to_string();
        let job = self.jobs.get_mut(&id).ok_or_else(|| format!("unknown job: {id}"))?;
        let pid = job.child.id() as i32;
        signal_group(pid, libc::SIGTERM);
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(3000));
            signal_group(pid, libc::SIGKILL);
        });
        Ok(json!({ "killed": true }))
    }

    // --- skills ------------------------------------------------------------

    fn skill_list_dir(&mut self, request: &Value) -> Result<Value, String> {
        let dir = PathBuf::from(required_str(request, "path")?);
        let mut entries = Vec::new();
        if let Ok(read_dir) = fs::read_dir(&dir) {
            for entry in read_dir.flatten() {
                let file_type = entry.file_type().ok();
                let entry_type = match file_type {
                    Some(kind) if kind.is_dir() => "directory",
                    Some(kind) if kind.is_file() => "file",
                    _ => "other",
                };
                entries.push(json!({
                    "name": entry.file_name().to_string_lossy(),
                    "entryType": entry_type,
                    "path": entry.path().display().to_string(),
                }));
            }
        }
        Ok(json!({ "entries": entries }))
    }

    fn skill_read_text(&mut self, request: &Value) -> Result<Value, String> {
        let path = PathBuf::from(required_str(request, "path")?);
        let text = fs::read_to_string(path).ok();
        Ok(json!({ "text": text }))
    }
}

// --- helpers ---------------------------------------------------------------

fn home_dir() -> PathBuf {
    std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default()
}

fn resolve(base: &Path, path: &str) -> PathBuf {
    let path = Path::new(path);
    if path.is_absolute() {
        path.to_path_buf()
    } else {
        base.join(path)
    }
}

fn canonical(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

fn required_str<'a>(request: &'a Value, key: &str) -> Result<&'a str, String> {
    request
        .get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| format!("missing field: {key}"))
}

fn truncate_chars(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_string();
    }
    text.chars().take(max).collect()
}

fn write_private(path: &Path, content: &str) -> Result<(), String> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .map_err(|error| error.to_string())?;
    file.write_all(content.as_bytes()).map_err(|error| error.to_string())
}

fn signal_group(pid: i32, signal: i32) {
    unsafe {
        libc::kill(-pid, signal);
    }
}

fn status_signal(status: &std::process::ExitStatus) -> Option<i32> {
    use std::os::unix::process::ExitStatusExt;
    status.signal()
}

fn run_shell(command: &str, cwd: &Path, timeout_ms: u64) -> Result<Value, String> {
    let mut child = Command::new("/bin/bash")
        .arg("-c")
        .arg(command)
        .current_dir(cwd)
        .env("NO_COLOR", "1")
        .env("TERM", "dumb")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| error.to_string())?;
    let stdout = capture_stream(child.stdout.take(), SHELL_MAX_STREAM_BYTES);
    let stderr = capture_stream(child.stderr.take(), SHELL_MAX_STREAM_BYTES);
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let mut timed_out = false;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) => {
                if Instant::now() >= deadline {
                    timed_out = true;
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                thread::sleep(Duration::from_millis(10));
            }
            Err(error) => return Err(error.to_string()),
        }
    };
    let (stdout_text, stdout_truncated) = stdout.join().unwrap_or_default();
    let (stderr_text, stderr_truncated) = stderr.join().unwrap_or_default();
    Ok(json!({
        "stdout": stdout_text,
        "stderr": stderr_text,
        "stdoutTruncated": stdout_truncated,
        "stderrTruncated": stderr_truncated,
        "exitCode": status.and_then(|status| status.code()),
        "signal": status.as_ref().and_then(status_signal),
        "timedOut": timed_out,
        "timeoutMs": timeout_ms,
    }))
}

fn capture_stream<R: Read + Send + 'static>(
    stream: Option<R>,
    cap: usize,
) -> JoinHandle<(String, bool)> {
    thread::spawn(move || {
        let mut collected = Vec::new();
        let mut truncated = false;
        if let Some(mut stream) = stream {
            let mut buffer = [0u8; 8192];
            loop {
                match stream.read(&mut buffer) {
                    Ok(0) => break,
                    Ok(n) => {
                        if collected.len() < cap {
                            let keep = (cap - collected.len()).min(n);
                            collected.extend_from_slice(&buffer[..keep]);
                            if keep < n {
                                truncated = true;
                            }
                        } else {
                            truncated = true;
                        }
                    }
                    Err(_) => break,
                }
            }
        }
        (String::from_utf8_lossy(&collected).into_owned(), truncated)
    })
}

fn capture_job<R: Read + Send + 'static>(stream: Option<R>) -> Arc<Mutex<StreamWindow>> {
    let window = Arc::new(Mutex::new(StreamWindow { base: 0, data: Vec::new(), lossy: false }));
    let sink = window.clone();
    if let Some(mut stream) = stream {
        thread::spawn(move || {
            let mut buffer = [0u8; 8192];
            loop {
                match stream.read(&mut buffer) {
                    Ok(0) => break,
                    Ok(n) => {
                        let mut window = sink.lock().unwrap();
                        window.data.extend_from_slice(&buffer[..n]);
                        if window.data.len() > JOB_LIVE_BYTES {
                            let excess = window.data.len() - JOB_LIVE_BYTES;
                            window.data.drain(..excess);
                            window.base += excess;
                            window.lossy = true;
                        }
                    }
                    Err(_) => break,
                }
            }
        });
    }
    window
}

struct GlobMatcher {
    regex: Regex,
    basename_only: bool,
}

fn glob_regex(pattern: &str, basename_only: bool) -> Result<GlobMatcher, String> {
    let mut out = String::from("^");
    let mut chars = pattern.chars().peekable();
    while let Some(ch) = chars.next() {
        match ch {
            '*' => {
                if chars.peek() == Some(&'*') {
                    chars.next();
                    out.push_str(".*");
                } else {
                    out.push_str("[^/]*");
                }
            }
            '?' => out.push_str("[^/]"),
            '[' => {
                out.push('[');
                for next in chars.by_ref() {
                    out.push(next);
                    if next == ']' {
                        break;
                    }
                }
            }
            other => out.push_str(&regex::escape(&other.to_string())),
        }
    }
    out.push('$');
    Regex::new(&out)
        .map(|regex| GlobMatcher { regex, basename_only })
        .map_err(|error| format!("invalid glob: {error}"))
}

/// Walks files under `root`, skipping the usual build/vcs directories.
/// `visit(full, relative)` returns false to stop.
fn walk_files(root: &Path, visit: &mut impl FnMut(&Path, String) -> bool) {
    fn walk(dir: &Path, root: &Path, visit: &mut impl FnMut(&Path, String) -> bool) -> bool {
        let Ok(entries) = fs::read_dir(dir) else { return true };
        let mut entries: Vec<_> = entries.flatten().collect();
        entries.sort_by_key(|entry| entry.file_name());
        for entry in entries {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            let Ok(file_type) = entry.file_type() else { continue };
            if file_type.is_dir() {
                if SKIP_DIRS.contains(&name.as_str()) {
                    continue;
                }
                if !walk(&path, root, visit) {
                    return false;
                }
            } else if file_type.is_file() {
                let relative = path
                    .strip_prefix(root)
                    .unwrap_or(&path)
                    .to_string_lossy()
                    .replace('\\', "/");
                if !visit(&path, relative) {
                    return false;
                }
            }
        }
        true
    }
    walk(root, root, visit);
}

fn collect_references(dir: &Path, prefix: &str, needle: &str, max: usize, out: &mut Vec<Value>) {
    if out.len() >= max {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else { return };
    let mut entries: Vec<_> = entries.flatten().collect();
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        if out.len() >= max {
            return;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        let Ok(kind) = entry.file_type() else { continue };
        if kind.is_dir() && SKIP_DIRS.contains(&name.as_str()) {
            continue;
        }
        let relative = if prefix.is_empty() { name.clone() } else { format!("{prefix}/{name}") };
        let is_dir = kind.is_dir();
        if relative.to_lowercase().contains(needle) {
            out.push(json!({
                "path": if is_dir { format!("{relative}/") } else { relative.clone() },
                "kind": if is_dir { "folder" } else { "file" },
            }));
        }
        if is_dir {
            collect_references(&entry.path(), &relative, needle, max, out);
        }
    }
}

fn compute_diff(old: &str, new: &str, path: &Path) -> String {
    let diff = TextDiff::from_lines(old, new);
    let mut text = diff
        .unified_diff()
        .context_radius(3)
        .header(
            &format!("a/{}", path.display()),
            &format!("b/{}", path.display()),
        )
        .to_string();
    let lines: Vec<&str> = text.lines().collect();
    if lines.len() > DIFF_MAX_LINES {
        text = lines[..DIFF_MAX_LINES].join("\n") + "\n... diff truncated";
    }
    text
}
