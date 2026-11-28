// Local execution tools: bash, read, write, edit, glob, grep.
//
// Ported from the dsh kernel's tool contracts (`dsh-tool-bash`,
// `dsh-tool-fs`, `dsh-tool-fs-search`): the model-facing schemas, output
// envelopes, error texts, and truncation markers follow the reference; the
// process spawn / filesystem IO / search happen behind the single blocking
// `host_exec` seam, implemented host-side in the Node worker.
//
// Deviations from the reference, all deliberate:
// - One seam instead of separate executors, so every operation rides the
//   same JSON-in/JSON-out blocking import.
// - glob/grep are implemented host-side with JS RegExp over a recursive
//   walk (no bundled ripgrep binary); ripgrep-only regex constructs may
//   behave differently.
// - The read-before-write observation policy lives host-side (per worker,
//   keyed by resolved absolute path), not as a separate plugin.
// - Approval: the reference's local bash executor has no approval gate; here
//   `bash`/`write`/`edit` go through the pre-execute approval policy while
//   the read-only `read`/`glob`/`grep` are exempt (see `mount_interaction`).

///|
/// Tool names exempt from the approval gate (pure reads).
pub let local_readonly_tools : Array[String] = ["read", "glob", "grep"]

///|
/// Default / cap constants mirrored from the reference configurations.
fn local_default_timeout_ms() -> Int {
  120_000
}

///|
fn local_read_limit() -> Int {
  2000
}

///|
fn local_read_max_line_length() -> Int {
  2000
}

///|
fn local_read_max_bytes() -> Int {
  51_200
}

///|
fn local_glob_max_results() -> Int {
  100
}

///|
fn local_grep_max_matches() -> Int {
  250
}

///|
/// Resolve the live agent for a run context's scope key (same shape as the
/// interaction package's helper).
fn local_agent_of_scope(
  agents : @agent.AgentRegistry[HostService],
  scope : @scope.ScopeKey,
) -> @agent.Agent[HostService]? {
  for agent in agents.list() {
    if @scope.scope_of(agent.ctx()) == Some(scope) {
      return Some(agent)
    }
  }
  None
}

///|
/// The session working directory a tool call runs in: the session header's
/// cwd when set, otherwise empty (the host falls back to its own default).
fn local_session_cwd(
  agents : @agent.AgentRegistry[HostService],
  scope : @scope.ScopeKey?,
) -> String {
  match scope {
    None => ""
    Some(key) =>
      match local_agent_of_scope(agents, key) {
        Some(agent) =>
          match agent.session().header.cwd {
            Some(cwd) => cwd
            None => ""
          }
        None => ""
      }
  }
}

///|
/// Serialize one host_exec request: the operation, the session working
/// directory, and the operation's own fields. Pure, so the proxy tools'
/// wire shape is testable without the host.
fn local_exec_request(
  agents : @agent.AgentRegistry[HostService],
  scope : @scope.ScopeKey?,
  op : String,
  fields : Map[String, Json],
) -> String {
  fields["op"] = Json::string(op)
  fields["cwd"] = Json::string(local_session_cwd(agents, scope))
  Json::object(fields).stringify()
}

///|
/// Unwrap one host_exec response: its `data` payload, or a raise carrying the
/// host's error text (the pipeline turns raises into isError tool results).
fn host_exec_payload(raw : String) -> Json raise {
  match @json.parse(raw) {
    Object(entries) =>
      match entries.get("ok") {
        Some(True) =>
          match entries.get("data") {
            Some(data) => data
            _ => fail("host_exec response missing data")
          }
        _ =>
          match entries.get("error") {
            Some(String(message)) => fail(message)
            _ => fail("host_exec response failed")
          }
      }
    _ => fail("host_exec response is not an object")
  }
}

///|
/// Dispatch one host_exec request through the host seam and return its `data`
/// payload.
fn local_exec(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
  scope : @scope.ScopeKey?,
  op : String,
  fields : Map[String, Json],
) -> Json raise {
  host_exec_payload((io.exec)(local_exec_request(agents, scope, op, fields)))
}

///|
fn field_int(value : Json, key : String) -> Int? {
  match field(value, key) {
    Some(Number(n, ..)) => Some(n.to_int())
    _ => None
  }
}

///|
fn field_bool(value : Json, key : String) -> Bool {
  match field(value, key) {
    Some(True) => true
    _ => false
  }
}

///|
fn local_render_text(_args : Json, value : Json) -> Array[@llm.ContentBlock] {
  match value {
    String(text) => [@llm.Text({ text })]
    Object(_) =>
      match field(value, "text") {
        Some(String(text)) => [@llm.Text({ text })]
        _ => [@llm.Text({ text: value.stringify(), })]
      }
    other => [@llm.Text({ text: other.stringify(), })]
  }
}

///|
/// Build a define_tool record with the shared boilerplate for text tools.
fn local_text_tool(
  name : String,
  description : String,
  parameters : Json,
  execute : (Json, @tools.ToolRunContext) -> Json raise,
) -> @tools.ToolDefinition raise {
  @tools.define_tool({
    name,
    description,
    parameters,
    output: {
      schema: Json::object({ "type": Json::string("string") }),
      render: local_render_text,
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute,
  })
}

///|
/// Build a define_tool record whose canonical value is a structured object
/// carrying the model-facing `text` plus presentation payload fields: render
/// shows `text` and `presentation_meta` projects the replayable UI card.
fn local_structured_tool(
  name : String,
  description : String,
  parameters : Json,
  schema : Json,
  presentation_meta : (Json, Json) -> Json,
  execute : (Json, @tools.ToolRunContext) -> Json raise,
) -> @tools.ToolDefinition raise {
  @tools.define_tool({
    name,
    description,
    parameters,
    output: {
      schema,
      render: local_render_text,
      presentation_meta: Some(presentation_meta),
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute,
  })
}

///|
/// Merge presentation payload fields with the model-facing `text` into one
/// canonical output value.
fn local_value(text : String, extra : Map[String, Json]) -> Json {
  extra["text"] = Json::string(text)
  Json::object(extra)
}

// --- bash -------------------------------------------------------------------

///|
fn local_bash_tool(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
  jobs : @jobs.LocalJobRegistry[HostService],
) -> @tools.ToolDefinition raise {
  local_text_tool(
    "bash",
    "Run a shell command via `bash -c` in the session working directory. Each call is a fresh, stateless process. Non-zero exit codes are reported in the output (an `[exit code: N]` line), not raised as errors.",
    Json::object({
      "description": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Clear, concise description of what this command does in active voice, 5-10 words.",
        ),
      }),
      "command": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string("The bash command to run."),
      }),
      "timeoutMs": Json::object({
        "type": Json::string("number"),
        "description": Json::string(
          "Optional timeout in milliseconds (default 120000, capped at 600000).",
        ),
      }),
      "workdir": Json::object({
        "type": Json::string("string"),
        "description": Json::string(
          "Optional working directory, relative to the session working directory.",
        ),
      }),
      "run_in_background": Json::object({
        "type": Json::string("boolean"),
        "description": Json::string(
          "Start the command as a background job instead of waiting; read its output with job_output.",
        ),
      }),
    }),
    fn(args, exec) {
      let command = field_string(args, "command").unwrap_or("")
      if command == "" {
        raise Failure("invalid command: expected a non-empty string")
      }
      if field_bool(args, "run_in_background") {
        return Json::string(
          job_start_bash_background(io, agents, jobs, exec, command),
        )
      }
      let fields : Map[String, Json] = Map::new()
      fields["command"] = Json::string(command)
      match field_int(args, "timeoutMs") {
        Some(timeout) =>
          if timeout <= 0 {
            raise Failure(
              "invalid timeoutMs: expected a positive number, got \{timeout}",
            )
          } else {
            fields["timeoutMs"] = Json::number(timeout.to_double())
          }
        None => ()
      }
      match field_string(args, "workdir") {
        Some(workdir) => fields["workdir"] = Json::string(workdir)
        None => ()
      }
      let data = local_exec(io, agents, exec.agent, "shell", fields)
      Json::string(local_format_shell(data))
    },
  )
}

///|
/// The reference output envelope: stdout, a `[stderr]` section, then the
/// conditional marker lines. Non-zero exit is a result, not an error.
fn local_format_shell(data : Json) -> String raise {
  let stdout = field_string(data, "stdout").unwrap_or("")
  let stderr = field_string(data, "stderr").unwrap_or("")
  let exit_code = field_int(data, "exitCode").unwrap_or(-1)
  let signal = field_string(data, "signal").unwrap_or("")
  let timed_out = field_bool(data, "timedOut")
  let truncated = field_bool(data, "stdoutTruncated") ||
    field_bool(data, "stderrTruncated")
  let timeout_ms = field_int(data, "timeoutMs").unwrap_or(
    local_default_timeout_ms(),
  )
  let parts : Array[String] = []
  if stdout != "" {
    parts.push(stdout)
  }
  if stderr != "" {
    parts.push("[stderr]")
    parts.push(stderr)
  }
  if stdout == "" && stderr == "" {
    parts.push("(no output)")
  }
  if truncated {
    parts.push("[output truncated]")
  }
  if timed_out {
    parts.push("[timed out after \{timeout_ms}ms]")
  }
  if signal != "" {
    parts.push("[killed by signal: \{signal}]")
  } else if exit_code != 0 {
    parts.push("[exit code: \{exit_code}]")
  }
  parts.join("\n")
}

// --- read -------------------------------------------------------------------

///|
/// The read output value schema: the model-facing `text` plus the structured
/// line window the read card projects.
fn local_read_output_schema() -> Json {
  Json::object({
    "type": Json::string("object"),
    "additionalProperties": Json::boolean(false),
    "properties": Json::object({
      "text": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
      }),
      "path": Json::object({ "type": Json::string("string") }),
      "offset": Json::object({ "type": Json::string("integer") }),
      "totalLines": Json::object({ "type": Json::string("integer") }),
      "lines": Json::object({
        "type": Json::string("array"),
        "items": Json::object({ "type": Json::string("json") }),
      }),
    }),
  })
}

///|
fn local_read_tool(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
) -> @tools.ToolDefinition raise {
  local_structured_tool(
    "read",
    "Read a UTF-8 text file with line numbers. Supports 1-based offset and a line limit (default and cap 2000 lines); long lines and large files are truncated.",
    Json::object({
      "file_path": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Path to the file, relative to the session working directory or absolute.",
        ),
      }),
      "offset": Json::object({
        "type": Json::string("number"),
        "description": Json::string("1-based first line to read (default 1)."),
      }),
      "limit": Json::object({
        "type": Json::string("number"),
        "description": Json::string(
          "Number of lines to read (default and cap 2000).",
        ),
      }),
    }),
    local_read_output_schema(),
    fn(_args, value) {
      Json::object({
        "path": field(value, "path").unwrap_or(Json::string("")),
        "offset": field(value, "offset").unwrap_or(Json::number(1.0)),
        "totalLines": field(value, "totalLines").unwrap_or(Json::number(0.0)),
        "lines": field(value, "lines").unwrap_or(Json::array([])),
      })
    },
    fn(args, exec) {
      let path = field_string(args, "file_path").unwrap_or("")
      if path == "" {
        raise Failure("invalid file_path: expected a non-empty string")
      }
      let fields : Map[String, Json] = Map::new()
      fields["path"] = Json::string(path)
      match field_int(args, "offset") {
        Some(offset) => fields["offset"] = Json::number(offset.to_double())
        None => ()
      }
      let limit = match field_int(args, "limit") {
        Some(limit) =>
          if limit <= 0 {
            raise Failure(
              "invalid limit: expected a positive number, got \{limit}",
            )
          } else if limit > local_read_limit() {
            local_read_limit()
          } else {
            limit
          }
        None => local_read_limit()
      }
      fields["limit"] = Json::number(limit.to_double())
      fields["maxLineLength"] = Json::number(
        local_read_max_line_length().to_double(),
      )
      fields["maxBytes"] = Json::number(local_read_max_bytes().to_double())
      let data = local_exec(io, agents, exec.agent, "read", fields)
      let start = field_int(data, "startLine").unwrap_or(1)
      let total = field_int(data, "totalLines").unwrap_or(0)
      let lines : Array[Json] = match field(data, "lines") {
        Some(Array(items)) => {
          let collected : Array[Json] = []
          let mut number = start
          for item in items {
            match item {
              String(line) => {
                let entry : Map[String, Json] = Map::new()
                entry["number"] = Json::number(number.to_double())
                entry["text"] = Json::string(line)
                collected.push(Json::object(entry))
                number = number + 1
              }
              _ => ()
            }
          }
          collected
        }
        _ => []
      }
      let text = local_format_read(path, data)
      let extra : Map[String, Json] = Map::new()
      extra["path"] = Json::string(path)
      extra["offset"] = Json::number(start.to_double())
      extra["totalLines"] = Json::number(total.to_double())
      extra["lines"] = Json::array(lines)
      local_value(text, extra)
    },
  )
}

///|
/// The reference envelope: path/type headers, `<content>` with `n: line`
/// prefixes, and one of three footers (byte-capped, paginated, or EOF).
fn local_format_read(path : String, data : Json) -> String raise {
  let lines : Array[String] = match field(data, "lines") {
    Some(Array(items)) => {
      let collected : Array[String] = []
      for item in items {
        match item {
          String(line) => collected.push(line)
          _ => ()
        }
      }
      collected
    }
    _ => []
  }
  let start = field_int(data, "startLine").unwrap_or(1)
  let total = field_int(data, "totalLines").unwrap_or(0)
  let end = start + lines.length() - 1
  let next = end + 1
  let footer = if field_bool(data, "bytesTruncated") {
    "(Output capped. Showing lines \{start}-\{end}. Use offset=\{next} to continue.)"
  } else if end < total {
    "(Showing lines \{start}-\{end} of \{total}. Use offset=\{next} to continue.)"
  } else {
    "(End of file - total \{total} lines)"
  }
  let numbered : Array[String] = []
  let mut index = start
  for line in lines {
    numbered.push("\{index}: \{line}")
    index = index + 1
  }
  let body = numbered.join("\n")
  let content = if body == "" { footer } else { "\{body}\n\n\{footer}" }
  "<path>\{path}</path>\n<type>file</type>\n<content>\n\{content}\n</content>"
}

// --- write ------------------------------------------------------------------

///|
/// The write/edit output value schema: model-facing `text` plus the result-time
/// diff the UI projects as a file-change card.
fn local_write_output_schema() -> Json {
  Json::object({
    "type": Json::string("object"),
    "additionalProperties": Json::boolean(false),
    "properties": Json::object({
      "text": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
      }),
      "path": Json::object({ "type": Json::string("string") }),
      "created": Json::object({ "type": Json::string("boolean") }),
      "count": Json::object({ "type": Json::string("integer") }),
      "diff": Json::object({ "type": Json::string("json") }),
    }),
  })
}

///|
/// Project the diff payload of a write/edit value onto the wire card.
fn local_diff_meta(_args : Json, value : Json) -> Json {
  let fields : Map[String, Json] = Map::new()
  fields["card"] = Json::string("diff")
  fields["path"] = field(value, "path").unwrap_or(Json::string(""))
  match field(value, "diff") {
    Some(diff) => fields["diff"] = diff
    None => ()
  }
  Json::object(fields)
}

///|
fn local_write_tool(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
) -> @tools.ToolDefinition raise {
  local_structured_tool(
    "write",
    "Create or fully replace a UTF-8 text file. Overwriting an existing file requires reading it first (with `read`) in this session.",
    Json::object({
      "file_path": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Path to the file, relative to the session working directory or absolute.",
        ),
      }),
      "content": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string("The full file content to write."),
      }),
    }),
    local_write_output_schema(),
    local_diff_meta,
    fn(args, exec) {
      let path = field_string(args, "file_path").unwrap_or("")
      if path == "" {
        raise Failure("invalid file_path: expected a non-empty string")
      }
      let content = field_string(args, "content").unwrap_or("")
      let fields : Map[String, Json] = Map::new()
      fields["path"] = Json::string(path)
      fields["content"] = Json::string(content)
      let data = local_exec(io, agents, exec.agent, "write", fields)
      let resolved = field_string(data, "path").unwrap_or(path)
      let verb = if field_bool(data, "created") {
        "Created file"
      } else {
        "Updated file"
      }
      let extra : Map[String, Json] = Map::new()
      extra["path"] = Json::string(resolved)
      extra["created"] = Json::boolean(field_bool(data, "created"))
      match field(data, "diff") {
        Some(diff) => extra["diff"] = diff
        None => ()
      }
      local_value(
        "<path>\{resolved}</path>\n<type>file</type>\n<content>\n\{verb}\n</content>",
        extra,
      )
    },
  )
}

// --- edit -------------------------------------------------------------------

///|
fn local_edit_tool(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
) -> @tools.ToolDefinition raise {
  local_structured_tool(
    "edit",
    "Edit a UTF-8 text file by exact literal string replacement. `old_string` must match exactly once unless `replace_all` is set. The file must have been read first (with `read`) in this session.",
    Json::object({
      "file_path": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Path to the file, relative to the session working directory or absolute.",
        ),
      }),
      "old_string": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string("The exact text to replace."),
      }),
      "new_string": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "The replacement text (empty string deletes the matched text).",
        ),
      }),
      "replace_all": Json::object({
        "type": Json::string("boolean"),
        "description": Json::string(
          "Replace every occurrence instead of requiring a unique match.",
        ),
      }),
    }),
    local_write_output_schema(),
    local_diff_meta,
    fn(args, exec) {
      let path = field_string(args, "file_path").unwrap_or("")
      if path == "" {
        raise Failure("invalid file_path: expected a non-empty string")
      }
      let old_string = field_string(args, "old_string").unwrap_or("")
      if old_string == "" {
        raise Failure("old_string must be a non-empty string")
      }
      let new_string = field_string(args, "new_string").unwrap_or("")
      if old_string == new_string {
        raise Failure("old_string and new_string must differ")
      }
      let fields : Map[String, Json] = Map::new()
      fields["path"] = Json::string(path)
      fields["oldString"] = Json::string(old_string)
      fields["newString"] = Json::string(new_string)
      fields["replaceAll"] = Json::boolean(field_bool(args, "replace_all"))
      let data = local_exec(io, agents, exec.agent, "edit", fields)
      let resolved = field_string(data, "path").unwrap_or(path)
      let count = field_int(data, "count").unwrap_or(1)
      let body = if count > 1 {
        "The file \{resolved} has been updated. All occurrences were successfully replaced."
      } else {
        "The file \{resolved} has been updated successfully."
      }
      let extra : Map[String, Json] = Map::new()
      extra["path"] = Json::string(resolved)
      extra["count"] = Json::number(count.to_double())
      match field(data, "diff") {
        Some(diff) => extra["diff"] = diff
        None => ()
      }
      local_value(body, extra)
    },
  )
}

// --- glob -------------------------------------------------------------------

///|
/// The glob output value schema: model-facing `text` plus the path list the
/// search card projects.
fn local_glob_output_schema() -> Json {
  Json::object({
    "type": Json::string("object"),
    "additionalProperties": Json::boolean(false),
    "properties": Json::object({
      "text": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
      }),
      "paths": Json::object({
        "type": Json::string("array"),
        "required": Json::boolean(true),
        "items": Json::object({ "type": Json::string("string") }),
      }),
      "truncated": Json::object({ "type": Json::string("boolean") }),
      "total": Json::object({ "type": Json::string("integer") }),
    }),
  })
}

///|
fn local_glob_tool(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
) -> @tools.ToolDefinition raise {
  local_structured_tool(
    "glob",
    "Find files by glob pattern under the session working directory. A pattern without `/` matches file names at any depth; results are sorted by modification time (newest first) and capped.",
    Json::object({
      "pattern": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Glob pattern, e.g. `*.ts` or `src/**/*_test.mbt`.",
        ),
      }),
      "path": Json::object({
        "type": Json::string("string"),
        "description": Json::string(
          "Optional directory to search (default: the session working directory).",
        ),
      }),
    }),
    local_glob_output_schema(),
    fn(_args, value) {
      Json::object({
        "shape": Json::string("paths"),
        "paths": field(value, "paths").unwrap_or(Json::array([])),
        "truncated": field(value, "truncated").unwrap_or(Json::boolean(false)),
        "total": field(value, "total").unwrap_or(Json::number(0.0)),
      })
    },
    fn(args, exec) {
      let pattern = field_string(args, "pattern").unwrap_or("")
      if pattern == "" {
        raise Failure("invalid pattern: expected a non-empty string")
      }
      let fields : Map[String, Json] = Map::new()
      fields["pattern"] = Json::string(pattern)
      match field_string(args, "path") {
        Some(path) => fields["path"] = Json::string(path)
        None => ()
      }
      fields["maxResults"] = Json::number(local_glob_max_results().to_double())
      let data = local_exec(io, agents, exec.agent, "glob", fields)
      let paths : Array[Json] = match field(data, "files") {
        Some(Array(items)) => items
        _ => []
      }
      let extra : Map[String, Json] = Map::new()
      extra["paths"] = Json::array(paths)
      extra["truncated"] = Json::boolean(field_bool(data, "truncated"))
      extra["total"] = Json::number(
        field_int(data, "total").unwrap_or(0).to_double(),
      )
      local_value(
        local_format_list(data, "No files found", local_glob_max_results()),
        extra,
      )
    },
  )
}

///|
/// Shared rendering for the list-shaped tools (glob): one path per line,
/// a shared "none" fallback, and a truncation footer.
fn local_format_list(data : Json, empty : String, cap : Int) -> String raise {
  let files : Array[String] = match field(data, "files") {
    Some(Array(items)) => {
      let collected : Array[String] = []
      for item in items {
        match item {
          String(path) => collected.push(path)
          _ => ()
        }
      }
      collected
    }
    _ => []
  }
  if files.length() == 0 {
    return empty
  }
  let body = files.join("\n")
  if field_bool(data, "truncated") {
    "\{body}\n(Result list capped at \{cap} entries.)"
  } else {
    body
  }
}

// --- grep -------------------------------------------------------------------

///|
/// The grep output value schema: model-facing `text` plus the per-file match
/// groups the search card projects.
fn local_grep_output_schema() -> Json {
  Json::object({
    "type": Json::string("object"),
    "additionalProperties": Json::boolean(false),
    "properties": Json::object({
      "text": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
      }),
      "files": Json::object({
        "type": Json::string("array"),
        "required": Json::boolean(true),
        "items": Json::object({ "type": Json::string("json") }),
      }),
      "truncated": Json::object({ "type": Json::string("boolean") }),
      "total": Json::object({ "type": Json::string("integer") }),
      "filesSearched": Json::object({ "type": Json::string("integer") }),
    }),
  })
}

///|
fn local_grep_tool(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
) -> @tools.ToolDefinition raise {
  local_structured_tool(
    "grep",
    "Search file contents with a regular expression under the session working directory. Results are grouped per file as `Line <N>: <preview>` and capped.",
    Json::object({
      "pattern": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string("Regular expression to search for."),
      }),
      "path": Json::object({
        "type": Json::string("string"),
        "description": Json::string(
          "Optional file or directory to search (default: the session working directory).",
        ),
      }),
      "include": Json::object({
        "type": Json::string("string"),
        "description": Json::string(
          "Optional single glob filter on file paths, e.g. `*.mbt`.",
        ),
      }),
    }),
    local_grep_output_schema(),
    fn(_args, value) {
      Json::object({
        "shape": Json::string("matches"),
        "files": field(value, "files").unwrap_or(Json::array([])),
        "truncated": field(value, "truncated").unwrap_or(Json::boolean(false)),
        "total": field(value, "total").unwrap_or(Json::number(0.0)),
      })
    },
    fn(args, exec) {
      let pattern = field_string(args, "pattern").unwrap_or("")
      if pattern == "" {
        raise Failure("invalid pattern: expected a non-empty string")
      }
      let fields : Map[String, Json] = Map::new()
      fields["pattern"] = Json::string(pattern)
      match field_string(args, "path") {
        Some(path) => fields["path"] = Json::string(path)
        None => ()
      }
      match field_string(args, "include") {
        Some(include) => fields["include"] = Json::string(include)
        None => ()
      }
      fields["maxMatches"] = Json::number(local_grep_max_matches().to_double())
      let data = local_exec(io, agents, exec.agent, "grep", fields)
      // Group the flat match list per file: `{ file, matches: [{ lineNumber,
      // line }] }` — the wire shape the search card consumes.
      let files : Array[Json] = match field(data, "matches") {
        Some(Array(items)) => {
          let groups : Array[(String, Array[Json])] = []
          for entry in items {
            let file = field_string(entry, "file").unwrap_or("")
            let line_no = field_int(entry, "line").unwrap_or(0)
            let line_text = field_string(entry, "text").unwrap_or("")
            let target : Array[Json] = match groups.last() {
              Some((current, lines)) if current == file => lines
              _ => {
                let lines : Array[Json] = []
                groups.push((file, lines))
                lines
              }
            }
            let line : Map[String, Json] = Map::new()
            line["lineNumber"] = Json::number(line_no.to_double())
            line["line"] = Json::string(line_text)
            target.push(Json::object(line))
          }
          let collected : Array[Json] = []
          for group in groups {
            let (file, matches) = group
            let entry : Map[String, Json] = Map::new()
            entry["path"] = Json::string(file)
            entry["matches"] = Json::array(matches)
            collected.push(Json::object(entry))
          }
          collected
        }
        _ => []
      }
      let extra : Map[String, Json] = Map::new()
      extra["files"] = Json::array(files)
      extra["truncated"] = Json::boolean(field_bool(data, "truncated"))
      extra["total"] = Json::number(
        field_int(data, "total").unwrap_or(0).to_double(),
      )
      extra["filesSearched"] = Json::number(
        field_int(data, "filesSearched").unwrap_or(0).to_double(),
      )
      local_value(local_format_grep(data, local_grep_max_matches()), extra)
    },
  )
}

///|
/// The reference shape: matches grouped per file, `Line <N>: <preview>`.
fn local_format_grep(data : Json, cap : Int) -> String raise {
  let matches : Array[Json] = match field(data, "matches") {
    Some(Array(items)) => items
    _ => []
  }
  if matches.length() == 0 {
    return "No matches found"
  }
  let parts : Array[String] = []
  let mut current_file = ""
  for entry in matches {
    let file = field_string(entry, "file").unwrap_or("")
    if file != current_file {
      parts.push("\{file}:")
      current_file = file
    }
    let line = field_int(entry, "line").unwrap_or(0)
    let text = field_string(entry, "text").unwrap_or("")
    parts.push("  Line \{line}: \{text}")
  }
  let body = parts.join("\n")
  if field_bool(data, "truncated") {
    "\{body}\n(Result list capped at \{cap} matches.)"
  } else {
    body
  }
}

///|
/// Register the six local tools on the shared runtime. Called once from
/// `host_build` after `mount_interaction`; the approval gate in
/// `mount_interaction` treats `local_readonly_tools` as exempt.
fn mount_local_tools(state : HostState) -> Unit raise {
  let runtime = state.tools
  let io = state.io
  let tools : Array[@tools.ToolDefinition] = [
    local_bash_tool(io, state.agents, state.jobs),
    local_read_tool(io, state.agents),
    local_write_tool(io, state.agents),
    local_edit_tool(io, state.agents),
    local_glob_tool(io, state.agents),
    local_grep_tool(io, state.agents),
  ]
  for tool in tools {
    match runtime.register(tool) {
      Ok(_) => ()
      Err(error) =>
        fail("local tool \"\{tool.name}\" register failed: \{error}")
    }
  }
}
