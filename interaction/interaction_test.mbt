// Blackbox tests for the interaction package: the approval service, the
// user-questions service, the ask tool, and the permission presets.
//
// Ported from deepseek-harness
// `packages/interaction/user-approval/tests/*`,
// `user-questions/tests/*`, `permission-presets/tests/*`, and
// `tool-ask-user/tests/*`, reduced to the synchronous surface.

///|
/// The mounted host services.
struct Fixture {
  ctx : @cordis.Context[Unit]
  sessions : @session.SessionStore
  agents : @agent.AgentRegistry[Unit]
  projections : @session_projection.SessionProjectionRegistry[Unit]
}

///|
/// Mount the host services with one agent over a fresh session.
fn mount() -> Fixture {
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
  let agent = @agent.Agent::new(id=session.id(), session~, ctx~)
  let _detach = agents.enter(agent) catch {
    error => abort("enter rejected: " + error.message())
  }
  agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, sessions,
  )
  { ctx, sessions, agents, projections, }
}

///|
/// The approval fixture: host services plus the approval service.
struct ApprovalFixture {
  service : @interaction.ApprovalService[Unit]
  agent : @agent.Agent[Unit]
}

///|
/// Mount the approval service and open a turn on the owner's session.
fn mount_approval() -> ApprovalFixture {
  let host = mount()
  let service = match
    @interaction.ApprovalService::new(
      host.ctx,
      projections=host.projections,
      sessions=host.sessions,
    ) {
    Ok(service) => service
    Err(message) => abort("approval rejected: " + message)
  }
  let agent = host.agents.get(@session.session_id("owner"))
  let agent = match agent {
    Some(agent) => agent
    None => abort("no owner agent")
  }
  let _ = agent.session.append(@session.TurnStart({ turn: 1, })) catch {
    error => abort("turn rejected: " + error.message())
  }
  { service, agent, }
}

///|
/// The error message one raising call produced, or `"accepted"`.
fn approval_rejection(
  action : () -> Unit raise @interaction.ApprovalError,
) -> String {
  let outcome : Result[Unit, @interaction.ApprovalError] = try {
    action()
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => "accepted"
    Err(error) => error.message()
  }
}

///|
/// The event types one session's log holds.
fn event_types(session : @session.Session) -> Array[String] {
  session.snapshot_events().map(fn(event) { event.event_type() })
}

///|
test "an unanswered ask fails closed and the audit pair is turn-enclosed" {
  let fixture = mount_approval()
  // No answerer composed: the chain falls through to unavailable.
  let outcome = fixture.service.request(
    fixture.agent,
    "write_file",
    call_id=@llm.tool_call_id("c1"),
    reason="outside the sandbox",
  )
  assert_eq(outcome, @interaction.Unavailable)
  assert_eq(event_types(fixture.agent.session), [
    "turn/start", "approval/asked", "approval/decided",
  ])
  // An answered ask: the first claiming answerer wins.
  let dispose_claim = fixture.service.on_request(fn(
    agent,
    request,
    _next,
  ) raise Error {
    assert_eq(request.tool_name, "write_file")
    assert_eq(agent.id().value, "owner")
    @interaction.AllowedOnce
  })
  let granted = fixture.service.request(fixture.agent, "write_file")
  assert_eq(granted, @interaction.AllowedOnce)
  let _ = dispose_claim()
  // A raising answerer is contained to unavailable.
  let dispose_raise = fixture.service.on_request(fn(
    _agent,
    _request,
    _next,
  ) raise Error {
    raise Failure("answerer broke")
  })
  let contained = fixture.service.request(fixture.agent, "write_file")
  assert_eq(contained, @interaction.Unavailable)
  let _ = dispose_raise()
}

///|
test "a request outside an open turn is rejected before any audit" {
  let host = mount()
  let service = match
    @interaction.ApprovalService::new(
      host.ctx,
      projections=host.projections,
      sessions=host.sessions,
    ) {
    Ok(service) => service
    Err(message) => abort("approval rejected: " + message)
  }
  let agent = host.agents.get(@session.session_id("owner"))
  let agent = match agent {
    Some(agent) => agent
    None => abort("no owner agent")
  }
  assert_eq(
    approval_rejection(fn() raise @interaction.ApprovalError {
      let _ = service.request(agent, "write_file")
      ()
    }),
    "approval.request() outside an open turn: the approval/asked + approval/decided audit pair must be turn-enclosed (a bare event between turns is crash-tail garbage on reload). Ask from inside the turn that needs the decision.",
  )
  assert_eq(event_types(agent.session), [])
}

///|
test "the never policy rejects deterministically before dispatch" {
  let fixture = mount_approval()
  let seen : Array[String] = []
  let _ = fixture.service.on_request(fn(_agent, request, _next) {
    seen.push(request.tool_name)
    @interaction.AllowedOnce
  })
  let _ = fixture.service.set_policy(fixture.agent, @interaction.Never)
  assert_eq(
    fixture.service.effective_policy(fixture.agent.session).name(),
    "never",
  )
  let outcome = fixture.service.request(fixture.agent, "write_file")
  assert_eq(outcome, @interaction.Rejected)
  // The answerer never ran: the service decided before dispatch.
  assert_eq(seen, [])
  // The override is durable in the log.
  assert_true(event_types(fixture.agent.session).contains("approval/policy"))
  // A no-op switch appends nothing.
  let before = event_types(fixture.agent.session).length()
  let _ = fixture.service.set_policy(fixture.agent, @interaction.Never)
  assert_eq(event_types(fixture.agent.session).length(), before)
}

///|
test "the policy switch queues its model-facing notice" {
  let host = mount()
  let notices : Array[@llm.Message] = []
  let session = host.sessions.create(
    id=@session.session_id("noticer"),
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
  let agent = @agent.Agent::new(id=session.id(), session~, ctx=host.ctx, driver={
    cancel: fn(_cause, _options) { () },
    when_idle: fn() { () },
    run_maintenance: fn(task) raise { task() },
    send: fn(_message, _target, _wakeup) { () },
    followup: fn(_message) { () },
    steer: fn(_message) { () },
    inject: fn(message) { notices.push(message) },
  })
  let _ = host.agents.enter(agent) catch {
    error => abort("enter rejected: " + error.message())
  }
  host.agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let service = match
    @interaction.ApprovalService::new(
      host.ctx,
      projections=host.projections,
      sessions=host.sessions,
    ) {
    Ok(service) => service
    Err(message) => abort("approval rejected: " + message)
  }
  let _ = service.set_policy(agent, @interaction.Never)
  assert_eq(notices.length(), 1)
  match notices[0].content[0] {
    @llm.Text(block) =>
      assert_eq(
        block.text,
        "The user changed the approval policy from \"ask the user for approval\" to \"never ask the user for approval\".",
      )
    _ => fail("notice shape")
  }
}

///|
/// One approval-intent question and one plain question.
fn sample_questions() -> Array[@interaction.AskQuestion] {
  [
    {
      id: "confirm",
      question: "Approve the deployment?",
      detail: Some("prod deploy"),
      header: None,
      options: [
        { label: "Approve", description: None, },
        { label: "Reject", description: None, },
      ],
      multi_select: false,
      intent: Some(@interaction.Approval("Approve", "Reject", None)),
    },
  ]
}

///|
test "ask validates intents and dispatches to the claiming answerer" {
  let host = mount()
  let service = @interaction.UserQuestionService::new(
    host.ctx,
    agents=host.agents,
  )
  let agent = match host.agents.get(@session.session_id("owner")) {
    Some(agent) => agent
    None => abort("no agent")
  }
  // An approval intent whose labels name no options is rejected.
  let bad : @interaction.AskQuestion = {
    id: "confirm",
    question: "Approve?",
    detail: Some("d"),
    header: None,
    options: [{ label: "Yes", description: None, }],
    multi_select: false,
    intent: Some(@interaction.Approval("Approve", "Reject", None)),
  }
  let outcome : Result[Unit, @interaction.UserQuestionError] = try {
    let _ = service.ask(agent, [bad])
    Ok(())
  } catch {
    error => Err(error)
  }
  assert_eq(
    match outcome {
      Ok(_) => "accepted"
      Err(error) => error.code()
    },
    "BAD_INTENT",
  )
  // No answerer: NO_PROVIDER.
  let unanswered : Result[Unit, @interaction.UserQuestionError] = try {
    let _ = service.ask(agent, sample_questions())
    Ok(())
  } catch {
    error => Err(error)
  }
  assert_eq(
    match unanswered {
      Ok(_) => "accepted"
      Err(error) => error.code()
    },
    "NO_PROVIDER",
  )
  // A claiming answerer answers.
  let _ = service.on_request(fn(_agent, questions) raise Error {
    assert_eq(questions.length(), 1)
    Some({ answers: [{ id: "confirm", selected: ["Approve"], custom: None, }], })
  })
  let answer = service.ask(agent, sample_questions())
  assert_eq(answer.answers[0].selected, ["Approve"])
  // A declining answerer falls through to the next.
  let _ = service.on_request(fn(_agent, _questions) { None })
  let fallback = service.ask(agent, sample_questions())
  assert_eq(fallback.answers.length(), 1)
}

///|
test "answer validates the batch and steers the reply" {
  let host = mount()
  let steered : Array[@llm.Message] = []
  let session = host.sessions.create(
    id=@session.session_id("answerer"),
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
  let agent = @agent.Agent::new(id=session.id(), session~, ctx=host.ctx, driver={
    cancel: fn(_cause, _options) { () },
    when_idle: fn() { () },
    run_maintenance: fn(task) raise { task() },
    send: fn(_message, _target, _wakeup) { () },
    followup: fn(_message) { () },
    steer: fn(message) { steered.push(message) },
    inject: fn(_message) { () },
  })
  let _ = host.agents.enter(agent) catch {
    error => abort("enter rejected: " + error.message())
  }
  host.agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let service = @interaction.UserQuestionService::new(
    host.ctx,
    agents=host.agents,
  )
  let _ = service.on_request(fn(_agent, _questions) {
    Some({ answers: [{ id: "confirm", selected: ["Approve"], custom: None, }], })
  })
  let _ = service.ask(agent, sample_questions())
  // A batch naming an unknown question is rejected.
  match
    service.answer(agent, @llm.tool_call_id("call-9"), {
      answers: [{ id: "unknown", selected: ["x"], custom: None, }],
    }) {
    Err(error) => assert_eq(error.code(), "BAD_ANSWER")
    Ok(_) => fail("an unknown question id must be rejected")
  }
  // A well-formed batch steers the reply.
  match
    service.answer(agent, @llm.tool_call_id("call-9"), {
      answers: [{ id: "confirm", selected: ["Approve"], custom: Some("note"), }],
    }) {
    Ok(true) => assert_eq(steered.length(), 1)
    Ok(false) => fail("the remembered ask must answer")
    Err(error) => fail("answer rejected: " + error.message())
  }
}

///|
test "the ask tool executes through the service" {
  let host = mount()
  let service = @interaction.UserQuestionService::new(
    host.ctx,
    agents=host.agents,
  )
  let _ = service.on_request(fn(_agent, _questions) {
    Some({ answers: [{ id: "confirm", selected: ["Approve"], custom: None, }], })
  })
  let definition = @interaction.ask_user_tool(service, agents=host.agents) catch {
    error => abort("tool rejected: " + error.to_string())
  }
  let session = host.sessions.create(
    id=@session.session_id("asker"),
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
  let scope = match @scope.create_scope(host.ctx, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_error) => abort("scope rejected")
  }
  let agent = @agent.Agent::new(id=session.id(), session~, ctx=scope.ctx())
  let _ = host.agents.enter(agent) catch {
    error => abort("enter rejected: " + error.message())
  }
  host.agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let run : @tools.ToolRunContext = {
    call_id: @llm.tool_call_id("call-1"),
    root_call_id: @llm.tool_call_id("call-1"),
    name: "ask_user_question",
    schema: None,
    arguments: Json::object({}),
    agent: @scope.scope_of(agent.ctx()),
    parent: None,
    token: @util.brand_string("token-1", @tools.ToolExecutionTokenTag),
    defer_context: fn(_message) { () },
    conclude_turn: fn() { () },
  }
  let value = (definition.execute)(
    Json::object({
      "questions": Json::array([
        Json::object({
          "id": Json::string("confirm"),
          "question": Json::string("Proceed?"),
          "options": Json::array([
            Json::object({ "label": Json::string("Approve") }),
            Json::object({ "label": Json::string("Reject") }),
          ]),
        }),
      ]),
    }),
    run,
  ) catch {
    error => fail("execute rejected: " + error.to_string())
  }
  match value {
    Object(fields) =>
      match fields.get("answers") {
        Some(Array(items)) => assert_eq(items.length(), 1)
        _ => fail("answers shape")
      }
    _ => fail("result shape")
  }
}

///|
/// Mount the permission service over the default table.
fn mount_permissions() -> (Fixture, @interaction.PermissionPresetService[Unit]) {
  let host = mount()
  let presets = @interaction.default_permission_presets()
  let service = match
    @interaction.PermissionPresetService::new(
      host.ctx,
      projections=host.projections,
      sessions=host.sessions,
      {
        presets,
        default_preset: "workspace-write",
        default_sandbox: @interaction.WorkspaceWrite,
        default_approval: @interaction.Ask,
      },
    ) {
    Ok(service) => service
    Err(error) => abort("permissions rejected: " + error.message())
  }
  (host, service)
}

///|
test "a fresh session gains its default preset facts at creation" {
  let (host, service) = mount_permissions()
  let session = host.sessions.get(@session.session_id("owner"))
  let session = match session {
    Some(session) => session
    None => abort("no session")
  }
  service.pin_initial_permission(session) catch {
    error => fail("pin rejected: " + error.message())
  }
  assert_eq(service.current(session), "workspace-write")
  let types = event_types(session)
  assert_true(types.contains("permission/preset"))
  assert_true(types.contains("sandbox/mode"))
  assert_true(types.contains("approval/policy"))
}

///|
test "switching a preset records intent and updates changed knobs" {
  let (host, service) = mount_permissions()
  let session = host.sessions.get(@session.session_id("owner"))
  let session = match session {
    Some(session) => session
    None => abort("no session")
  }
  service.pin_initial_permission(session) catch {
    error => fail("pin rejected: " + error.message())
  }
  service.set(session, "danger-full-access") catch {
    error => fail("set rejected: " + error.message())
  }
  assert_eq(service.current(session), "danger-full-access")
  // The knobs followed: sandbox and approval events both landed.
  let types = event_types(session)
  let sandbox_events = types.filter(fn(t) { t == "sandbox/mode" })
  assert_eq(sandbox_events.length(), 2)
  // Selecting the effective preset again appends nothing.
  let before = types.length()
  service.set(session, "danger-full-access") catch {
    error => fail("set rejected: " + error.message())
  }
  assert_eq(event_types(session).length(), before)
}

///|
test "unmatched knob values derive custom and the catalog is complete" {
  let (host, service) = mount_permissions()
  let session = host.sessions.get(@session.session_id("owner"))
  let session = match session {
    Some(session) => session
    None => abort("no session")
  }
  // Partially initialized: only a sandbox override the table matches no
  // bundle with the composed approval default... it does match
  // workspace-write here, so force the mismatch through a mode override.
  @interaction.set_sandbox_mode(session, @interaction.ReadOnly) catch {
    error => fail("sandbox rejected: " + error.message())
  }
  assert_eq(service.current(session), "custom")
  // The catalog carries the configured presets plus auto, with the
  // default marked.
  let catalog = service.catalog()
  let values = catalog.options.map(fn(option) { option.value })
  assert_eq(values, ["workspace-write", "danger-full-access", "auto"])
  assert_eq(catalog.default_preset, "workspace-write")
  // The reserved names are rejected at construction.
  let reserved : Map[String, @interaction.PresetSpec] = Map([
    (
      "custom",
      {
        sandbox: @interaction.ReadOnly,
        approval: @interaction.Ask,
        name: None,
        description: None,
      },
    ),
  ])
  match
    @interaction.PermissionPresetService::new(
      host.ctx,
      projections=host.projections,
      sessions=host.sessions,
      {
        presets: reserved,
        default_preset: "custom",
        default_sandbox: @interaction.ReadOnly,
        default_approval: @interaction.Ask,
      },
    ) {
    Ok(_) => fail("a reserved table entry must be rejected")
    Err(error) =>
      assert_eq(
        error.message(),
        "permission: \"custom\" is reserved and cannot name a table entry",
      )
  }
}

///|
/// The error code one raising ask produced, or `"accepted"`.
fn ask_rejection(
  action : () -> Unit raise @interaction.UserQuestionError,
) -> String {
  let outcome : Result[Unit, @interaction.UserQuestionError] = try {
    action()
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => "accepted"
    Err(error) => error.code()
  }
}

///|
/// One live agent over a fresh session with the given declared origin.
fn origin_agent(
  host : Fixture,
  id : String,
  origin : @session.SessionOrigin?,
) -> @agent.Agent[Unit] {
  let session = host.sessions.create(
    id=@session.session_id(id),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some({
        cwd: None,
        parent_session: None,
        created_at: None,
        is_seeded: None,
        origin,
        delegation_depth: None,
        agent_preset: None,
      }),
    }),
  ) catch {
    error => abort("session rejected: " + error.message())
  }
  let agent = @agent.Agent::new(id=session.id(), session~, ctx=host.ctx)
  let _ = host.agents.enter(agent) catch {
    error => abort("enter rejected: " + error.message())
  }
  host.agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  agent
}

///|
test "ask refuses a live subagent and reports an answerer failure as PROVIDER_ERROR" {
  let host = mount()
  let service = @interaction.UserQuestionService::new(
    host.ctx,
    agents=host.agents,
  )
  // A live agent whose Session declares subagent origin is refused before the
  // answerer chain.
  let child = origin_agent(host, "child", Some(@session.Subagent))
  assert_eq(
    ask_rejection(fn() raise @interaction.UserQuestionError {
      let _ = service.ask(child, sample_questions())
      ()
    }),
    "DELEGATED_CALLER",
  )
  let owner = match host.agents.get(@session.session_id("owner")) {
    Some(agent) => agent
    None => abort("no owner")
  }
  // An answerer that raises ends the chain with its message.
  let _ = service.on_request(fn(_agent, _questions) raise Error {
    raise Failure("provider crashed")
  })
  let outcome : Result[Unit, @interaction.UserQuestionError] = try {
    let _ = service.ask(owner, sample_questions())
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => fail("a raising answerer must fail the ask")
    Err(@interaction.ProviderError(reason)) => {
      assert_eq(reason, "provider crashed")
      assert_eq(
        @interaction.ProviderError("provider crashed").code(),
        "PROVIDER_ERROR",
      )
    }
    Err(error) => fail("unexpected failure: " + error.code())
  }
}

///|
test "the ask tool description carries the skipped-answer guidance" {
  assert_true(
    @interaction.ask_user_tool_description.contains(
      "An answer item with empty selected and no custom means the user skipped that question: continue without it, do not ask it again, and do not treat the skip as permission.",
    ),
  )
  let host = mount()
  let service = @interaction.UserQuestionService::new(
    host.ctx,
    agents=host.agents,
  )
  let definition = @interaction.ask_user_tool(service, agents=host.agents) catch {
    error => abort("tool rejected: " + error.to_string())
  }
  assert_eq(definition.description, @interaction.ask_user_tool_description)
}

///|
test "set_preset names a live session and refuses before writing" {
  let (host, service) = mount_permissions()
  let owner = match host.sessions.get(@session.session_id("owner")) {
    Some(session) => session
    None => abort("no session")
  }
  service.pin_initial_permission(owner) catch {
    error => fail("pin rejected: " + error.message())
  }
  assert_eq(service.current(owner), "workspace-write")
  // The switch names the Session by id and answers its new selection.
  match
    service.set_preset({ session_id: owner.id(), preset: "danger-full-access", }) {
    Ok(value) => assert_eq(value, "danger-full-access")
    Err(error) => fail("set_preset rejected: " + error.message())
  }
  assert_eq(service.current(owner), "danger-full-access")
  assert_eq(
    event_types(owner).filter(fn(t) { t == "approval/policy" }).length(),
    2,
  )
  // Selecting the effective preset again writes nothing.
  let before = event_types(owner).length()
  match
    service.set_preset({ session_id: owner.id(), preset: "danger-full-access", }) {
    Ok(value) => assert_eq(value, "danger-full-access")
    Err(error) => fail("set_preset rejected: " + error.message())
  }
  assert_eq(event_types(owner).length(), before)
  // An unknown preset refuses with the wire code and writes nothing.
  match service.set_preset({ session_id: owner.id(), preset: "plan", }) {
    Ok(_) => fail("an unknown preset must be refused")
    Err(error) => {
      assert_eq(error.code(), Some("gateway/bad-request"))
      assert_eq(error.message(), "permission: unknown preset \"plan\"")
    }
  }
  assert_eq(event_types(owner).length(), before)
  // A Session this process does not hold live is refused the same way.
  match
    service.set_preset({
      session_id: @session.session_id("absent"),
      preset: "workspace-write",
    }) {
    Ok(_) => fail("an absent session must be refused")
    Err(error) => {
      assert_eq(error.code(), Some("gateway/bad-request"))
      assert_eq(error.message(), "permission: no live session \"absent\"")
    }
  }
}

///|
test "set_preset_with_approval routes the approval write through its caller" {
  let (host, service) = mount_permissions()
  let owner = match host.sessions.get(@session.session_id("owner")) {
    Some(session) => session
    None => abort("no session")
  }
  service.pin_initial_permission(owner) catch {
    error => fail("pin rejected: " + error.message())
  }
  let routed : Array[String] = []
  match
    service.set_preset_with_approval(
      { session_id: owner.id(), preset: "danger-full-access", },
      fn(session, policy) raise @interaction.PermissionError {
        routed.push(policy.name())
        @interaction.set_approval_policy(session, policy) catch {
          error => raise @interaction.PermissionError::Session(error.message())
        }
      },
    ) {
    Ok(value) => assert_eq(value, "danger-full-access")
    Err(error) => fail("set_preset_with_approval rejected: " + error.message())
  }
  assert_eq(routed, ["never"])
  assert_eq(service.current(owner), "danger-full-access")
}
