// Blackbox tests for the job tools' rendering and execution.
//
// Ported from deepseek-harness `packages/jobs/tool-jobs/src/render.ts` and
// the three tool handlers, reduced to the synchronous surface: the model
// delta rendering, the public projection and status line, and the three
// tool executions plus the completion-notice delivery.

///|
/// The mounted fixture.
struct ToolFixture {
  agents : @agent.AgentRegistry[Unit]
  registry : @jobs.LocalJobRegistry[Unit]
  notices : Array[@llm.Message]
}

///|
/// Mount the tools' host services with one scoped owner agent.
fn mount() -> ToolFixture {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let sessions = @session.SessionStore::new()
  let agents = @agent.AgentRegistry::new(ctx)
  let session = sessions.create(
    id=@session.session_id("owner"),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some({
        cwd: None,
        parent_session: None,
        created_at: None,
        is_seeded: None,
        origin: None,
        delegation_depth: None,
        agent_preset: None,
      }),
    }),
  ) catch {
    error => abort("session rejected: " + error.message())
  }
  let scope = match @scope.create_scope(ctx, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_error) => abort("scope rejected")
  }
  let notices : Array[@llm.Message] = []
  let agent = @agent.Agent::new(id=session.id(), session~, ctx=scope.ctx(), driver={
    cancel: fn(_cause, _options) { () },
    when_idle: fn() { () },
    run_maintenance: fn(task) raise { task() },
    send: fn(_message, _target, _wakeup) { () },
    followup: fn(_message) { () },
    steer: fn(_message) { () },
    inject: fn(message) { notices.push(message) },
  })
  let _detach = agents.enter(agent) catch {
    error => abort("enter rejected: " + error.message())
  }
  agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let registry = @jobs.LocalJobRegistry::new(agents~, sessions~)
  let _ = match registry.attach_controller("host", ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  { agents, registry, notices, }
}

///|
/// One tool run context bound to the owner agent's scope.
fn owner_context(fixture : ToolFixture, name : String) -> @tools.ToolRunContext {
  {
    call_id: @llm.tool_call_id("call-1"),
    root_call_id: @llm.tool_call_id("call-1"),
    name,
    schema: None,
    arguments: Json::object({}),
    agent: @scope.scope_of(fixture.agents.list()[0].ctx()),
    parent: None,
    token: @util.brand_string("token-1", @tools.ToolExecutionTokenTag),
    defer_context: fn(_message) { () },
    conclude_turn: fn() { () },
  }
}

///|
/// The structured error one raising call produced: message plus the code the
/// tool-result classifier reports; `None` when the call was accepted.
fn error_info(action : () -> Unit raise) -> (String, String)? {
  let outcome : Result[Unit, Error] = try {
    action()
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => None
    Err(error) =>
      match error {
        @llm.HarnessError(message, code, _) => Some((message, code))
        @tools.ToolArgsError(_) as raised =>
          Some((@tools.ToolArgsError::message(raised), "INVALID_ARGS"))
        Failure(message) => Some((message, ""))
        _ => Some((error.to_string(), ""))
      }
  }
}

///|
test "render_model_delta orders streams, drops log, and marks loss" {
  let chunks : Array[@jobs.JobChunk] = [
    { at: 0, text: "out1\n", channel: Some(@jobs.Stdout), gap_before: false, },
    { at: 5, text: "note", channel: Some(@jobs.Log), gap_before: false, },
    { at: 9, text: "err", channel: Some(@jobs.Stderr), gap_before: false, },
  ]
  let delta = @tool_jobs.render_model_delta(chunks, false, [])
  assert_eq(delta, "out1\n[stderr]\nerr")
  // A gap chunk ends the read with the dropped-output notice.
  let gapped : Array[@jobs.JobChunk] = [
    { at: 0, text: "x", channel: None, gap_before: true, },
  ]
  assert_eq(
    @tool_jobs.render_model_delta(gapped, false, []),
    "x\n[some output was dropped from memory; full output: (unavailable)]",
  )
  // A lossy read names the spill files the sources keep.
  assert_eq(
    @tool_jobs.render_model_delta([], true, ["/tmp/spill.log"]),
    "[some output was dropped from memory; full output: /tmp/spill.log]",
  )
}

///|
test "public_job collapses progress and detail into one qualifier" {
  let view : @jobs.JobView = {
    id: @jobs.job_id("bash-1"),
    kind: "bash",
    label: "build",
    owner: Some(@session.session_id("owner")),
    output_limit_bytes: None,
    status: @jobs.Running,
    progress: Some("3/10"),
    detail: None,
    exit_code: None,
    started_at: 0L,
    finished_at: None,
    output: { total: 0, earliest: 0, spill_paths: None, },
  }
  let snapshot = @tool_jobs.public_job(view)
  assert_eq(snapshot.id, "bash-1")
  assert_eq(snapshot.detail, Some("3/10"))
  assert_eq(@tool_jobs.status_line(snapshot), "[status: running, 3/10]")
  let settled : @jobs.JobView = {
    ..view,
    status: @jobs.Completed,
    progress: None,
    detail: Some("exit code: 0"),
    finished_at: Some(9L),
  }
  assert_eq(
    @tool_jobs.status_line(@tool_jobs.public_job(settled)),
    "[status: completed, exit code: 0]",
  )
}

///|
test "the three tools read, list, and kill over the registry" {
  let fixture = mount()
  let output_tool = @tool_jobs.job_output_tool(
    fixture.registry,
    agents=fixture.agents,
  ) catch {
    error => abort("output tool rejected: " + error.to_string())
  }
  let list_tool = @tool_jobs.job_list_tool(
    fixture.registry,
    agents=fixture.agents,
  ) catch {
    error => abort("list tool rejected: " + error.to_string())
  }
  let kill_tool = @tool_jobs.job_kill_tool(
    fixture.registry,
    agents=fixture.agents,
  ) catch {
    error => abort("kill tool rejected: " + error.to_string())
  }
  let settle : Array[@jobs.JobOutcome] = []
  let id = fixture.registry.start({
    kind: "bash",
    label: "build",
    owner: Some(@session.session_id("owner")),
    tool_call: None,
    output_limit_bytes: None,
    output: [],
    run: fn(handle) {
      (handle.append)("building\n", None)
      {
        cancel: fn(reason) {
          match reason {
            Some(_reason) =>
              (handle.settle)({
                status: @jobs.Killed,
                detail: Some("signal: SIGTERM"),
                exit_code: None,
                result: None,
              })
            None => ()
          }
        },
      }
    },
  })
  let _ = settle
  // job_list names the running job.
  let listed = (list_tool.execute)(
    Json::object({}),
    owner_context(fixture, "job_list"),
  ) catch {
    error => abort("list rejected: " + error.to_string())
  }
  let entries = match listed {
    Array(items) => items
    _ => []
  }
  assert_eq(entries.length(), 1)
  // job_output consumes the delta.
  let read = (output_tool.execute)(
    Json::object({ "job_id": Json::string(id.value) }),
    owner_context(fixture, "job_output"),
  ) catch {
    error => abort("output rejected: " + error.to_string())
  }
  assert_eq(
    read,
    Json::object({
      "text": Json::string("building\n"),
      "job": Json::object({
        "id": Json::string(id.value),
        "kind": Json::string("bash"),
        "label": Json::string("build"),
        "status": Json::string("running"),
        "startedAt": Json::number(0.0),
      }),
    }),
  )
  // job_kill requests cancellation and reports the settled job.
  let killed = (kill_tool.execute)(
    Json::object({
      "job_id": Json::string(id.value),
      "reason": Json::string("user asked"),
    }),
    owner_context(fixture, "job_kill"),
  ) catch {
    error => abort("kill rejected: " + error.to_string())
  }
  match killed {
    Object(fields) =>
      match fields.get("outcome") {
        Some(String(outcome)) => assert_eq(outcome, "cancellation-requested")
        _ => fail("kill outcome missing")
      }
    _ => fail("kill result shape")
  }
  // Only the read-only listing is parallel-safe.
  match list_tool.is_concurrency_safe {
    Some(safe) => assert_eq(safe(Json::object({})), true)
    None => fail("job_list must declare parallel safety")
  }
  assert_true(output_tool.is_concurrency_safe is None)
  assert_true(kill_tool.is_concurrency_safe is None)
  // An empty job id is a hand-checked argument error, not a registry lookup.
  match
    error_info(fn() raise Error {
      let _ = (output_tool.execute)(
        Json::object({ "job_id": Json::string("") }),
        owner_context(fixture, "job_output"),
      )
      ()
    }) {
    Some((message, code)) => {
      assert_eq(
        message, "invalid arguments: invalid job_id: expected a non-empty string, got \"\"",
      )
      assert_eq(code, "INVALID_ARGS")
    }
    None => fail("the empty job id must be refused")
  }
  // An unknown job id is refused with the registry's code.
  match
    error_info(fn() raise Error {
      let _ = (output_tool.execute)(
        Json::object({ "job_id": Json::string("bash-nope") }),
        owner_context(fixture, "job_output"),
      )
      ()
    }) {
    Some((message, code)) => {
      assert_eq(message, "unknown job bash-nope")
      assert_eq(code, "JOB_NOT_FOUND")
    }
    None => fail("the unknown job id must be refused")
  }
}

///|
test "settlement injects one completion notice unless the model killed" {
  let fixture = mount()
  let _dispose_notices = @tool_jobs.install_completion_notices(
    fixture.registry,
    fixture.agents,
  )
  let natural = fixture.registry.start({
    kind: "bash",
    label: "natural",
    owner: Some(@session.session_id("owner")),
    tool_call: None,
    output_limit_bytes: None,
    output: [],
    run: fn(handle) {
      // The producer settles on its own, staged inside the starter.
      (handle.settle)({
        status: @jobs.Completed,
        detail: Some("exit code: 0"),
        exit_code: None,
        result: None,
      })
      { cancel: fn(_reason) { () }, }
    },
  }) catch {
    error => abort("start rejected: " + Show::to_string(error))
  }
  assert_eq(fixture.notices.length(), 1)
  match fixture.notices[0].content[0] {
    @llm.Text(block) =>
      assert_eq(
        block.text,
        "background job " +
        natural.value +
        " (exit code: 0). Read its output with job_output.",
      )
    _ => fail("notice shape")
  }
  // The model's own kill is its delivery: no notice.
  let killed = fixture.registry.start({
    kind: "bash",
    label: "killed",
    owner: Some(@session.session_id("owner")),
    tool_call: None,
    output_limit_bytes: None,
    output: [],
    run: fn(handle) {
      {
        cancel: fn(_reason) {
          (handle.settle)({
            status: @jobs.Killed,
            detail: Some("signal"),
            exit_code: None,
            result: None,
          })
        },
      }
    },
  })
  let kill_tool = @tool_jobs.job_kill_tool(
    fixture.registry,
    agents=fixture.agents,
  ) catch {
    error => abort("kill tool rejected: " + error.to_string())
  }
  let _ = (kill_tool.execute)(
    Json::object({
      "job_id": Json::string(killed.value),
      "reason": Json::string("user asked"),
    }),
    owner_context(fixture, "job_kill"),
  ) catch {
    error => abort("kill rejected: " + error.to_string())
  }
  assert_eq(fixture.notices.length(), 1)
}
