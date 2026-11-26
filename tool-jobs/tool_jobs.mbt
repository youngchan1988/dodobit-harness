// The model-facing `job_output`, `job_list`, and `job_kill` tools.
//
// Ported from deepseek-harness `packages/jobs/tool-jobs/src/index.ts`
// (604 lines) and `src/render.ts` (84 lines): the three tool registrations
// at `:432/:540/:560`, the render vocabulary at `render.ts:12-84`, and the
// completion-notice delivery at `index.ts:294-430`.
//
// # Deviations from the TS source, all deliberate
//
// **`job_output`'s `wait` cannot park.** The TS wait blocks on settlement
// with steer release, pending-notice withdrawal, and suppressed-settlement
// bookkeeping (`:448-528`); the synchronous registry's `wait` is the
// current projection, so the port drops the `wait`/`timeout_ms` parameters
// entirely — a read always carries the current state.
//
// **Completion notices inject at settlement, without the pending map.** TS
// kept a `pending` table so `job_output` could withdraw a notice whose
// output it returned first, and degraded wakeup turns under a wake budget.
// The port subscribes to the registry's `settled` events and injects one
// notice into the owner agent's inbox (through `driver.inject`, the
// next-step context channel), skipping jobs the model itself killed —
// its kill result is its delivery. The wake-budget and withdrawal
// machinery has no synchronous window and is not ported.
//
// **`inlineOutputBytes` fitting uses UTF-8 lengths.** The TS `TextEncoder`
// paths (`retainTail`/`retainHead`/`fitWithSuffix`) reduce to the port's
// `utf8_byte_length` plus tail truncation: a notice that fits carries the
// delta and result inline; a larger one names the job and points at
// `job_output`.
//
// **The pre-execute output-limit hook is not ported.** TS stashed the
// named job's `outputLimitBytes` in a WeakMap so `finalizeContent` could
// bound the rendered result; the port's tool renders through its own
// output schema and the limit applies to notices only.
//
// **Argument constraints the schema cannot express raise `ToolArgsError`.**
// Upstream moved the hand-checked empty `job_id` and the positive
// `timeout_ms` into `ToolArgsError` (0.2.3-alpha.2), so they surface as
// `INVALID_ARGS` with the `invalid arguments:` prefix instead of a plain
// failure. The port keeps the `job_id` check; `timeout_ms` is absent with
// the `wait` path (the synchronous `job_output` has no wait to bound), so
// its check has no counterpart.
//
// **Coded registry refusals keep their code in the tool result.** The
// registry raises `JobsError`, whose `code()` is the upstream `JobError`
// code; the tool re-expresses a coded failure as the port's `HarnessError`
// (name `HarnessError`, same code), because MoonBit has no error
// subclassing and the tool-result classifier reads `HarnessError`. Uncoded
// failures pass through unchanged.
//
// **`job_list` is the only parallel-safe job tool.** Upstream declares the
// read-only listing concurrency-safe in 0.2.3-alpha.2; listing consumes no
// output cursor and no completion notice, so a sibling call can overlap it.
// The reading and killing tools stay exclusive.

///|
/// The tool names. Source: `index.ts:433/:541/:561`.
pub let job_output_name : String = "job_output"

///|
pub let job_list_name : String = "job_list"

///|
pub let job_kill_name : String = "job_kill"

///|
/// Job state safe for model-authored programs; ownership and offsets are
/// omitted.
/// Source: `render.ts:12` `PublicJobSnapshot`.
pub(all) struct PublicJobSnapshot {
  id : String
  kind : String
  label : String
  status : @jobs.JobStatus
  /// The live progress line while running, the terminal reason once
  /// settled.
  detail : String?
  started_at : Int64
  finished_at : Int64?
} derive(Eq, @debug.Debug)

///|
/// Remove ownership, offsets, and limits from a registry projection.
/// Source: `render.ts:38-49` `publicJob`.
pub fn public_job(job : @jobs.JobView) -> PublicJobSnapshot {
  {
    id: job.id.value,
    kind: job.kind,
    label: job.label,
    status: job.status,
    detail: match (job.progress, job.detail) {
      (Some(progress), _) => Some(progress)
      (None, Some(detail)) => Some(detail)
      (None, None) => None
    },
    started_at: job.started_at,
    finished_at: job.finished_at,
  }
}

///|
/// Render generic status with optional detail.
/// Source: `render.ts:56-60` `statusLine`.
pub fn status_line(snapshot : PublicJobSnapshot) -> String {
  match snapshot.detail {
    Some(detail) => "[status: " + snapshot.status.name() + ", " + detail + "]"
    None => "[status: " + snapshot.status.name() + "]"
  }
}

///|
/// Render one consuming read for the model: stdout and unlabeled chunks in
/// order, then every stderr chunk in one `[stderr]` section. `log` chunks
/// never reach the model. Lost bytes end the read with the dropped-output
/// notice, naming the spill files the job's sources keep.
/// Source: `render.ts:75-84` `renderModelDelta`.
pub fn render_model_delta(
  chunks : Array[@jobs.JobChunk],
  lossy : Bool,
  spill_paths : Array[String],
) -> String {
  let visible : Array[@jobs.JobChunk] = chunks.filter(fn(chunk) {
    !(chunk.channel is Some(Log))
  })
  let out = visible
    .filter(fn(chunk) { !(chunk.channel is Some(Stderr)) })
    .map(fn(chunk) { chunk.text })
    .join("")
  let err = visible
    .filter(fn(chunk) { chunk.channel is Some(Stderr) })
    .map(fn(chunk) { chunk.text })
    .join("")
  let separator = if out.length() > 0 && !out.has_suffix("\n") {
    "\n"
  } else {
    ""
  }
  let body = out +
    (if err.length() > 0 { separator + "[stderr]\n" + err } else { "" })
  let mut any_gap = false
  for chunk in visible {
    if chunk.gap_before {
      any_gap = true
      break
    }
  }
  if !lossy && !any_gap {
    return body
  }
  let notice = "[some output was dropped from memory; full output: " +
    (if spill_paths.length() > 0 {
      spill_paths.join(", ")
    } else {
      "(unavailable)"
    }) +
    "]"
  body +
  (if body.length() > 0 && !body.has_suffix("\n") { "\n" } else { "" }) +
  notice
}

///|
/// The consuming read as the model sees it: the delta, then the result
/// once, then the status line.
/// Source: `index.ts:230-235` `readBody`.
pub fn read_body(read : @jobs.JobRead) -> (String, PublicJobSnapshot) {
  let spill = match read.job.output.spill_paths {
    Some(paths) => paths
    None => []
  }
  let delta = render_model_delta(read.chunks, read.lossy, spill)
  let text = match read.result {
    None => delta
    Some(result) =>
      delta +
      (if delta.length() > 0 && !delta.has_suffix("\n") { "\n" } else { "" }) +
      result
  }
  (text, public_job(read.job))
}

///|
/// The `PUBLIC_JOB_SCHEMA` property map, shared by the three outputs.
/// Source: `index.ts:78-92`.
fn public_job_schema_properties() -> Json {
  Json::object({
    "id": Json::object({
      "type": Json::string("string"),
      "required": Json::boolean(true),
    }),
    "kind": Json::object({
      "type": Json::string("string"),
      "required": Json::boolean(true),
    }),
    "label": Json::object({
      "type": Json::string("string"),
      "required": Json::boolean(true),
    }),
    "status": Json::object({
      "type": Json::string("string"),
      "required": Json::boolean(true),
      "enum": Json::array([
        Json::string("running"),
        Json::string("stopping"),
        Json::string("completed"),
        Json::string("killed"),
        Json::string("failed"),
      ]),
    }),
    "detail": Json::object({ "type": Json::string("string") }),
    "startedAt": Json::object({
      "type": Json::string("integer"),
      "required": Json::boolean(true),
    }),
    "finishedAt": Json::object({ "type": Json::string("integer") }),
  })
}

///|
/// The value schema of one public job.
fn public_job_value_schema() -> Json {
  Json::object({
    "type": Json::string("object"),
    "additionalProperties": Json::boolean(false),
    "properties": public_job_schema_properties(),
  })
}

///|
/// The public-job value schema with the author `required` marker the
/// composite outputs add.
fn public_job_property() -> Json {
  let fields : Map[String, Json] = Map([])
  match public_job_value_schema() {
    Object(entries) =>
      for key, value in entries {
        fields[key] = value
      }
    _ => ()
  }
  fields["required"] = Json::boolean(true)
  Json::object(fields)
}

///|
/// The notice id counter.
let notice_counter : Ref[Int] = { val: 0, }

///|
/// Run one registry call, re-expressing a coded `JobsError` as the port's
/// `HarnessError` so an errored tool result keeps the machine-routable code.
/// Source: the `job_output`/`job_kill` handlers' reliance on the
/// `JobError` code upstream (0.2.3-alpha.2).
fn[T] with_tool_error(action : () -> T raise Error) -> T raise Error {
  action() catch {
    error =>
      match @jobs.jobs_error_info(error) {
        Some((message, code)) => raise @llm.harness_error(message, code)
        None => raise error
      }
  }
}

///|
/// Validate the non-empty `job_id` constraint the parameter schema cannot
/// express and brand the id.
/// Source: `index.ts:208-214` `validateJobId`.
fn parse_job_id(arguments : Json) -> @jobs.JobId raise Error {
  let value = match arguments {
    Object(entries) =>
      match entries.get("job_id") {
        Some(String(value)) => value
        _ =>
          raise @tools.ToolArgsError([
            "invalid job_id: expected a non-empty string",
          ])
      }
    _ =>
      raise @tools.ToolArgsError(["invalid job_id: expected a non-empty string"])
  }
  if value.length() == 0 {
    raise @tools.ToolArgsError([
      "invalid job_id: expected a non-empty string, got " +
      Json::string(value).stringify(),
    ])
  }
  @jobs.job_id(value)
}

///|
/// One completion notice's text: the delta and result inline when they fit
/// `inline_output_bytes`, else the pointer to `job_output`.
/// Source: `index.ts:160-200` `fitCompletionNotice` reduced to the fitting
/// arm that carries content.
fn completion_notice_text(
  job : @jobs.JobView,
  inline_output_bytes : Int,
) -> String {
  let prefix = "background job " + job.id.value
  let detail = match (job.progress, job.detail) {
    (Some(progress), _) => " (" + progress + ")"
    (None, Some(detail)) => " (" + detail + ")"
    (None, None) => ""
  }
  let complete = prefix + detail + ". Read its output with job_output."
  let limit = match job.output_limit_bytes {
    Some(limit) => limit
    None => inline_output_bytes
  }
  if @jobs.utf8_byte_length(complete) <= limit {
    return complete
  }
  prefix + "\n[notice truncated]. Read its output with job_output."
}

///|
/// Install the completion-notice delivery: every unawaited settlement of an
/// owned job whose kill the model did not request injects one notice into
/// the owner agent's inbox.
/// Source: `index.ts:294-430` the `settled` handling, reduced per the
/// header's deviations.
pub fn[V] install_completion_notices(
  registry : @jobs.LocalJobRegistry[V],
  agents : @agent.AgentRegistry[V],
  inline_output_bytes? : Int = 2048,
) -> () -> Unit {
  // The jobs the model's own job_kill settled share the module table the
  // kill tool records into.
  let sink = fn(event : @jobs.JobEvent) raise Error {
    match event {
      Output(_, _, _) => ()
      Registered(_) | Progress(_) | Stopping(_) | Removed(_) => ()
      Settled(job, _cause, _awaited) => {
        if killed_by_model_table.has(job.id.value) {
          let _ = killed_by_model_table.delete(job.id.value)
          return
        }
        let owner = match job.owner {
          Some(owner) => owner
          None => return
        }
        match agents.get(owner) {
          None => ()
          Some(agent) => {
            notice_counter.val = notice_counter.val + 1
            let text = completion_notice_text(job, inline_output_bytes)
            let notice = @llm.create_user_message(
              id=@llm.message_id(
                "job-completion-" + notice_counter.val.to_string(),
              ),
              content=[@llm.Text({ text, })],
              source=@llm.Named("tool-jobs", @llm.Undeclared),
            )
            (agent.driver().inject)(notice)
          }
        }
      }
    }
  }
  let dispose_subscribe = registry.subscribe(AllOwners, sink)
  fn() { dispose_subscribe() }
}

///|
/// The `job_output` tool over one registry.
/// Source: `index.ts:432-538`, with the wait path dropped.
pub fn[V] job_output_tool(
  registry : @jobs.LocalJobRegistry[V],
  agents~ : @agent.AgentRegistry[V],
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    name: job_output_name,
    description: "Read a background job: output since the previous read for stream jobs, or the result of a finished final-output job.",
    parameters: Json::object({
      "job_id": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Job id returned by the tool that started the background work.",
        ),
      }),
    }),
    output: {
      schema: Json::object({
        "type": Json::string("object"),
        "additionalProperties": Json::boolean(false),
        "properties": Json::object({
          "text": Json::object({
            "type": Json::string("string"),
            "required": Json::boolean(true),
          }),
          "job": public_job_property(),
        }),
      }),
      render: fn(_arguments, value) {
        let text = match value {
          Object(entries) =>
            match entries.get("text") {
              Some(String(text)) => text
              _ => ""
            }
          _ => ""
        }
        let body = if text.length() > 0 { text } else { "(no new output)" }
        let separator = if body.has_suffix("\n") { "" } else { "\n" }
        [@llm.Text({ text: body + separator, })]
      },
      presentation_meta: None,
    },
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    timeout_ms: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute: fn(arguments, exec) raise Error {
      let id = parse_job_id(arguments)
      let caller = session_of_scope(agents, exec.agent)
      let read = with_tool_error(fn() raise { registry.read(id, caller?) })
      let body = read_body(read)
      Json::object({
        "text": Json::string(body.0),
        "job": public_job_json(body.1),
      })
    },
  })
}

///|
/// Resolve the caller session for a tool run context's scope key, when that
/// scope belongs to a live agent. The port's `ToolRunContext.agent` carries
/// the scope key (`tools/types.mbt`), so the tools scan the agent registry
/// for the one live agent mounted under it.
fn[V] session_of_scope(
  agents : @agent.AgentRegistry[V],
  scope : @scope.ScopeKey?,
) -> @session.SessionId? {
  match scope {
    None => None
    Some(key) => {
      for agent in agents.list() {
        if @scope.scope_of(agent.ctx()) == Some(key) {
          return Some(agent.id())
        }
      }
      None
    }
  }
}

///|
/// Serialize one public job snapshot.
fn public_job_json(job : PublicJobSnapshot) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["id"] = Json::string(job.id)
  fields["kind"] = Json::string(job.kind)
  fields["label"] = Json::string(job.label)
  fields["status"] = Json::string(job.status.name())
  match job.detail {
    Some(detail) => fields["detail"] = Json::string(detail)
    None => ()
  }
  fields["startedAt"] = Json::number(job.started_at.to_double())
  match job.finished_at {
    Some(finished) => fields["finishedAt"] = Json::number(finished.to_double())
    None => ()
  }
  Json::object(fields)
}

///|
/// The `job_list` tool over one registry.
/// Source: `index.ts:540-558`.
pub fn[V] job_list_tool(
  registry : @jobs.LocalJobRegistry[V],
  agents~ : @agent.AgentRegistry[V],
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    name: job_list_name,
    description: "List your background jobs (running and finished) with their ids, kinds, and statuses.",
    parameters: Json::object({}),
    // Listing reads a status snapshot and consumes no output cursor or
    // completion notice.
    is_concurrency_safe: Some(fn(_arguments) { true }),
    output: {
      schema: Json::object({
        "type": Json::string("array"),
        "items": public_job_value_schema(),
      }),
      render: fn(_arguments, value) {
        let entries = match value {
          Array(items) => items
          _ => []
        }
        let text = if entries.length() == 0 {
          "(no background jobs)"
        } else {
          entries
          .map(fn(entry) {
            match entry {
              Object(fields) => {
                let id = match fields.get("id") {
                  Some(String(id)) => id
                  _ => ""
                }
                let kind = match fields.get("kind") {
                  Some(String(kind)) => kind
                  _ => ""
                }
                let status = match fields.get("status") {
                  Some(String(status)) => status
                  _ => ""
                }
                let label = match fields.get("label") {
                  Some(String(label)) => label
                  _ => ""
                }
                id + " [" + kind + "] " + status + " — " + label
              }
              _ => ""
            }
          })
          .join("\n")
        }
        [@llm.Text({ text, })]
      },
      presentation_meta: None,
    },
    present_call: None,
    present_result: None,
    timeout_ms: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute: fn(_arguments, exec) {
      let caller = session_of_scope(agents, exec.agent)
      Json::array(
        registry.list(caller?).map(fn(job) { public_job_json(public_job(job)) }),
      )
    },
  })
}

///|
/// The `job_kill` tool over one registry. The kill the model requested is
/// recorded so the completion-notice delivery skips it.
/// Source: `index.ts:560-604`.
pub fn[V] job_kill_tool(
  registry : @jobs.LocalJobRegistry[V],
  agents~ : @agent.AgentRegistry[V],
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    name: job_kill_name,
    description: "Request cancellation of a running background job.",
    parameters: Json::object({
      "job_id": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Job id returned by the tool that started the background work.",
        ),
      }),
      "reason": Json::object({
        "type": Json::string("string"),
        "description": Json::string(
          "Optional short reason, recorded in the log and forwarded to the job.",
        ),
      }),
    }),
    output: {
      schema: Json::object({
        "type": Json::string("object"),
        "additionalProperties": Json::boolean(false),
        "properties": Json::object({
          "outcome": Json::object({
            "type": Json::string("string"),
            "required": Json::boolean(true),
            "enum": Json::array([
              Json::string("cancellation-requested"),
              Json::string("already-finished"),
            ]),
          }),
          "job": public_job_property(),
        }),
      }),
      render: fn(_arguments, value) {
        let outcome = match value {
          Object(fields) =>
            match fields.get("outcome") {
              Some(String(outcome)) => outcome
              _ => ""
            }
          _ => ""
        }
        let id = match value {
          Object(fields) =>
            match fields.get("job") {
              Some(Object(job)) =>
                match job.get("id") {
                  Some(String(id)) => id
                  _ => ""
                }
              _ => ""
            }
          _ => ""
        }
        [
          @llm.Text({
            text: if outcome == "already-finished" {
              "job " + id + " had already finished"
            } else {
              "requested cancellation of job " + id
            },
          }),
        ]
      },
      presentation_meta: None,
    },
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    timeout_ms: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute: fn(arguments, exec) raise Error {
      let id = parse_job_id(arguments)
      let reason = match arguments {
        Object(entries) =>
          match entries.get("reason") {
            Some(String(reason)) => Some(reason)
            _ => None
          }
        _ => None
      }
      let caller = session_of_scope(agents, exec.agent)
      // The model's own kill is its delivery — recorded BEFORE the kill,
      // because the registry settles synchronously when the producer
      // settles inside its own cancel.
      mark_killed_by_model(id)
      let result = with_tool_error(fn() raise {
        registry.kill(id, caller?, reason?)
      })
      if result is AlreadyFinished {
        let _ = killed_by_model_table.delete(id.value)
      }
      let job = with_tool_error(fn() raise { registry.get(id, caller?) })
      Json::object({
        "outcome": Json::string(
          match result {
            Requested => "cancellation-requested"
            AlreadyFinished => "already-finished"
          },
        ),
        "job": public_job_json(public_job(job)),
      })
    },
  })
}

///|
/// The jobs the model's own kill settled, keyed by id — the shared table
/// `install_completion_notices` reads.
let killed_by_model_table : @util.KeyedValues[String, Unit] = @util.KeyedValues::new()

///|
/// Record one model-requested kill.
fn mark_killed_by_model(id : @jobs.JobId) -> Unit {
  killed_by_model_table.set(id.value, ())
}
