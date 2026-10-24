// Blackbox tests for the preset registry.
//
// Ported from deepseek-harness
// `packages/preset/agent-preset-registry/tests` (definition validation,
// roster semantics, session binding) reduced to the loader-free surface
// the port carries: entry-list problems, registration diagnostics, roster
// ordering, resolve, the agentPreset projection, blank-session selection,
// and the display copy.

///|
/// The error message one raising call produced, or `"accepted"`.
fn rejection(action : () -> Unit raise @preset.PresetError) -> String {
  let outcome : Result[Unit, @preset.PresetError] = try {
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
/// One minimal definition.
fn definition(id : String, order? : Double) -> @preset.PresetDefinition {
  {
    id,
    name: None,
    description: None,
    order,
    plugins: [{ name: "plugin-a", group: false, config: Json::object({}), }],
  }
}

///|
/// The mounted registry fixture.
struct Fixture {
  sessions : @session.SessionStore
  projections : @session_projection.SessionProjectionRegistry[Unit]
  registry : @preset.AgentPresetRegistry[Unit]
}

///|
/// Mount the registry over fresh stores.
fn mount(default? : String = "standard") -> Fixture {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let sessions = @session.SessionStore::new()
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, sessions,
  )
  let registry = match
    @preset.AgentPresetRegistry::new(ctx, projections~, config={
      default,
      selected_default: None,
    }) {
    Ok(registry) => registry
    Err(message) => abort("registry rejected: " + message)
  }
  { sessions, projections, registry, }
}

///|
/// One live session.
fn blank_session(
  store : @session.SessionStore,
  id : String,
) -> @session.Session {
  store.create(
    id=@session.session_id(id),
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
}

///|
test "entry_list_problem validates rows and nested groups" {
  assert_eq(
    @preset.entry_list_problem(Json::object({})),
    Some("the composition must be a top-level list of plugin rows"),
  )
  assert_eq(
    @preset.entry_list_problem(
      Json::array([Json::object({ "name": Json::string("plugin-a") })]),
    ),
    None,
  )
  assert_eq(
    @preset.entry_list_problem(
      Json::array([Json::object({ "config": Json::object({}) })]),
    ),
    Some("row 1 names no plugin (a \"name\" string is required)"),
  )
  assert_eq(
    @preset.entry_list_problem(
      Json::array([
        Json::object({
          "name": Json::string("group-a"),
          "group": Json::boolean(true),
          "config": Json::object({}),
        }),
      ]),
    ),
    Some("group row 1 must hold a list of plugin rows"),
  )
  assert_eq(
    @preset.entry_list_problem(Json::array([Json::string("not-a-row")])),
    Some("row 1 is not a plugin row (expected a map with a \"name\")"),
  )
}

///|
test "registration rejects empty ids and duplicates, and keeps problems visible" {
  let fixture = mount()
  match fixture.registry.register(definition("  ")) {
    Ok(_) => fail("an empty id must be rejected")
    Err(message) => assert_eq(message, "Preset id must not be empty")
  }
  let _ = match fixture.registry.register(definition("standard")) {
    Ok(dispose) => dispose
    Err(message) => abort("register rejected: " + message)
  }
  match fixture.registry.register(definition("standard")) {
    Ok(_) => fail("a duplicate must be rejected")
    Err(message) => assert_eq(message, "Duplicate agent preset: standard")
  }
  // A definition whose composition is invalid stays listed but broken.
  let broken : @preset.PresetDefinition = {
    ..definition("broken-one"),
    plugins: [{ name: "", group: false, config: Json::object({}), }],
  }
  let _ = match fixture.registry.register(broken) {
    Ok(dispose) => dispose
    Err(message) => abort("register rejected: " + message)
  }
  let rows = fixture.registry.list()
  assert_eq(rows.length(), 2)
  let broken_row = rows.filter(fn(row) { row.id == "broken-one" })[0]
  assert_eq(
    broken_row.broken,
    Some("row 1 names no plugin (a \"name\" string is required)"),
  )
  assert_eq(rows.filter(fn(row) { row.id == "standard" })[0].broken, None)
}

///|
test "the roster sorts by order with unset last, then id by code units" {
  let fixture = mount()
  let _ = match fixture.registry.register(definition("zeta", order=2.0)) {
    Ok(dispose) => dispose
    Err(message) => abort(message)
  }
  let _ = match fixture.registry.register(definition("alpha", order=1.0)) {
    Ok(dispose) => dispose
    Err(message) => abort(message)
  }
  let _ = match fixture.registry.register(definition("unsorted")) {
    Ok(dispose) => dispose
    Err(message) => abort(message)
  }
  let _ = match fixture.registry.register(definition("standard")) {
    Ok(dispose) => dispose
    Err(message) => abort(message)
  }
  let ids = fixture.registry.list().map(fn(row) { row.id })
  assert_eq(ids, ["alpha", "zeta", "standard", "unsorted"])
  // The default is marked.
  let roster = fixture.registry.roster()
  assert_eq(
    roster.presets.filter(fn(row) { row.is_default }).map(fn(row) { row.id }),
    ["standard"],
  )
}

///|
test "resolve answers the default, a known id, or a structured failure" {
  let fixture = mount()
  // Nothing registered: the default cannot resolve either.
  match fixture.registry.resolve() {
    Ok(_) => fail("an empty registry must not resolve")
    Err(@preset.NotFound(wanted, available)) => {
      assert_eq(wanted, "standard")
      assert_eq(available, [])
    }
    Err(_) => fail("wrong error")
  }
  let _ = match fixture.registry.register(definition("standard")) {
    Ok(dispose) => dispose
    Err(message) => abort(message)
  }
  let resolved = match fixture.registry.resolve() {
    Ok(row) => row
    Err(_) => fail("the default must resolve once registered")
  }
  assert_eq(resolved.id, "standard")
  assert_eq(resolved.is_default, true)
  match fixture.registry.resolve(id="missing") {
    Ok(_) => fail("an unknown id must not resolve")
    Err(@preset.NotFound(wanted, available)) => {
      assert_eq(wanted, "missing")
      assert_eq(available, ["standard"])
    }
    Err(_) => fail("wrong error")
  }
}

///|
test "the projection tracks the header and selection events" {
  let fixture = mount()
  let session = fixture.sessions.create(
    id=@session.session_id("preset-session"),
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
        agent_preset: Some("header-preset"),
      }),
    }),
  ) catch {
    error => abort("session rejected: " + error.message())
  }
  assert_eq(fixture.registry.preset_for_session(session), Some("header-preset"))
  let _ = session.append(
    @session.Extension(
      @preset.selected_event,
      Json::object({ "agentPreset": Json::string("switched") }),
    ),
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_eq(fixture.registry.preset_for_session(session), Some("switched"))
}

///|
test "select commits on a blank session and locks after the first turn" {
  let fixture = mount()
  let _ = match fixture.registry.register(definition("standard")) {
    Ok(dispose) => dispose
    Err(message) => abort(message)
  }
  let _ = match fixture.registry.register(definition("minimal")) {
    Ok(dispose) => dispose
    Err(message) => abort(message)
  }
  let session = blank_session(fixture.sessions, "chooser")
  let agent = @agent.Agent::new(
    id=session.id(),
    session~,
    ctx=@cordis.Context::new(),
  )
  let selected = fixture.registry.select(agent, "minimal")
  assert_eq(selected, "minimal")
  assert_eq(fixture.registry.preset_for_session(session), Some("minimal"))
  // A re-selection of the recorded preset is a no-op.
  assert_eq(fixture.registry.select(agent, "minimal"), "minimal")
  // An unknown preset is refused without logging.
  assert_eq(
    rejection(fn() {
      let _ = fixture.registry.select(agent, "missing")
      ()
    }),
    "Unknown agent preset: missing (available: standard, minimal)",
  )
  // After the first turn the session is locked.
  let _ = session.append(@session.TurnStart({ turn: 1, })) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_eq(
    rejection(fn() {
      let _ = fixture.registry.select(agent, "standard")
      ()
    }),
    "This session has already started (chooser)",
  )
}

///|
test "the display copy resolves built-ins and falls back to metadata" {
  assert_eq(@preset.is_built_in_preset("standard", None), true)
  assert_eq(@preset.is_built_in_preset("standard", Some("Named")), false)
  assert_eq(@preset.is_built_in_preset("custom", None), false)
  let translated = @preset.preset_display_text("standard", None, None, fn(key) {
    "T:" + key
  })
  assert_eq(translated.0, "T:presetStandardName")
  assert_eq(translated.1, Some("T:presetStandardDescription"))
  let own = @preset.preset_display_text(
    "custom",
    Some("My preset"),
    Some("Does things"),
    fn(key) { "T:" + key },
  )
  assert_eq(own.0, "My preset")
  assert_eq(own.1, Some("Does things"))
  let fallback = @preset.preset_display_text("custom", None, None, fn(key) {
    "T:" + key
  })
  assert_eq(fallback.0, "custom")
}
