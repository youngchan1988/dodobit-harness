// Blackbox tests for the telemetry coordinator and the feedback-bounded
// backend.
//
// Ported from deepseek-harness
// `packages/session/session-telemetry/tests/telemetry.spec.ts` and
// `tests/redact.spec.ts`, reduced to the cases a synchronous port observes:
// per-event handoff with envelope identity and cloned body (`:118`), header
// facts (`:164`), severity mapping (`:176`), the redaction waterfall
// (`redact.spec.ts:40/:50/:117`), on-demand prefixes without duplicates
// (`:248`, `:598`), per-event containment (`:624`), the agent-error relay,
// and the feedback-bounded backend policy
// (`session-telemetry-otel/src/index.ts` constructor paths).

///|
/// Build one recording sink that fails (raises) on records whose body names
/// a poisoned marker, the spec's rejected-backend stand-in.
fn recording_sink(
  records : Array[@telemetry.SessionTelemetryRecord],
  failures : Array[String],
) -> @telemetry.SessionTelemetrySink {
  {
    emit: fn(record) raise Error {
      if body_text(record.body).contains("poison") {
        failures.push("rejected " + record.channel.name())
        raise Failure("backend rejected the record")
      }
      records.push(record)
    },
    flush: None,
    shutdown: fn() { () },
  }
}

///|
/// The text of one JSON body, for the poisoned-marker check.
fn body_text(body : Json) -> String {
  match body {
    String(text) => text
    _ => body.stringify()
  }
}

///|
/// The mounted fixture: store, registry, coordinator, recording sink.
struct Fixture {
  sessions : @session.SessionStore
  agents : @agent.AgentRegistry[Unit]
  records : Array[@telemetry.SessionTelemetryRecord]
  failures : Array[String]
  warnings : Array[String]
  coordinator : @telemetry.SessionTelemetryCoordinator
}

///|
/// One live-capture fixture.
fn live_fixture() -> Fixture {
  let sessions = @session.SessionStore::new()
  let agents : @agent.AgentRegistry[Unit] = @agent.AgentRegistry::new(
    @cordis.Context::new(),
  )
  let records : Array[@telemetry.SessionTelemetryRecord] = []
  let failures : Array[String] = []
  let coordinator = @telemetry.SessionTelemetryCoordinator::new(
    @cordis.Context::new(),
    sessions,
    agents~,
    backend=recording_sink(records, failures),
    options=@telemetry.capture_options(capture=Live),
  )
  let warnings : Array[String] = []
  coordinator.set_warning_sink(fn(message) { warnings.push(message) })
  { sessions, agents, records, failures, warnings, coordinator, }
}

///|
/// One on-demand fixture.
fn on_demand_fixture() -> Fixture {
  let sessions = @session.SessionStore::new()
  let agents : @agent.AgentRegistry[Unit] = @agent.AgentRegistry::new(
    @cordis.Context::new(),
  )
  let records : Array[@telemetry.SessionTelemetryRecord] = []
  let failures : Array[String] = []
  let coordinator = @telemetry.SessionTelemetryCoordinator::new(
    @cordis.Context::new(),
    sessions,
    agents~,
    backend=recording_sink(records, failures),
    options=@telemetry.capture_options(capture=OnDemand),
  )
  let warnings : Array[String] = []
  coordinator.set_warning_sink(fn(message) { warnings.push(message) })
  { sessions, agents, records, failures, warnings, coordinator, }
}

///|
/// One live session with the named original directory.
fn session_with(
  store : @session.SessionStore,
  id : String,
  cwd : String?,
) -> @session.Session {
  store.create(
    id=@session.session_id(id),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some({
        cwd,
        parent_session: None,
        created_at: None,
        is_seeded: None,
        origin: None,
        delegation_depth: None,
        agent_preset: None,
      }),
    }),
  ) catch {
    error => abort("session create rejected: " + error.message())
  }
}

///|
/// One user-message event body.
fn user_body(text : String) -> Json {
  Json::object({
    "role": Json::string("user"),
    "content": Json::array([
      Json::object({ "type": Json::string("text"), "text": Json::string(text) }),
    ]),
  })
}

///|
/// The attribute a record carries, or `<absent>`.
fn attr(record : @telemetry.SessionTelemetryRecord, key : String) -> String {
  match record.attributes.get(key) {
    Some(String(value)) => value
    Some(Number(value, ..)) => value.to_int().to_string()
    _ => "<absent>"
  }
}

///|
test "live capture hands every appended event over with envelope identity" {
  let fixture = live_fixture()
  let session = session_with(fixture.sessions, "s", Some("/proj"))
  let first = session.append(
    @session.UserMessage(
      @llm.create_user_message(
        id=@llm.message_id("m1"),
        content=[@llm.Text({ text: "hello", })],
        source=@llm.MessageSource::User,
      ),
    ),
    surface_op=@session.Append,
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let second = session.append(
    @session.Extension(
      "feedback/record",
      Json::object({ "rating": Json::string("up") }),
    ),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_eq(fixture.records.length(), 2)
  let record = fixture.records[0]
  assert_eq(record.channel.name(), "ledger")
  assert_eq(record.severity.name(), "info")
  assert_eq(
    match record.source_event {
      Some((id, envelope)) => id.value + "@" + envelope.seq.value.to_string()
      None => "<none>"
    },
    "s@0",
  )
  assert_eq(envelope_time(fixture.records[0]), first.time)
  assert_eq(envelope_time(fixture.records[1]), second.time)
  assert_eq(attr(record, "session.id"), "s")
  assert_eq(attr(record, "session.cwd"), "/proj")
  assert_eq(attr(record, "event.type"), "user/message")
  let _ = fixture
}

///|
/// The envelope time of one record, or -1.
fn envelope_time(record : @telemetry.SessionTelemetryRecord) -> Int64 {
  match record.source_event {
    Some((_, envelope)) => envelope.time
    None => -1L
  }
}

///|
test "stamps header facts and maps outcome flags to severity" {
  let fixture = live_fixture()
  let parent = session_with(fixture.sessions, "parent", Some("/proj"))
  let _ = parent.append(@session.Extension("todo/write", user_body("seed"))) catch {
    error => abort("append rejected: " + error.message())
  }
  // An ordinary fork no longer records `parent_session`, so the subagent-style
  // child is created with explicit parent metadata over the same seed, the
  // shape `telemetry.spec.ts:561` uses.
  let inherited = match
    @session.session_log_offset(parent.snapshot_events().length()) {
    Ok(value) => value
    Err(message) => abort("bad offset: " + message)
  }
  let session = fixture.sessions.create(
    id=@session.session_id("child"),
    options=@session.Created({
      seed: Some(parent.snapshot_events()),
      inherited_event_count: Some(inherited),
      meta: Some({
        cwd: Some("/proj"),
        parent_session: Some(parent.id()),
        created_at: None,
        is_seeded: Some(true),
        origin: None,
        delegation_depth: None,
        agent_preset: None,
      }),
    }),
  ) catch {
    error => abort("create rejected: " + error.message())
  }
  // A tool result whose message flags the error is error severity; a turn
  // end with an error reason is error severity.
  let _ = session.append(@session.TurnStart({ turn: 1, })) catch {
    error => abort("append rejected: " + error.message())
  }
  let _ = session.append(
    @session.ToolCall({
      turn: 1,
      step: 1,
      call_id: @llm.tool_call_id("c1"),
      name: "t",
      arguments: "{}",
    }),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let _ = session.append(
    @session.ToolResult({
      turn: 1,
      step: 1,
      message: {
        ..@llm.create_user_message(
          id=@llm.message_id("r1"),
          content=[@llm.Text({ text: "failed", })],
          source=@llm.MessageSource::User,
        ),
        is_error: Some(true),
      },
      error: Some({ name: "ToolError", code: "TOOL_FAILED", reason: None, }),
      meta: None,
    }),
    surface_op=@session.Append,
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let _ = session.append(
    @session.TurnEnd({
      turn: 1,
      reason: @session.Error({
        message: "provider broke",
        code: "PROVIDER",
        status: None,
        provider_retry_after_ms: None,
        request_id: None,
        offload_images: None,
      }),
    }),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let records = fixture.records
  // The fork's own events start after the inherited seed.
  assert_true(records.length() >= 2)
  let tool_record = records[records.length() - 2]
  let turn_record = records[records.length() - 1]
  assert_eq(tool_record.severity.name(), "error")
  assert_eq(turn_record.severity.name(), "error")
  assert_eq(attr(turn_record, "session.parent_id"), "parent")
  // The child inherited exactly the parent's one seed event.
  assert_eq(attr(turn_record, "session.seed_length"), "1")
}

///|
test "the redaction waterfall transforms, stacks, and withholds fail-closed" {
  let fixture = live_fixture()
  let session = session_with(fixture.sessions, "s", None)
  // Pass-through: with no listener mounted, the record reaches the backend
  // as captured (`redact.spec.ts:40`).
  let _ = session.append(@session.Extension("todo/write", user_body("alpha"))) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_eq(fixture.records.length(), 1)
  // A mounted rule rewrites every outbound ledger body (`:50`).
  let dispose_rule = fixture.coordinator.on_record(fn(
    _record,
    next,
  ) raise Error {
    let inner = next()
    if inner.channel is @telemetry.Ledger {
      { ..inner, body: user_body("redacted"), }
    } else {
      inner
    }
  })
  let _ = session.append(@session.Extension("todo/write", user_body("beta"))) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_eq(fixture.records.length(), 2)
  assert_eq(body_text(fixture.records[1].body).contains("redacted"), true)
  assert_eq(body_text(fixture.records[0].body).contains("alpha"), true)
  // A skipping listener replaces everything beneath it (`:101`) — with the
  // rule disposed, the skip stands alone.
  let _ = dispose_rule()
  let dispose_skip = fixture.coordinator.on_record(fn(record, _next) {
    { ..record, body: user_body("replaced"), }
  })
  let _ = session.append(@session.Extension("todo/write", user_body("gamma"))) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_eq(fixture.records.length(), 3)
  assert_eq(body_text(fixture.records[2].body).contains("replaced"), true)
  let _ = dispose_skip()
  // A throwing rule withholds the record fail-closed (`:117`).
  let dispose_throw = fixture.coordinator.on_record(fn(
    _record,
    _next,
  ) raise Error {
    raise Failure("redaction rule broke")
  })
  let _ = session.append(@session.Extension("todo/write", user_body("delta"))) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_eq(fixture.records.length(), 3)
  assert_eq(fixture.warnings.length(), 1)
  let _ = dispose_throw()
}

///|
test "on-demand capture hands a prefix once and resumes from the cursor" {
  let fixture = on_demand_fixture()
  let session = session_with(fixture.sessions, "s", None)
  for index = 0; index < 3; index = index + 1 {
    let _ = session.append(
      @session.Extension(
        "todo/write",
        Json::object({ "n": Json::number(index.to_double()) }),
      ),
    ) catch {
      error => abort("append rejected: " + error.message())
    }
  }
  // Nothing was handed: on-demand installs no listeners.
  assert_eq(fixture.records.length(), 0)
  fixture.coordinator.capture_session(session)
  assert_eq(fixture.records.length(), 3)
  // A second capture hands nothing new.
  fixture.coordinator.capture_session(session)
  assert_eq(fixture.records.length(), 3)
  // One more event, then a bounded capture through that sequence.
  let fourth = session.append(
    @session.Extension("todo/write", Json::object({ "n": Json::number(3.0) })),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  fixture.coordinator.capture_session(session, through_seq=fourth.seq)
  assert_eq(fixture.records.length(), 4)
}

///|
test "a raising backend withholds one record while the rest of the replay proceeds" {
  let fixture = on_demand_fixture()
  let session = session_with(fixture.sessions, "s", None)
  let _ = session.append(@session.Extension("todo/write", user_body("poison"))) catch {
    error => abort("append rejected: " + error.message())
  }
  let _ = session.append(@session.Extension("todo/write", user_body("clean"))) catch {
    error => abort("append rejected: " + error.message())
  }
  fixture.coordinator.capture_session(session)
  assert_eq(fixture.failures.length(), 1)
  assert_eq(fixture.records.length(), 1)
  // The store's dispatch was never disturbed: the session stays live.
  assert_true(fixture.sessions.get(@session.session_id("s")) is Some(_))
}

///|
test "the agent-error relay lands one ops record" {
  let fixture = live_fixture()
  let session = session_with(fixture.sessions, "s", None)
  let agent = @agent.Agent::new(
    id=session.id(),
    session~,
    ctx=@cordis.Context::new(),
  )
  let _detach = fixture.agents.enter(agent, None) catch {
    error => abort("enter rejected: " + error.message())
  }
  fixture.agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let _ = @agent.emit_agent_event(
    fixture.agents,
    agent,
    @agent.Error(2, 1, "boom"),
  )
  let ops = fixture.records.filter(fn(record) {
    record.channel is @telemetry.Ops
  })
  assert_eq(ops.length(), 1)
  let record = ops[0]
  assert_eq(attr(record, "telemetry.op"), "agent-error")
  assert_eq(attr(record, "session.id"), "s")
  assert_eq(attr(record, "turn"), "2")
  assert_eq(record.severity.name(), "error")
  assert_eq(record.source_event != None, false)
}

///|
/// One recording reporter seam.
fn recording_reporter(
  reported : Array[@telemetry.SessionLogRecord],
) -> @telemetry.SessionLogReporter {
  { report: fn(record) { reported.push(record) }, shutdown: fn() { () }, }
}

///|
/// One appended feedback record event.
fn append_feedback(
  session : @session.Session,
  rating : String,
) -> @session.SessionEvent {
  session.append(
    @session.Extension(
      "feedback/record",
      Json::object({ "rating": Json::string(rating) }),
    ),
  ) catch {
    error => abort("feedback append rejected: " + error.message())
  }
}

///|
test "the feedback-only backend captures the prefix exactly at feedback" {
  let sessions = @session.SessionStore::new()
  let agents : @agent.AgentRegistry[Unit] = @agent.AgentRegistry::new(
    @cordis.Context::new(),
  )
  let reported : Array[@telemetry.SessionLogRecord] = []
  let backend = @telemetry.OtelSessionBackend::new(
    @cordis.Context::new(),
    sessions,
    agents~,
    mode=FeedbackOnly,
    reporter=recording_reporter(reported),
  )
  assert_eq(backend.sharing().name(), "feedback-only")
  let session = session_with(sessions, "s", None)
  let _ = session.append(@session.Extension("todo/write", user_body("one"))) catch {
    error => abort("append rejected: " + error.message())
  }
  // Nothing authorized capture yet.
  assert_eq(reported.length(), 0)
  let feedback = append_feedback(session, "up")
  // The canonical feedback event authorizes the exact prefix.
  assert_eq(reported.length(), 2)
  assert_eq(reported[1].session_id.value, "s")
  assert_eq(reported[1].event.seq.value, feedback.seq.value)
  assert_eq(reported[1].severity_number, 9)
  // A second feedback hands only the events after the cursor.
  let _ = append_feedback(session, "down")
  assert_eq(reported.length(), 3)
  // Direct emits are dropped for every provider.
  backend.emit({
    source_event: None,
    channel: @telemetry.Ops,
    time: 0L,
    severity: @telemetry.Info,
    attributes: Map([]),
    body: Json::null(),
  })
  assert_eq(reported.length(), 3)
}

///|
test "the disabled backend warns on feedback and captures nothing" {
  let sessions = @session.SessionStore::new()
  let agents : @agent.AgentRegistry[Unit] = @agent.AgentRegistry::new(
    @cordis.Context::new(),
  )
  let reported : Array[@telemetry.SessionLogRecord] = []
  let warnings : Array[String] = []
  let backend = @telemetry.OtelSessionBackend::new(
    @cordis.Context::new(),
    sessions,
    agents~,
    mode=Disabled,
    reporter=recording_reporter(reported),
  )
  backend.set_warning_sink(fn(message) { warnings.push(message) })
  assert_eq(backend.sharing().name(), "disabled")
  let session = session_with(sessions, "s", None)
  let _ = append_feedback(session, "up")
  assert_eq(reported.length(), 0)
  assert_eq(warnings, [@telemetry.disabled_feedback_warning])
  // Non-feedback events stay silent.
  let _ = session.append(@session.Extension("todo/write", user_body("one"))) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_eq(warnings.length(), 1)
}
