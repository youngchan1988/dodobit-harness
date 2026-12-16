// The exec seam ops, ported from dodobit-desktop service/local-exec.mjs:
// shell / read / write / edit / glob / grep (with truncation caps and the
// read-before-write observation policy), background jobs (256 KiB lossy
// live windows), and the skill-fs ops. Request → envelope string; errors
// surface as `{"ok":false,"error":...}` exactly like the JS seam.

///|
const SHELL_DEFAULT_TIMEOUT_MS : Int = 120_000

///|
const SHELL_MAX_TIMEOUT_MS : Int = 600_000

///|
const SHELL_MAX_STREAM_CHARS : Int = 64 * 1024

///|
const READ_MAX_BYTES : Int = 51_200

///|
const GLOB_MAX_RESULTS : Int = 100

///|
const GREP_MAX_MATCHES : Int = 250

///|
const GREP_MAX_LINE_CHARS : Int = 2000

///|
const GREP_MAX_FILE_BYTES : Int = 1024 * 1024

///|
const JOB_LIVE_BYTES : Int = 256 * 1024

///|
const REFERENCE_MAX_RESULTS : Int = 50

///|
fn is_skip_dir(name : String) -> Bool {
  name == ".git" ||
  name == "node_modules" ||
  name == ".venv" ||
  name == "__pycache__" ||
  name == "dist" ||
  name == "target"
}

///|
/// The exec seam entry: one `{op, cwd, ...}` request → envelope string.
pub async fn exec_dispatch(service : Service, request : String) -> String {
  let parsed : Json = try {
    @json.parse(request)
  } catch {
    _ => Json::null()
  }
  let op = json_string(parsed, "op")
  let reply : Json = try {
    exec_op(service, op, parsed)
  } catch {
    error => error_envelope_msg(error_text(error))
  }
  reply.stringify()
}

///|
fn error_envelope_msg(message : String) -> Json {
  let envelope : Map[String, Json] = Map::new()
  envelope["ok"] = Json::boolean(false)
  envelope["error"] = Json::string(message)
  Json::object(envelope)
}

///|
fn ok_envelope(data : Json) -> Json {
  let envelope : Map[String, Json] = Map::new()
  envelope["ok"] = Json::boolean(true)
  envelope["data"] = data
  Json::object(envelope)
}

///|
fn json_string(value : Json, key : String) -> String {
  match value {
    Object(fields) =>
      match fields.get(key) {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
}

///|
fn json_int(value : Json, key : String, fallback : Int) -> Int {
  match value {
    Object(fields) =>
      match fields.get(key) {
        Some(Number(n, ..)) => n.to_int()
        _ => fallback
      }
    _ => fallback
  }
}

///|
fn json_bool(value : Json, key : String) -> Bool {
  match value {
    Object(fields) => fields.get(key) is Some(True)
    _ => false
  }
}

///|
/// The base directory a tool op runs in: the session cwd, else $HOME
/// (local-exec.mjs `baseDir`).
fn exec_base_dir(cwd : String) -> String {
  if cwd != "" {
    cwd
  } else {
    @env.get_env_var("HOME").unwrap_or("/")
  }
}

///|
/// path.resolve(base, p): absolute as-is, else joined, then normalized.
fn resolve_path(base : String, p : String) -> String raise {
  if p == "" {
    raise Failure("path must be a non-empty string")
  }
  let joined = if p.has_prefix("/") {
    p
  } else {
    "\{base}/\{p}"
  }
  normalize_path(joined)
}

///|
/// Lexical path normalization (`.`/`..` collapsing, duplicate slashes).
fn normalize_path(path : String) -> String {
  let parts : Array[String] = []
  for part in path.split("/") {
    let name = part.to_string()
    if name == "" || name == "." {
      continue
    }
    if name == ".." {
      if parts.length() > 0 && parts[parts.length() - 1] != ".." {
        let _ = parts.pop()
      } else if !path.has_prefix("/") {
        parts.push("..")
      }
      continue
    }
    parts.push(name)
  }
  let joined = parts.join("/")
  if path.has_prefix("/") {
    "/\{joined}"
  } else {
    joined
  }
}

///|
async fn exec_op(service : Service, op : String, req : Json) -> Json raise {
  let cwd = exec_base_dir(json_string(req, "cwd"))
  match op {
    "shell" => do_shell(req, cwd)
    "read" => do_read(service, req, cwd)
    "write" => do_write(service, req, cwd)
    "edit" => do_edit(service, req, cwd)
    "glob" => do_glob(req, cwd)
    "grep" => do_grep(req, cwd)
    "job_spawn" => do_job_spawn(service, req, cwd)
    "job_read" => do_job_read(service, req)
    "job_kill" => do_job_kill(service, req)
    "skill_roots" => skill_roots_data(service)
    "skill_list_dir" => do_skill_list_dir(req)
    "skill_read_text" => do_skill_read_text(req)
    "plugin_tool" => plugin_tool_dispatch(service, req)
    "mcp_tool" => mcp_tool_dispatch(service, req)
    "ptc_run" =>
      raise Failure(
        "ptc sandbox is not available on the native service (run_code unsupported)",
      )
    _ => raise Failure("unknown exec op: \{op}")
  }
}

///|
/// sha256 hex of text content (the observation policy and write/edit hashes).
fn sha256_hex(text : String) -> String {
  let bytes = @utf8.encode(text)
  let digest = @crypto.sha256(bytes)
  @hex.encode(Bytes::from_fixedarray(digest).clamped_view())
}

///|
async fn do_shell(req : Json, base : String) -> Json raise {
  let command = json_string(req, "command")
  if command == "" {
    raise Failure("invalid command: expected a non-empty string")
  }
  let requested = json_int(req, "timeoutMs", SHELL_DEFAULT_TIMEOUT_MS)
  let timeout = requested.clamp(min=1, max=SHELL_MAX_TIMEOUT_MS)
  let workdir = json_string(req, "workdir")
  let cwd = if workdir != "" {
    resolve_path(base, workdir)
  } else {
    base
  }
  let env : Map[String, String] = Map::new()
  env["NO_COLOR"] = "1"
  env["TERM"] = "dumb"
  let stdout_parts : Array[String] = []
  let stderr_parts : Array[String] = []
  let mut timed_out = false
  let mut exit_code = -1
  let (out_r, out_w) = @process.read_from_process()
  let (err_r, err_w) = @process.read_from_process()
  let spawn_ok = try {
    @async.with_task_group() <| group => {
      let proc = @process.spawn(
        group,
        "/bin/bash",
        ["-c", command],
        extra_env=env,
        cwd=cwd,
        stdout=out_w,
        stderr=err_w,
      )
      let _ = group.spawn() <| () => {
        collect_stream(out_r, stdout_parts, SHELL_MAX_STREAM_CHARS)
      }
      let _ = group.spawn() <| () => {
        collect_stream(err_r, stderr_parts, SHELL_MAX_STREAM_CHARS)
      }
      exit_code = @async.with_timeout(timeout, fn() { proc.wait() }) catch {
        _ => {
          timed_out = true
          proc.cancel()
          proc.wait()
        }
      }
      ()
    }
    true
  } catch {
    _ => false
  }
  out_w.close()
  err_w.close()
  if !spawn_ok {
    raise Failure("spawn failed: /bin/bash")
  }
  let stdout_text = stdout_parts.join("")
  let stderr_text = stderr_parts.join("")
  ok_envelope(
    Json::object({
      "stdout": Json::string(stdout_text),
      "stderr": Json::string(stderr_text),
      "stdoutTruncated": Json::boolean(stdout_text.length() >= SHELL_MAX_STREAM_CHARS),
      "stderrTruncated": Json::boolean(stderr_text.length() >= SHELL_MAX_STREAM_CHARS),
      "exitCode": Json::number(exit_code.to_double()),
      "signal": Json::string(""),
      "timedOut": Json::boolean(timed_out),
      "timeoutMs": Json::number(timeout.to_double()),
    }),
  )
}

///|
async fn collect_stream(
  reader : &@io.Reader,
  parts : Array[String],
  cap : Int,
) -> Unit {
  let mut total = 0
  while true {
    let chunk = reader.read_some(max_len=8192)
    match chunk {
      None => return
      Some(bytes) => {
        let text = @utf8.decode_lossy(bytes.clamped_view())
        parts.push(text)
        total += text.length()
        if total >= cap {
          return
        }
      }
    }
  }
}

///|
async fn do_read(_service : Service, req : Json, base : String) -> Json raise {
  let raw = json_string(req, "path")
  let abs = resolve_path(base, raw)
  if !@fs.exists(abs) {
    raise Failure("cannot read \"\{raw}\": not found")
  }
  match @fs.kind(abs) {
    Regular => ()
    _ => raise Failure("cannot read \"\{raw}\": not a regular file")
  }
  let data = @fs.read_file(abs)
  let full : String = try {
    data.text()
  } catch {
    _ => raise Failure("cannot read \"\{raw}\": not valid utf-8")
  }
  let hash = sha256_hex(full)
  let bytes_truncated = full.length() > READ_MAX_BYTES
  let text = if bytes_truncated {
    full.substring(end=READ_MAX_BYTES)
  } else {
    full
  }
  let all_lines : Array[String] = text
    .split("\n")
    .collect()
    .map(fn(v) { v.to_string() })
  if all_lines.length() > 1 && all_lines[all_lines.length() - 1] == "" {
    let _ = all_lines.pop()
  }
  let total_lines = all_lines.length()
  let offset = json_int(req, "offset", 1).max(1)
  let limit = json_int(req, "limit", 2000).clamp(min=1, max=2000)
  let max_line_length = json_int(req, "maxLineLength", 2000).max(1)
  if total_lines > 0 && offset > total_lines {
    raise Failure(
      "offset \{offset} is out of range for \"\{raw}\" (\{total_lines} lines)",
    )
  }
  let lines : Array[Json] = []
  let mut index = offset - 1
  let end = (offset - 1 + limit).min(total_lines)
  while index < end {
    let line = all_lines[index]
    let rendered = if line.length() > max_line_length {
      "\{line.substring(end=max_line_length)} ... (line truncated to \{max_line_length} chars)"
    } else {
      line
    }
    lines.push(Json::string(rendered))
    index += 1
  }
  _service.observed[abs] = hash
  ok_envelope(
    Json::object({
      "path": Json::string(abs),
      "lines": Json::array(lines),
      "startLine": Json::number(offset.to_double()),
      "totalLines": Json::number(total_lines.to_double()),
      "bytesTruncated": Json::boolean(bytes_truncated),
      "hash": Json::string(hash),
    }),
  )
}

///|
/// The read-before-write observation policy (local-exec.mjs requireObserved).
async fn require_observed(service : Service, raw : String, abs : String) -> String raise {
  let seen = service.observed.get(abs)
  match seen {
    None =>
      raise Failure(
        "cannot modify \"\{raw}\": file has not been read — read the file, then retry",
      )
    Some(expected) => {
      let current : String = try {
        @fs.read_file(abs).text()
      } catch {
        _ => ""
      }
      let current_hash = sha256_hex(current)
      if expected != current_hash {
        raise Failure(
          "cannot modify \"\{raw}\": file changed since it was read — re-read the file, then retry",
        )
      }
      current_hash
    }
  }
}

///|
async fn do_write(service : Service, req : Json, base : String) -> Json raise {
  let raw = json_string(req, "path")
  let abs = resolve_path(base, raw)
  let content = json_string(req, "content")
  let mut existed = false
  if @fs.exists(abs) {
    match @fs.kind(abs) {
      Regular => existed = true
      _ => raise Failure("cannot write \"\{raw}\": not a regular file")
    }
  }
  if existed {
    let _ = require_observed(service, raw, abs)
  }
  let before = if existed {
    let current : String = try {
      @fs.read_file(abs).text()
    } catch {
      _ => ""
    }
    current
  } else {
    ""
  }
  let dir = match abs.rev_find("/") {
    Some(index) => abs.substring(end=index)
    None => "."
  }
  let _ = @fs.mkdir(dir, recursive=true, allow_exist=true) catch {
    _ => ()
  }
  @fs.write_file(abs, content)
  let hash = sha256_hex(content)
  service.observed[abs] = hash
  ok_envelope(
    Json::object({
      "path": Json::string(abs),
      "created": Json::boolean(!existed),
      "hash": Json::string(hash),
      "diff": diff_to_json(compute_diff(before, content)),
    }),
  )
}

///|
async fn do_edit(service : Service, req : Json, base : String) -> Json raise {
  let raw = json_string(req, "path")
  let abs = resolve_path(base, raw)
  if !@fs.exists(abs) {
    raise Failure("cannot edit \"\{raw}\": not found")
  }
  match @fs.kind(abs) {
    Regular => ()
    _ => raise Failure("cannot edit \"\{raw}\": not a regular file")
  }
  let _ = require_observed(service, raw, abs)
  let old_string = json_string(req, "oldString")
  let new_string = json_string(req, "newString")
  let replace_all = json_bool(req, "replaceAll")
  if old_string == "" {
    raise Failure("old_string must be a non-empty string")
  }
  if old_string == new_string {
    raise Failure("old_string and new_string must differ")
  }
  let text : String = try {
    @fs.read_file(abs).text()
  } catch {
    _ => ""
  }
  let count = count_occurrences(text, old_string)
  if count == 0 {
    raise Failure("The old_string was not found in \"\{raw}\".")
  }
  if count > 1 && !replace_all {
    raise Failure(
      "Found \{count} occurrences of old_string in \"\{raw}\". Provide a longer, unique string or set replace_all.",
    )
  }
  let updated = if replace_all {
    text.split(old_string).collect().map(fn(v) { v.to_string() }).join(new_string)
  } else {
    replace_first(text, old_string, new_string)
  }
  @fs.write_file(abs, updated)
  let hash = sha256_hex(updated)
  service.observed[abs] = hash
  ok_envelope(
    Json::object({
      "path": Json::string(abs),
      "count": Json::number((if replace_all { count } else { 1 }).to_double()),
      "hash": Json::string(hash),
      "diff": diff_to_json(compute_diff(text, updated)),
    }),
  )
}

///|
fn count_occurrences(text : String, needle : String) -> Int {
  let mut count = 0
  let mut offset = 0
  while offset <= text.length() - needle.length() {
    match text.substring(start=offset).find(needle) {
      Some(found) => {
        count += 1
        offset = offset + found + needle.length()
      }
      None => break
    }
  }
  count
}

///|
fn replace_first(text : String, needle : String, replacement : String) -> String {
  match text.find(needle) {
    Some(index) =>
      text.substring(end=index) + replacement + text.substring(
        start=index + needle.length(),
      )
    None => text
  }
}

///|
/// One walked file for glob/grep: relative path, absolute path, mtime ms.
priv struct WalkedFile {
  rel : String
  abs : String
  mtime_ms : Int64
}

///|
async fn walk_files(root : String, rel : String, files : Array[WalkedFile]) -> Unit {
  let entries : Array[String] = try {
    @fs.readdir(root, include_hidden=true)
  } catch {
    _ => return
  }
  for name in entries {
    let abs = "\{root}/\{name}"
    let child_rel = if rel == "" { name } else { "\{rel}/\{name}" }
    let kind : @fs.FileKind = try {
      @fs.kind(abs)
    } catch {
      _ => continue
    }
    match kind {
      Directory =>
        if !is_skip_dir(name) {
          walk_files(abs, child_rel, files)
        }
      Regular => {
        let mtime = try {
          @fs.mtime(abs)
        } catch {
          _ => (0L, 0)
        }
        files.push({ rel: child_rel, abs, mtime_ms: mtime.0 * 1000L + mtime.1.to_int64() / 1_000_000L })
      }
      _ => ()
    }
  }
}

///|
async fn do_glob(req : Json, base : String) -> Json raise {
  let pattern = json_string(req, "pattern")
  if pattern == "" {
    raise Failure("invalid pattern: expected a non-empty string")
  }
  let raw = json_string(req, "path")
  let raw_dir = if raw == "" { "." } else { raw }
  let root = resolve_path(base, raw_dir)
  if !@fs.exists(root) {
    raise Failure("cannot search \"\{raw_dir}\": not found")
  }
  match @fs.kind(root) {
    Directory => ()
    _ => raise Failure("cannot search \"\{raw_dir}\": not a directory")
  }
  let regex : Regex = try {
    glob_to_regex(pattern)
  } catch {
    error => raise Failure("invalid pattern: \{error_text(error)}")
  }
  let basename_mode = !pattern.contains("/")
  let max = json_int(req, "maxResults", GLOB_MAX_RESULTS).max(1)
  let all : Array[WalkedFile] = []
  walk_files(root, "", all)
  let matched : Array[WalkedFile] = []
  for file in all {
    let candidate = if basename_mode {
      match file.abs.rev_find("/") {
        Some(index) => file.abs.substring(start=index + 1)
        None => file.abs
      }
    } else {
      file.rel
    }
    if regex.matches(candidate) {
      matched.push(file)
    }
  }
  matched.sort_by(fn(a, b) { if a.mtime_ms > b.mtime_ms { -1 } else if a.mtime_ms < b.mtime_ms { 1 } else { 0 } })
  let files : Array[Json] = []
  for i in 0..<max.min(matched.length()) {
    files.push(Json::string(matched[i].rel))
  }
  ok_envelope(
    Json::object({
      "files": Json::array(files),
      "total": Json::number(matched.length().to_double()),
      "truncated": Json::boolean(matched.length() > max),
    }),
  )
}

///|
async fn do_grep(req : Json, base : String) -> Json raise {
  let pattern = json_string(req, "pattern")
  if pattern == "" {
    raise Failure("invalid pattern: expected a non-empty string")
  }
  let regex : Regex = try {
    Regex::parse(pattern)
  } catch {
    error => raise Failure("invalid pattern: \{error_text(error)}")
  }
  let raw = json_string(req, "path")
  let raw_dir = if raw == "" { "." } else { raw }
  let root = resolve_path(base, raw_dir)
  if !@fs.exists(root) {
    raise Failure("cannot search \"\{raw_dir}\": not found")
  }
  let include = json_string(req, "include")
  let include_regex : Regex? = if include != "" {
    let compiled : Regex = try {
      glob_to_regex(include)
    } catch {
      _ => raise Failure("invalid pattern: include glob is invalid")
    }
    Some(compiled)
  } else {
    None
  }
  let max = json_int(req, "maxMatches", GREP_MAX_MATCHES).max(1)
  let root_kind : @fs.FileKind = try {
    @fs.kind(root)
  } catch {
    _ => raise Failure("cannot search \"\{raw_dir}\": not found")
  }
  let targets : Array[WalkedFile] = []
  match root_kind {
    Regular =>
      targets.push({
        rel: match root.rev_find("/") {
          Some(index) => root.substring(start=index + 1)
          None => root
        },
        abs: root,
        mtime_ms: 0L,
      })
    _ => walk_files(root, "", targets)
  }
  let matches : Array[Json] = []
  let mut files_searched = 0
  for target in targets {
    if matches.length() >= max {
      break
    }
    match include_regex {
      Some(re) =>
        if !re.matches(target.rel) {
          continue
        }
      None => ()
    }
    let size : Int64 = try {
      @fs.file_size(target.abs)
    } catch {
      _ => continue
    }
    if size > GREP_MAX_FILE_BYTES.to_int64() {
      continue
    }
    let text : String = try {
      @fs.read_file(target.abs).text()
    } catch {
      _ => continue
    }
    if text.contains_code_unit(0) {
      continue
    }
    files_searched += 1
    let mut line_no = 0
    for line in text.split("\n") {
      line_no += 1
      if matches.length() >= max {
        break
      }
      if regex.matches(line.to_string()) {
        let rendered = line.to_string()
        matches.push(
          Json::object({
            "file": Json::string(target.rel),
            "line": Json::number(line_no.to_double()),
            "text": Json::string(
              if rendered.length() > GREP_MAX_LINE_CHARS {
                rendered.substring(end=GREP_MAX_LINE_CHARS)
              } else {
                rendered
              },
            ),
          }),
        )
      }
    }
  }
  ok_envelope(
    Json::object({
      "matches": Json::array(matches),
      "total": Json::number(matches.length().to_double()),
      "truncated": Json::boolean(matches.length() >= max),
      "filesSearched": Json::number(files_searched.to_double()),
    }),
  )
}

///|
/// Skill fs ops (the SkillFs bridge).

///|
fn skill_roots_data(service : Service) -> Json {
  let home = @env.get_env_var("HOME").unwrap_or("")
  let roots : Array[Json] = [
    Json::object({
      "path": Json::string(service.skills_dir()),
      "source": Json::string("custom"),
      "rank": Json::number(300.0),
      "writable": Json::boolean(true),
    }),
    Json::object({
      "path": Json::string("\{home}/.dsh/skills"),
      "source": Json::string("user"),
      "rank": Json::number(400.0),
      "writable": Json::boolean(false),
    }),
    Json::object({
      "path": Json::string("\{home}/.agents/skills"),
      "source": Json::string("user"),
      "rank": Json::number(500.0),
      "writable": Json::boolean(false),
    }),
  ]
  ok_envelope(Json::object({ "roots": Json::array(roots) }))
}

///|
async fn do_skill_list_dir(req : Json) -> Json raise {
  let target = json_string(req, "path")
  if target == "" {
    return ok_envelope(Json::object({ "entries": Json::array([]) }))
  }
  let entries : Array[Json] = []
  let names : Array[String] = try {
    @fs.readdir(target, include_hidden=true)
  } catch {
    _ => return ok_envelope(Json::object({ "entries": Json::array([]) }))
  }
  for name in names {
    let entry_path = "\{target}/\{name}"
    let kind : @fs.FileKind = try {
      @fs.kind(entry_path)
    } catch {
      _ => continue
    }
    let entry_type = match kind {
      Directory => "directory"
      Regular => "file"
      _ => "other"
    }
    entries.push(
      Json::object({
        "name": Json::string(name),
        "entryType": Json::string(entry_type),
        "path": Json::string(entry_path),
      }),
    )
  }
  ok_envelope(Json::object({ "entries": Json::array(entries) }))
}

///|
async fn do_skill_read_text(req : Json) -> Json raise {
  let target = json_string(req, "path")
  if target == "" {
    return ok_envelope(Json::object({ "text": Json::null() }))
  }
  let text : String? = try {
    Some(@fs.read_file(target).text())
  } catch {
    _ => None
  }
  ok_envelope(
    Json::object({
      "text": match text {
        Some(value) => Json::string(value)
        None => Json::null()
      },
    }),
  )
}

///|
/// Placeholder dispatches for the registries that arrive with their own
/// milestones; both become real with the plugin/MCP integration.
async fn plugin_tool_dispatch(service : Service, req : Json) -> Json raise {
  let _ = service
  let entry_id = json_string(req, "entryId")
  raise Failure("plugin tool \"\{entry_id}\" handler registry is not wired yet")
}

///|
async fn mcp_tool_dispatch(service : Service, req : Json) -> Json raise {
  let server_name = json_string(req, "server")
  let tool = json_string(req, "tool")
  let args = match req {
    Object(fields) => fields.get("args").unwrap_or(Json::object(Map::new()))
    _ => Json::object(Map::new())
  }
  let raw = mcp_call(service, server_name, tool, args)
  let value : Json = try {
    @json.parse(raw)
  } catch {
    _ => error_envelope_msg("mcp tool call returned a non-object envelope")
  }
  value
}

///|
/// Map a registry error code to its HTTP status the way the JS host does:
/// `*/not-found` → 404, other `*/*` codes → 400; anything else → 500.
fn status_for_error(message : String) -> Int {
  if message.has_prefix("workspace/not-found") || message.has_prefix("mcp/unknown-server") || message.has_prefix("no such skill") || message.has_prefix("plugin/not-found") {
    return 404
  }
  if message.has_prefix("workspace/") || message.has_prefix("mcp/") || message.has_prefix("plugin/") || message.has_prefix("plugin-market/") {
    return 400
  }
  500
}

///|
fn error_text(error : Error) -> String {
  Show::to_string(error)
}
