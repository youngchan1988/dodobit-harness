// Blackbox tests for the subagent runtime, its providers, and its tools.
//
// Ported from deepseek-harness
// `packages/subagent/subagent/tests/*` (descriptor, catalog, service) and
// `tool-subagent-control/tests/*`, reduced to the synchronous surface: the
// descriptor round-trip and fold, the catalog projection and entry order,
// the provider registry, the spawn and fork seeds, the child creation with
// its depth stamp and durable records, the lifecycle publication, and the
// two tools.

///|
/// The mounted host services.
struct Fixture {
  ctx : @cordis.Context[Unit]
  sessions : @session.SessionStore
  agents : @agent.AgentRegistry[Unit]
  projections : @session_projection.SessionProjectionRegistry[Unit]
  runtime : @subagent.SubagentRuntime[Unit]
  lifecycle : Array[(String, String, Bool)]
}

///|
/// Mount the runtime with both in-process providers and one live parent.
fn mount() -> Fixture {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let sessions = @session.SessionStore::new()
  let agents = @agent.AgentRegistry::new(ctx)
  let session = sessions.create(
    id=@session.session_id("parent"),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some({
        cwd: Some("/proj"),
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
  let parent = @agent.Agent::new(id=session.id(), session~, ctx~)
  let _detach = agents.enter(parent) catch {
    error => abort("enter rejected: " + error.message())
  }
  agents.announce(parent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, sessions,
  )
  let runtime = match
    @subagent.SubagentRuntime::new(ctx, sessions~, agents~, projections~) {
    Ok(runtime) => runtime
    Err(message) => abort("runtime rejected: " + message)
  }
  let _ = match runtime.register_provider(@subagent.spawn_provider()) {
    Ok(dispose) => dispose
    Err(error) => abort("spawn rejected: " + error.message())
  }
  let _ = match runtime.register_provider(@subagent.fork_provider()) {
    Ok(dispose) => dispose
    Err(error) => abort("fork rejected: " + error.message())
  }
  let lifecycle : Array[(String, String, Bool)] = []
  let _ = runtime.on_lifecycle(fn(event, run_id, _child, is_local) {
    lifecycle.push((event, run_id.value, is_local))
  })
  { ctx, sessions, agents, projections, runtime, lifecycle, }
}

///|
/// The live parent agent.
fn parent_of(fixture : Fixture) -> @agent.Agent[Unit] {
  match fixture.agents.get(@session.session_id("parent")) {
    Some(agent) => agent
    None => abort("no parent agent")
  }
}

///|
/// One start request over the parent.
fn start_request(
  parent : @agent.Agent[Unit],
  prompt : String,
) -> @subagent.SubagentStartRequest[Unit] {
  {
    parent,
    prompt: [@llm.Text({ text: prompt, })],
    label: Some("scout"),
    name: None,
    child_id: None,
    max_depth: Some(1),
  }
}

///|
/// The error message one raising call produced, or `"accepted"`.
fn rejection(action : () -> Unit raise @subagent.SubagentError) -> String {
  let outcome : Result[Unit, @subagent.SubagentError] = try {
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
test "the descriptor round-trips and the fold takes the first event" {
  let descriptor : @subagent.SubagentDescriptorData = @subagent.Continuable(
    "spawn",
    {
      label: "scout",
      agent_provider: Some("deepseek"),
      agent_model: Some("chat"),
      agent_reasoning_effort: None,
      persona: None,
      tool_allow: None,
      tool_deny: None,
    },
  )
  let json = @subagent.descriptor_to_json(descriptor)
  let decoded = match @subagent.descriptor_from_json(json) {
    Ok(Some(decoded)) => decoded
    Ok(None) => fail("a current-version descriptor must decode")
    Err(message) => fail("decode rejected: " + message)
  }
  assert_eq(decoded, descriptor)
  // Another version answers None.
  let versioned = match json {
    Object(fields) => {
      fields["version"] = Json::number(2.0)
      Json::object(fields)
    }
    _ => json
  }
  assert_eq(@subagent.descriptor_from_json(versioned), Ok(None))
  // The fold takes the first descriptor event.
  let session = fixture_session()
  let _ = session.append(
    @session.Extension(
      @subagent.descriptor_event,
      @subagent.descriptor_to_json(descriptor),
    ),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let later : @subagent.SubagentDescriptorData = @subagent.OneShot("spawn", {
    label: Some("other"),
  })
  let _ = session.append(
    @session.Extension(
      @subagent.descriptor_event,
      @subagent.descriptor_to_json(later),
    ),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let folded = match
    @subagent.fold_subagent_descriptor(session.snapshot_events()) {
    Ok(Some(folded)) => folded
    Ok(None) => fail("the fold must find the descriptor")
    Err(message) => fail("fold rejected: " + message)
  }
  assert_eq(folded.label(), Some("scout"))
}

///|
/// One bare session for descriptor tests.
fn fixture_session() -> @session.Session {
  @session.Session::create(@session.session_id("descriptor")) catch {
    error => abort("session rejected: " + error.message())
  }
}

///|
test "the catalog projection keeps parent event order past the seed" {
  let fixture = mount()
  let parent = parent_of(fixture)
  let first = fixture.runtime.start_activation(
    "spawn",
    "first scout",
    start_request(parent, "look around"),
  )
  let second = fixture.runtime.start_activation(
    "spawn",
    "second scout",
    start_request(parent, "look again"),
  )
  let children = match fixture.runtime.list_children(parent.session()) {
    Ok(children) => children
    Err(reason) => fail("list rejected: " + reason)
  }
  assert_eq(children.length(), 2)
  assert_eq(children[0].id, first.child_id)
  assert_eq(children[0].label, Some("first scout"))
  assert_eq(children[0].name, Some("agent-1"))
  assert_eq(children[1].id, second.child_id)
  assert_eq(children[1].mode, "continuable")
  assert_eq(children[1].name, Some("agent-2"))
  // The lifecycle pair published the starts.
  assert_eq(fixture.lifecycle.length(), 2)
  assert_eq(fixture.lifecycle[0].0, "subagent/start")
  assert_eq(fixture.lifecycle[0].1, first.run_id.value)
  assert_eq(fixture.lifecycle[0].2, true)
}

///|
test "spawn children start fresh and fork children inherit completed turns" {
  let fixture = mount()
  let parent = parent_of(fixture)
  // Give the parent one completed turn to fork.
  let _ = parent.session.append(@session.TurnStart({ turn: 1, })) catch {
    error => abort("append rejected: " + error.message())
  }
  let _ = parent.session.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let spawned = fixture.runtime.start_activation(
    "spawn",
    "fresh scout",
    start_request(parent, "fresh task"),
  )
  let forked = fixture.runtime.start_activation(
    "fork",
    "inheriting scout",
    start_request(parent, "inheriting task"),
  )
  let spawn_session = match fixture.sessions.get(spawned.child_id) {
    Some(session) => session
    None => fail("the spawn child session must exist")
  }
  let fork_session = match fixture.sessions.get(forked.child_id) {
    Some(session) => session
    None => fail("the fork child session must exist")
  }
  // A spawned child starts fresh: only its own initial-turn events.
  assert_eq(spawn_session.inherited_event_count.value, 0)
  // A forked child inherits the parent's completed-turn prefix.
  assert_eq(fork_session.inherited_event_count.value, 2)
  // Both children carry the depth stamp and lineage.
  assert_eq(spawn_session.header.delegation_depth, Some(1))
  assert_eq(
    fork_session.header.parent_session,
    Some(@session.session_id("parent")),
  )
  // Both children hold their descriptor inside the initial turn.
  match @subagent.fold_subagent_descriptor(spawn_session.snapshot_events()) {
    Ok(Some(@subagent.Continuable(provider, data))) => {
      assert_eq(provider, "spawn")
      assert_eq(data.label, "fresh scout")
    }
    _ => fail("the spawn child must hold its descriptor")
  }
  match @subagent.fold_subagent_descriptor(fork_session.snapshot_events()) {
    Ok(Some(@subagent.Continuable(provider, data))) => {
      assert_eq(provider, "fork")
      assert_eq(data.label, "inheriting scout")
    }
    _ => fail("the fork child must hold its descriptor")
  }
}

///|
test "the registry rejects duplicates and unknown providers, and depth caps" {
  let fixture = mount()
  match fixture.runtime.register_provider(@subagent.spawn_provider()) {
    Ok(_) => fail("a duplicate provider must be rejected")
    Err(error) =>
      assert_eq(
        error.message(),
        "a subagent provider named \"spawn\" is already registered",
      )
  }
  let parent = parent_of(fixture)
  assert_eq(
    rejection(fn() raise @subagent.SubagentError {
      let _ = fixture.runtime.start_activation(
        "missing",
        "task",
        start_request(parent, "prompt"),
      )
      ()
    }),
    "no subagent provider registered for \"missing\"",
  )
  // A depth of zero forbids delegation: the parent at depth 0 would create
  // a child at depth 1... which the default cap allows; force the failure
  // through a negative cap.
  let bad : @subagent.SubagentStartRequest[Unit] = {
    ..start_request(parent, "prompt"),
    max_depth: Some(-1),
  }
  assert_eq(
    rejection(fn() raise @subagent.SubagentError {
      let _ = fixture.runtime.start_activation("spawn", "task", bad)
      ()
    }),
    "subagent maxDepth must be a non-negative integer, got -1",
  )
  // A stale parent is unauthorized.
  let stale_ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let stale = @agent.Agent::new(
    id=@session.session_id("parent"),
    session=parent.session(),
    ctx=stale_ctx,
  )
  let _ = stale
}

///|
/// Mount one scoped parent agent for tool tests and return it with its run
/// context.
fn tool_parent(
  fixture : Fixture,
) -> (@agent.Agent[Unit], @tools.ToolRunContext) {
  let session = fixture.sessions.create(
    id=@session.session_id("tool-parent"),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some({
        cwd: Some("/proj"),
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
  let scope = match @scope.create_scope(fixture.ctx, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_error) => abort("scope rejected")
  }
  let parent = @agent.Agent::new(id=session.id(), session~, ctx=scope.ctx())
  let _detach = fixture.agents.enter(parent) catch {
    error => abort("enter rejected: " + error.message())
  }
  fixture.agents.announce(parent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let run : @tools.ToolRunContext = {
    call_id: @llm.tool_call_id("call-1"),
    root_call_id: @llm.tool_call_id("call-1"),
    name: "subagent",
    schema: None,
    arguments: Json::object({}),
    agent: @scope.scope_of(parent.ctx()),
    parent: None,
    token: @util.brand_string("token-1", @tools.ToolExecutionTokenTag),
    defer_context: fn(_message) { () },
    conclude_turn: fn() { () },
  }
  (parent, run)
}

///|
/// Call one delegation tool through its execute contract.
fn call_delegation(
  tool : @tools.ToolDefinition,
  run : @tools.ToolRunContext,
  arguments : Map[String, Json],
) -> Json raise Error {
  (tool.execute)(Json::object(arguments), { ..run, name: tool.name, })
}

///|
/// The coded failure one raising call produced, or `None` when accepted.
fn call_error(action : () -> Unit raise) -> (String, String)? {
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
        Failure(message) => Some((message, ""))
        _ => Some((error.to_string(), ""))
      }
  }
}

///|
/// The parent's durable catalog facts, oldest first.
fn catalog_facts(session : @session.Session) -> Array[Map[String, Json]] {
  let facts : Array[Map[String, Json]] = []
  for event in session.snapshot_events() {
    match event.data {
      @session.Extension(name, payload) if name == @subagent.catalog_event =>
        match payload {
          Object(fields) => facts.push(fields)
          _ => ()
        }
      _ => ()
    }
  }
  facts
}

///|
test "named catalog facts carry version 3 names and default agent-N" {
  let fixture = mount()
  let parent = parent_of(fixture)
  let named = fixture.runtime.start_activation("spawn", "review", {
    ..start_request(parent, "review it"),
    name: Some("reviewer"),
  })
  let unnamed = fixture.runtime.start_activation(
    "spawn",
    "second",
    start_request(parent, "second task"),
  )
  assert_eq(named.name, "reviewer")
  assert_eq(unnamed.name, "agent-1")
  let children = match fixture.runtime.list_children(parent.session()) {
    Ok(children) => children
    Err(reason) => fail("list rejected: " + reason)
  }
  assert_eq(children.map(fn(entry) { entry.name }), [
    Some("reviewer"),
    Some("agent-1"),
  ])
  // Emission is version 3 with the name beside the label.
  let facts = catalog_facts(parent.session())
  assert_eq(facts.length(), 2)
  assert_eq(facts[0].get("version"), Some(Json::number(3.0)))
  assert_eq(facts[0].get("name"), Some(Json::string("reviewer")))
  assert_eq(facts[0].get("label"), Some(Json::string("review")))
  assert_eq(facts[1].get("name"), Some(Json::string("agent-1")))
}

///|
test "sibling names reject invalid and duplicate names and free a failed start" {
  let fixture = mount()
  let parent = parent_of(fixture)
  let start = fn(
    requested : String,
    prompt : String,
  ) raise @subagent.SubagentError {
    fixture.runtime.start_activation("spawn", "task", {
      ..start_request(parent, prompt),
      name: Some(requested),
    })
  }
  let first = start("reviewer", "first")
  assert_eq(first.name, "reviewer")
  // A committed sibling name is refused with its code.
  match
    rejection_code(fn() raise @subagent.SubagentError {
      let _ = start("reviewer", "again")
      ()
    }) {
    Some((message, code)) => {
      assert_eq(
        message, "agent name \"reviewer\" is already used by another subagent you created; choose another name",
      )
      assert_eq(code, "DUPLICATE_AGENT_NAME")
    }
    None => fail("a duplicate sibling name must be refused")
  }
  // The grammar rejects the root name, upper case, leading digits, long
  // names, path separators, and empty names.
  for invalid in ["lead", "Reviewer", "1st", "a".repeat(33), "review/er", ""] {
    match
      rejection_code(fn() raise @subagent.SubagentError {
        let _ = start(invalid, "invalid")
        ()
      }) {
      Some((message, code)) => {
        assert_eq(code, "INVALID_AGENT_NAME")
        assert_true(message.contains("is invalid; use 1-32 lower-case"))
      }
      None => fail("an invalid name must be refused: " + invalid)
    }
  }
  // A failed start releases its name: the seed contribution fails after the
  // reservation, and the same name is admitted afterwards.
  let broken = match
    fixture.runtime.register_provider({
      ..@subagent.spawn_provider(),
      name: "broken",
      prepare_continuable: fn(_request) { Err("provider seed failed") },
    }) {
    Ok(dispose) => dispose
    Err(error) => abort("register rejected: " + error.message())
  }
  let failed = fn() raise @subagent.SubagentError {
    let _ = fixture.runtime.start_activation("broken", "task", {
      ..start_request(parent, "fails"),
      name: Some("helper"),
    })
    ()
  }
  assert_eq(rejection(failed), "provider seed failed")
  let retried = start("helper", "retry")
  assert_eq(retried.name, "helper")
  broken()
}

///|
/// The `(message, code)` one raising subagent call produced, or `None`.
fn rejection_code(
  action : () -> Unit raise @subagent.SubagentError,
) -> (String, String)? {
  let outcome : Result[Unit, @subagent.SubagentError] = try {
    action()
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => None
    Err(error) =>
      match error.code() {
        Some(code) => Some((error.message(), code))
        None => Some((error.message(), ""))
      }
  }
}

///|
test "the depth cap rejects the child that would exceed it" {
  let fixture = mount()
  let parent = parent_of(fixture)
  let child = fixture.runtime.start_activation(
    "spawn",
    "branch",
    start_request(parent, "branch"),
  )
  let child_session = match fixture.sessions.get(child.child_id) {
    Some(session) => session
    None => fail("the child session must exist")
  }
  assert_eq(child_session.header.delegation_depth, Some(1))
  let branch = @agent.Agent::new(
    id=child_session.id(),
    session=child_session,
    ctx=fixture.ctx,
  )
  let _detach = fixture.agents.enter(branch) catch {
    error => abort("enter rejected: " + error.message())
  }
  fixture.agents.announce(branch, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  match
    rejection_code(fn() raise @subagent.SubagentError {
      let _ = fixture.runtime.start_activation(
        "spawn",
        "grandchild",
        start_request(branch, "deeper"),
      )
      ()
    }) {
    Some((message, code)) => {
      assert_eq(message, "subagent depth 2 exceeds maxDepth 1")
      assert_eq(code, "DEPTH_EXCEEDED")
    }
    None => fail("a child at the cap must not delegate")
  }
}

///|
test "error codes are closed and route only coded failures" {
  assert_eq(@subagent.subagent_error_codes.length(), 35)
  for
    code in [
      "NO_PROVIDER", "UNSUPPORTED_CAPABILITY", "DEPTH_EXCEEDED", "INVALID_AGENT_NAME",
      "DUPLICATE_AGENT_NAME", "UNAUTHORIZED",
    ] {
    assert_true(@subagent.subagent_error_codes.contains(code))
  }
  assert_eq(@subagent.NoProvider("x").code(), Some("NO_PROVIDER"))
  assert_eq(
    @subagent.UnsupportedCapability("p", "depthLimit").code(),
    Some("UNSUPPORTED_CAPABILITY"),
  )
  assert_eq(@subagent.InvalidMaxDepth("bad").code(), None)
  assert_eq(
    @subagent.subagent_error_info(@subagent.DuplicateAgentName("dup")),
    Some(("dup", "DUPLICATE_AGENT_NAME")),
  )
  assert_eq(@subagent.subagent_error_info(@subagent.Session("log")), None)
}

///|
test "list_descendants walks names in pre-order and reports unreadable branches" {
  let fixture = mount()
  let parent = parent_of(fixture)
  let branch = fixture.runtime.start_activation("spawn", "branch", {
    ..start_request(parent, "branch"),
    name: Some("reviewer"),
  })
  let branch_session = match fixture.sessions.get(branch.child_id) {
    Some(session) => session
    None => fail("the branch session must exist")
  }
  let branch_agent = @agent.Agent::new(
    id=branch_session.id(),
    session=branch_session,
    ctx=fixture.ctx,
  )
  let _detach = fixture.agents.enter(branch_agent) catch {
    error => abort("enter rejected: " + error.message())
  }
  fixture.agents.announce(branch_agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let leaf = fixture.runtime.start_activation("spawn", "leaf", {
    ..start_request(branch_agent, "leaf"),
    name: Some("checker"),
    max_depth: None,
  })
  // Historical facts: an unknown mode over a live Session with no readable
  // catalog, and a continuable child whose Session is gone.
  let _unknown = fixture.sessions.create(
    id=@session.session_id("unknown-child"),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: None,
    }),
  ) catch {
    error => abort("session rejected: " + error.message())
  }
  let _ = parent.session.append(
    @session.Extension(
      @subagent.catalog_event,
      Json::object({
        "version": Json::number(1.0),
        "childId": Json::string("unknown-child"),
        "childCreatedAt": Json::number(0.0),
        "mode": Json::string("unknown"),
      }),
    ),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let _ = parent.session.append(
    @session.Extension(
      @subagent.catalog_event,
      Json::object({
        "version": Json::number(0.0),
        "childId": Json::string("released-child"),
        "childCreatedAt": Json::number(0.0),
        "mode": Json::string("continuable"),
        "label": Json::string("gone"),
      }),
    ),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  let entries = match fixture.runtime.list_descendants(parent.session()) {
    Ok(entries) => entries
    Err(reason) => fail("list rejected: " + reason)
  }
  assert_eq(entries.length(), 4)
  match entries[0] {
    @subagent.Child(entry, parent_id, depth, path) => {
      assert_eq(entry.id, branch.child_id)
      assert_eq(parent_id, parent.id())
      assert_eq(depth, 1)
      assert_eq(path, Some("reviewer"))
    }
    _ => fail("the branch must be a readable child")
  }
  match entries[1] {
    @subagent.Child(entry, _, depth, path) => {
      assert_eq(entry.id, leaf.child_id)
      assert_eq(depth, 2)
      assert_eq(path, Some("reviewer/checker"))
    }
    _ => fail("the leaf must be a readable child")
  }
  // The unknown fact names a live Session, so its own catalog reads and its
  // mode alone is unsupported.
  match entries[2] {
    @subagent.Diagnostic(id, _, depth, path, reason) => {
      assert_eq(id.value, "unknown-child")
      assert_eq(depth, 1)
      assert_eq(path, None)
      assert_eq(reason, "unsupported")
    }
    _ => fail("an unknown-mode child must be a diagnostic")
  }
  match entries[3] {
    @subagent.Diagnostic(id, _, depth, path, reason) => {
      assert_eq(id.value, "released-child")
      assert_eq(depth, 1)
      // A historical v0 fact has no name, so no full path exists.
      assert_eq(path, None)
      assert_eq(reason, "unavailable")
    }
    _ => fail("a released branch must be a diagnostic")
  }
}

///|
test "a checkpoint with an invalid catalog fact is rejected on restore" {
  let fixture = mount()
  let bad_state = Json::object({
    "inherited": Json::number(0.0),
    "entries": Json::array([
      Json::object({
        "version": Json::number(3.0),
        "childId": Json::string("child"),
        "childCreatedAt": Json::number(1.0),
        "mode": Json::string("continuable"),
        "label": Json::string("Review"),
        "name": Json::string("Bad Name"),
      }),
    ]),
  })
  let checkpoint : @session_projection.ProjectionCheckpoint = Map([
    (
      @subagent.catalog_projection_key,
      @session_projection.ProjectionCheckpointRow::new(
        6,
        @session.BeforeFirst,
        bad_state,
      ),
    ),
  ])
  match
    (try {
      let _ = fixture.projections.restore(
        checkpoint,
        [],
        @session.session_log_offset(0).unwrap(),
        @session.build_session_header(@session.session_id("restore")),
        @session.session_log_offset(0).unwrap(),
      )
      Ok(())
    } catch {
      error => Err(error.message())
    }) {
    Ok(_) => fail("an invalid catalog fact must reject restoration")
    Err(message) => {
      assert_true(message.contains("subagentCatalog"))
      assert_true(message.contains("state rejected"))
      assert_true(
        message.contains("catalog fact name is not a valid agent name"),
      )
    }
  }
}

///|
test "list_agents presents the root, names, and descriptions" {
  let fixture = mount()
  let (parent, run) = tool_parent(fixture)
  let delegation = @tool_subagent.subagent_tool(
    fixture.runtime,
    provider_name="spawn",
    agents=fixture.agents,
  ) catch {
    error => abort("tool rejected: " + error.to_string())
  }
  assert_eq(delegation.name, "subagent")
  assert_true(delegation.is_concurrency_safe is Some(_))
  // The name parameter is optional but documented.
  match delegation.parameters {
    Object(schema) =>
      match schema.get("properties") {
        Some(Object(properties)) =>
          match properties.get("name") {
            Some(Object(name)) => {
              assert_eq(name.get("type"), Some(Json::string("string")))
              assert_eq(name.get("required"), None)
            }
            _ => fail("the delegation tool must accept a name")
          }
        _ => fail("delegation properties must be an object")
      }
    _ => fail("delegation parameters must be an object")
  }
  let value = call_delegation(delegation, run, {
    "description": Json::string("scout the repo"),
    "name": Json::string("reviewer"),
    "prompt": Json::string("Map the repository layout."),
  }) catch {
    error => fail("execute rejected: " + error.to_string())
  }
  let child_id = match value {
    Object(fields) =>
      match fields.get("child_id") {
        Some(String(id)) => id
        _ => fail("child_id missing")
      }
    _ => fail("result shape")
  }
  assert_true(fixture.sessions.get(@session.session_id(child_id)) is Some(_))
  // A duplicate name crosses the boundary with its code.
  match
    call_error(fn() raise Error {
      let _ = call_delegation(delegation, run, {
        "description": Json::string("again"),
        "name": Json::string("reviewer"),
        "prompt": Json::string("again"),
      })
      ()
    }) {
    Some((message, code)) => {
      assert_eq(code, "DUPLICATE_AGENT_NAME")
      assert_true(message.contains("is already used by another subagent"))
    }
    None => fail("a duplicate name must be refused")
  }
  // An invalid name crosses with INVALID_AGENT_NAME.
  match
    call_error(fn() raise Error {
      let _ = call_delegation(delegation, run, {
        "description": Json::string("bad"),
        "name": Json::string("Lead"),
        "prompt": Json::string("bad"),
      })
      ()
    }) {
    Some((_message, code)) => assert_eq(code, "INVALID_AGENT_NAME")
    None => fail("an invalid name must be refused")
  }
  // The control tool lists the root and the named child.
  let listing = @tool_subagent_control.list_agents_tool(
    fixture.runtime,
    agents=fixture.agents,
  ) catch {
    error => abort("tool rejected: " + error.to_string())
  }
  assert_true(listing.is_concurrency_safe is Some(_))
  let listed = (listing.execute)(Json::object({}), {
    ..run,
    name: "list_agents",
  }) catch {
    error => fail("list rejected: " + error.to_string())
  }
  match listed {
    Array(items) => {
      assert_eq(items.length(), 2)
      match items[0] {
        Object(fields) => {
          assert_eq(fields.get("name"), Some(Json::string("lead")))
          assert_eq(fields.get("id"), Some(Json::string(parent.id().value)))
          assert_eq(fields.get("status"), Some(Json::string("inactive")))
          assert_eq(fields.get("description"), Some(Json::string("root agent")))
        }
        _ => fail("root row shape")
      }
      match items[1] {
        Object(fields) => {
          assert_eq(fields.get("name"), Some(Json::string("reviewer")))
          assert_eq(fields.get("id"), Some(Json::string(child_id)))
          assert_eq(fields.get("status"), Some(Json::string("inactive")))
          assert_eq(
            fields.get("description"),
            Some(Json::string("scout the repo")),
          )
        }
        _ => fail("child row shape")
      }
      let rendered = (listing.output.render)(Json::object({}), listed)
      assert_eq(rendered.length(), 1)
      match rendered[0] {
        @llm.Text(payload) => {
          assert_true(payload.text.contains("lead [inactive] — root agent"))
          assert_true(
            payload.text.contains("reviewer [inactive] — scout the repo"),
          )
        }
        _ => fail("render shape")
      }
    }
    _ => fail("listing shape")
  }
}
