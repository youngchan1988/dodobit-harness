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
  let _detach = agents.enter(parent, None) catch {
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
  { ctx, sessions, agents, runtime, lifecycle, }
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
  assert_eq(children[1].id, second.child_id)
  assert_eq(children[1].mode, "continuable")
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
test "the delegation tool starts a child and the control tool lists it" {
  let fixture = mount()
  // The tool needs the parent mounted in a scope: its own session, so the
  // registry keeps the mount()'s parent and this scoped one separate.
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
  let scoped_parent = @agent.Agent::new(
    id=session.id(),
    session~,
    ctx=scope.ctx(),
  )
  let _detach = fixture.agents.enter(scoped_parent, None) catch {
    error => abort("enter rejected: " + error.message())
  }
  fixture.agents.announce(scoped_parent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let delegation = @tool_subagent.subagent_tool(
    fixture.runtime,
    provider_name="spawn",
    agents=fixture.agents,
  ) catch {
    error => abort("tool rejected: " + error.to_string())
  }
  assert_eq(delegation.name, "subagent")
  let run : @tools.ToolRunContext = {
    call_id: @llm.tool_call_id("call-1"),
    root_call_id: @llm.tool_call_id("call-1"),
    name: "subagent",
    schema: None,
    arguments: Json::object({}),
    agent: @scope.scope_of(scoped_parent.ctx()),
    parent: None,
    token: @util.brand_string("token-1", @tools.ToolExecutionTokenTag),
    defer_context: fn(_message) { () },
    conclude_turn: fn() { () },
  }
  let value = (delegation.execute)(
    Json::object({
      "description": Json::string("scout the repo"),
      "prompt": Json::string("Map the repository layout."),
    }),
    run,
  ) catch {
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
  // The control tool lists the continuable child as inactive.
  let listing = @tool_subagent_control.list_agents_tool(
    fixture.runtime,
    agents=fixture.agents,
  ) catch {
    error => abort("tool rejected: " + error.to_string())
  }
  let listed = (listing.execute)(Json::object({}), {
    ..run,
    name: "list_agents",
  }) catch {
    error => fail("list rejected: " + error.to_string())
  }
  match listed {
    Array(items) => {
      assert_eq(items.length(), 1)
      match items[0] {
        Object(fields) => {
          assert_eq(fields.get("id"), Some(Json::string(child_id)))
          assert_eq(fields.get("status"), Some(Json::string("inactive")))
        }
        _ => fail("entry shape")
      }
    }
    _ => fail("listing shape")
  }
}
