// Blackbox tests for the working-directory service, its stored-change rules,
// and its typed failures.
//
// Ported from deepseek-harness
// `packages/session/working-directory/tests/working-directory.spec.ts`, the
// added `tests/stored-changes.spec.ts` (host moves beside a log that still
// holds deprecated `working-directory/change` events), and the error-code cases
// of the same suite. Cases a synchronous, seam-backed port cannot observe —
// concurrent relative changes interleaving through the per-Session promise
// chain, the `working-directory/access` waterfall, and every timer-advanced
// window — are documented in the service header's deviation notes rather than
// transplanted. The model-facing `working_directory` tool is gone: upstream
// deleted `tool-working-directory`, and only the host-callable service
// operations remain.

///|
/// The host's service value type for these tests.
struct TestService {
  _wd : @working_directory.WorkingDirectoryService[TestService]?
}

///|
/// One recording driver: injected notices land in a buffer the test reads.
fn recording_driver(notices : Array[@llm.Message]) -> @agent.AgentDriver {
  {
    cancel: fn(_cause, _options) { () },
    when_idle: fn() { () },
    run_maintenance: fn(task) raise { task() },
    send: fn(_message, _target, _wakeup) { () },
    followup: fn(_message) { () },
    steer: fn(_message) { () },
    inject: fn(message) { notices.push(message) },
  }
}

///|
/// The whole mounted fixture: context, registries, and the service.
struct Fixture {
  ctx : @cordis.Context[TestService]
  agents : @agent.AgentRegistry[TestService]
  prompt : @system_prompt.SystemPrompt[TestService]
  sessions : @session.SessionStore
  projections : @session_projection.SessionProjectionRegistry[TestService]
  service : @working_directory.WorkingDirectoryService[TestService]
  dispose : () -> Unit
}

///|
/// Mount the full working-directory fixture. `directories` and `files` name
/// what the memory filesystem answers; `default` is the fallback directory.
fn mount(
  directories? : Array[String] = [],
  files? : Array[String] = [],
  default? : String = "/proj",
) -> Fixture {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let agents = @agent.AgentRegistry::new(ctx)
  let prompt = match
    @system_prompt.SystemPrompt::new(ctx, config={
      ..@system_prompt.PromptConfig::new(),
      include_runtime_context: false,
    }) {
    Ok(prompt) => prompt
    Err(message) => abort("prompt registry rejected: " + message)
  }
  let sessions = @session.SessionStore::new()
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, sessions,
  )
  // Admission reads the committed `systemSections` projection; every assembly
  // built from an Agent carries its Session.
  match prompt.register_admission(projections) {
    Ok(_) => ()
    Err(message) => abort("admission registration rejected: " + message)
  }
  let service = match
    @working_directory.WorkingDirectoryService::new(
      ctx,
      projections~,
      sessions~,
      fs=@working_directory.memory_fs(directories~, files~),
      config={ default_directory: default, },
    ) {
    Ok(service) => service
    Err(message) => abort("working-directory service rejected: " + message)
  }
  let dispose = match service.install(prompt, agents~) {
    Ok(dispose) => dispose
    Err(message) => abort("working-directory install rejected: " + message)
  }
  let _ = agents.provide(fn(_) { { _wd: None, } })
  let _ = prompt.register(fn(_) { { _wd: None, } })
  let _ = service.register(fn(_) { { _wd: Some(service), } })
  { ctx, agents, prompt, sessions, projections, service, dispose, }
}

///|
/// One session header with `cwd` as the original project directory.
fn header_of(id : String, cwd : String?) -> @session.SessionHeader {
  {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id(id),
    created_at: 0,
    cwd,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
}

///|
/// No-op session metadata beyond the original project directory.
fn no_meta(cwd : String?) -> @session.SessionMetaOptions {
  {
    cwd,
    parent_session: None,
    created_at: None,
    is_seeded: None,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
}

///|
/// One live agent over a fresh session with `cwd` as its original project
/// directory, whose driver records injected notices.
fn agent_over(
  fixture : Fixture,
  id : String,
  cwd : String?,
  notices : Array[@llm.Message],
) -> @agent.Agent[TestService] {
  let session = fixture.sessions.create(
    id=@session.session_id(id),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some(no_meta(cwd)),
    }),
  ) catch {
    error => abort("session create rejected: " + error.message())
  }
  let agent = @agent.Agent::new(
    id=session.id(),
    session~,
    ctx=fixture.ctx,
    driver=recording_driver(notices),
  )
  publish_agent(fixture, agent)
  agent
}

///|
/// Enter and announce one agent in the fixture registry, so the service's
/// assemble guard and the tool can resolve it.
fn publish_agent(fixture : Fixture, agent : @agent.Agent[TestService]) -> Unit {
  let _detach = fixture.agents.enter(agent) catch {
    error => abort("agent enter rejected: " + error.message())
  }
  fixture.agents.announce(agent, @agent.Startup) catch {
    error => abort("agent announce rejected: " + error.message())
  }
}

///|
/// One agent over a session restored from `events` under `cwd`.
fn restored_agent(
  fixture : Fixture,
  id : String,
  cwd : String?,
  events : Array[@session.SessionEvent],
  notices : Array[@llm.Message],
) -> @agent.Agent[TestService] {
  let session = fixture.sessions.create(
    id=@session.session_id(id),
    options=@session.Restored({
      seed: events,
      meta: header_of(id, cwd),
      inherited_event_count: offset(0),
      event_state: @session.Detached,
    }),
  ) catch {
    error => abort("session restore rejected: " + error.message())
  }
  let agent = @agent.Agent::new(
    id=session.id(),
    session~,
    ctx=fixture.ctx,
    driver=recording_driver(notices),
  )
  publish_agent(fixture, agent)
  agent
}

///|
/// The error message one raising call produced, or `"accepted"`.
fn rejection(action : () -> Unit raise) -> String {
  let outcome : Result[Unit, Error] = Ok(action()) catch { error => Err(error) }
  match outcome {
    Ok(_) => "accepted"
    Err(Failure(message)) => message
    Err(error) => error.to_string()
  }
}

///|
/// The `cwd` of the LAST Host move a session's log holds, or `None`.
fn logged_cwd(session : @session.Session) -> String? {
  let mut found : String? = None
  for event in session.own_events() {
    match event.data {
      @session.Extension(name, data) if name == "workspace-root/change" =>
        match data {
          Object(entries) =>
            match entries.get("cwd") {
              Some(String(path)) => found = Some(path)
              _ => ()
            }
          _ => ()
        }
      _ => ()
    }
  }
  found
}

///|
/// The `cwd` payloads of every Host move a session's log holds.
fn logged_moves(session : @session.Session) -> Array[String] {
  let moves : Array[String] = []
  for event in session.own_events() {
    match event.data {
      @session.Extension(name, data) if name == "workspace-root/change" =>
        match data {
          Object(entries) =>
            match entries.get("cwd") {
              Some(String(path)) => moves.push(path)
              _ => ()
            }
          _ => ()
        }
      _ => ()
    }
  }
  moves
}

///|
/// The text of the first injected notice, or `None`.
fn notice_text(notices : Array[@llm.Message]) -> String? {
  if notices.length() == 0 {
    return None
  }
  match notices[0].content[0] {
    @llm.Text(block) => Some(block.text)
    _ => None
  }
}

///|
/// One validated log offset, or the test aborts.
fn offset(n : Int) -> @session.SessionLogOffset {
  match @session.session_log_offset(n) {
    Ok(value) => value
    Err(message) => abort("bad offset: " + message)
  }
}

///|
/// Register a fresh working-directory projection on a foreign registry —
/// the restore tests replay committed events through an unmounted store.
fn replay_projection(
  registry : @session_projection.SessionProjectionRegistry[TestService],
) -> Unit {
  let _ = registry.register(
    @session_projection.ProjectionDefinition::new(
      "workingDirectory",
      fn(_state) { Ok(()) },
      fn(header, _inherited) {
        match header.cwd {
          Some(cwd) => Json::string(cwd)
          None => Json::null()
        }
      },
      fn(state, event) {
        match event.data {
          @session.Extension(name, data) if name == "workspace-root/change" =>
            match data {
              Object(entries) =>
                match entries.get("cwd") {
                  Some(String(path)) => Json::string(path)
                  _ => state
                }
              _ => state
            }
          _ => state
        }
      },
      state_version=3,
    ),
  ) catch {
    error => abort("projection rejected: " + error.message())
  }
}

///|
test "set changes the directory, logs the event, queues the notice, and leaves siblings alone" {
  let fixture = mount(directories=["/proj", "/proj/child"])
  let notices : Array[@llm.Message] = []
  let agent = agent_over(fixture, "owner", Some("/proj"), notices)
  let sibling = agent_over(fixture, "sibling", Some("/proj"), [])
  let changed = fixture.service.set(agent, "child")
  assert_eq(changed, "/proj/child")
  assert_eq(fixture.service.get(agent.session), "/proj/child")
  assert_eq(fixture.service.get(sibling.session), "/proj")
  // The immutable header keeps the original project.
  assert_eq(agent.session.header.cwd, Some("/proj"))
  assert_eq(logged_cwd(agent.session), Some("/proj/child"))
  assert_eq(
    notice_text(notices),
    Some("The working directory changed from \"/proj\" to \"/proj/child\"."),
  )
  (fixture.dispose)()
}

///|
test "a restored session replays the change event through the projection" {
  let fixture = mount(directories=["/proj", "/proj/child"])
  let agent = agent_over(fixture, "owner", Some("/proj"), [])
  let _ = fixture.service.set(agent, "/proj/child")
  // A fresh store plus a registered projection replays the committed log.
  let restored_store = @session.SessionStore::new()
  let restored_projections = @session_projection.SessionProjectionRegistry::new(
    fixture.ctx,
    restored_store,
  )
  replay_projection(restored_projections)
  let restored = @session.Session::from_restore(
    @session.session_id("restored"),
    agent.session.snapshot_events(),
    header_of("restored", Some("/proj")),
    offset(0),
    @session.Detached,
  ) catch {
    error => abort("restore rejected: " + error.message())
  }
  let state = restored_projections.state_of(restored, "workingDirectory")
  assert_eq(state, Some(Json::string("/proj/child")))
  (fixture.dispose)()
}

///|
test "ensure recovers to the original project when the recorded directory disappeared" {
  // Commit a change on a filesystem where both directories exist.
  let before = mount(directories=["/proj", "/proj/old"])
  let owner = agent_over(before, "owner", Some("/proj"), [])
  let _ = before.service.set(owner, "/proj/old")
  // The same log on a filesystem where the recorded directory vanished.
  let after = mount(directories=["/proj"])
  let notices : Array[@llm.Message] = []
  let restored = restored_agent(
    after,
    "owner",
    Some("/proj"),
    owner.session.snapshot_events(),
    notices,
  )
  let recovered = after.service.ensure(restored)
  assert_eq(recovered, "/proj")
  assert_eq(logged_cwd(restored.session), Some("/proj"))
  assert_eq(
    notice_text(notices),
    Some(
      "The working directory \"/proj/old\" is unavailable. The working directory is now \"/proj\".",
    ),
  )
  (before.dispose)()
  (after.dispose)()
}

///|
test "recovery with no surviving original fails closed" {
  let fixture = mount(directories=[], default="/fallback")
  let notices : Array[@llm.Message] = []
  let agent = agent_over(fixture, "owner", Some("/also-gone"), notices)
  assert_eq(
    rejection(fn() raise Error {
      let _ = fixture.service.ensure(agent)
      ()
    }),
    "working-directory: directory does not exist: \"/also-gone\"; the current working directory \"/also-gone\" is also unavailable",
  )
  assert_eq(logged_cwd(agent.session), None)
  assert_eq(notices.length(), 0)
  (fixture.dispose)()
}

///|
test "empty and non-directory paths are rejected without durable change" {
  let fixture = mount(directories=["/proj", "/proj/real"], files=["/proj/file"])
  let notices : Array[@llm.Message] = []
  let agent = agent_over(fixture, "owner", Some("/proj"), notices)
  assert_eq(
    rejection(fn() raise Error {
      let _ = fixture.service.set(agent, "")
      ()
    }),
    "working-directory: path must not be empty",
  )
  assert_eq(
    rejection(fn() raise Error {
      let _ = fixture.service.set(agent, "file")
      ()
    }),
    "working-directory: directory does not exist: \"file\"",
  )
  assert_eq(
    rejection(fn() raise Error {
      let _ = fixture.service.set(agent, "missing")
      ()
    }),
    "working-directory: directory does not exist: \"missing\"",
  )
  assert_eq(logged_cwd(agent.session), None)
  assert_eq(notices.length(), 0)
  (fixture.dispose)()
}

///|
test "a no-op change appends nothing and queues nothing" {
  let fixture = mount(directories=["/proj"])
  let notices : Array[@llm.Message] = []
  let agent = agent_over(fixture, "owner", Some("/proj"), notices)
  let directory = fixture.service.set(agent, "/proj")
  assert_eq(directory, "/proj")
  assert_eq(logged_cwd(agent.session), None)
  assert_eq(notices.length(), 0)
  (fixture.dispose)()
}

///|
test "sessions without an origin fall back to the default directory" {
  let fixture = mount(directories=["/fallback"], default="/fallback")
  let notices : Array[@llm.Message] = []
  let agent = agent_over(fixture, "originless", None, notices)
  assert_eq(fixture.service.get(agent.session), "/fallback")
  // ensure on a live default records it durably.
  let directory = fixture.service.ensure(agent)
  assert_eq(directory, "/fallback")
  assert_eq(logged_cwd(agent.session), Some("/fallback"))
  (fixture.dispose)()
}

///|
test "a relative default directory is rejected at construction" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let sessions = @session.SessionStore::new()
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, sessions,
  )
  match
    @working_directory.WorkingDirectoryService::new(
      ctx,
      projections~,
      sessions~,
      fs=@working_directory.memory_fs(),
      config={ default_directory: "relative/dir", },
    ) {
    Ok(_) => fail("a relative default directory must be rejected")
    Err(message) =>
      assert_eq(
        message, "working-directory: defaultDirectory must be absolute: \"relative/dir\"",
      )
  }
}

///|
test "the required context renders the current directory and survives stripping" {
  let fixture = mount(directories=["/proj", "/proj/{{var}}"])
  let agent = agent_over(fixture, "owner", Some("/proj"), [])
  let _ = fixture.service.set(agent, "/proj/{{var}}")
  // The context provider sees the session through the store.
  let context = @agent.assemble_context_for(agent).with_field(
    @agent.agent_id_field,
    Json::string(agent.id().value),
  )
  let assembly = match fixture.prompt.assemble(context~) {
    Ok(assembly) => assembly
    Err(message) => abort("assemble rejected: " + message)
  }
  let rendered = match @system_prompt.render_context_snapshot(assembly) {
    Ok(text) => text
    Err(message) => abort("render rejected: " + message)
  }
  assert_true(
    rendered.contains("Current working directory: \"/proj/{{var}}\"."),
  )
  // The assemble guard re-fills the required context when a later transform
  // removed it.
  let stripped = fixture.prompt.on_assemble(fixture.ctx, fn(
    _assembly,
    _context,
    next,
  ) {
    let assembly = next()
    let kept : Array[@system_prompt.AssembledContext] = []
    for entry in assembly.contexts {
      if entry.name != "working-directory:current" {
        kept.push(entry)
      }
    }
    { ..assembly, contexts: kept, }
  })
  let guarded = match fixture.prompt.assemble(context~) {
    Ok(assembly) => assembly
    Err(message) => abort("guarded assemble rejected: " + message)
  }
  let guarded_rendered = match @system_prompt.render_context_snapshot(guarded) {
    Ok(text) => text
    Err(message) => abort("render rejected: " + message)
  }
  assert_true(
    guarded_rendered.contains("Current working directory: \"/proj/{{var}}\"."),
  )
  let _ = stripped()
  (fixture.dispose)()
}

///|
/// One stored `working-directory/change` event, the deprecated form earlier
/// releases wrote.
fn stored_change(directory : String) -> @session.SessionEventData {
  @session.Extension(
    "working-directory/change",
    Json::object({ "cwd": Json::string(directory) }),
  )
}

///|
test "a stored working-directory/change moves nothing" {
  let fixture = mount(directories=["/proj", "/proj/inside", "/outside"])
  let agent = agent_over(fixture, "stored", Some("/proj"), [])
  for stored in ["/proj/inside", "/outside", "/proj"] {
    let _ = agent.session.append(stored_change(stored)) catch {
      error => abort("stored change rejected: " + error.message())
    }
    assert_eq(fixture.service.get(agent.session), "/proj")
    assert_eq(
      fixture.projections.state_of(agent.session, "workingDirectory"),
      Some(Json::string("/proj")),
    )
  }
  // The next request tells the model the Host's directory, not the stored one.
  let context = @agent.assemble_context_for(agent).with_field(
    @agent.agent_id_field,
    Json::string(agent.id().value),
  )
  let assembly = match fixture.prompt.assemble(context~) {
    Ok(assembly) => assembly
    Err(message) => abort("assemble rejected: " + message)
  }
  let rendered = match @system_prompt.render_context_snapshot(assembly) {
    Ok(text) => text
    Err(message) => abort("render rejected: " + message)
  }
  assert_true(rendered.contains("Current working directory: \"/proj\"."))
  (fixture.dispose)()
}

///|
test "host moves follow a log that also holds stored changes" {
  let fixture = mount(directories=["/proj", "/proj/inside", "/outside"])
  let agent = agent_over(fixture, "host-moved", Some("/proj"), [])
  let _ = agent.session.append(stored_change("/proj/inside")) catch {
    error => abort("stored change rejected: " + error.message())
  }
  // The stored change moved nothing, so a Host move to the same directory is
  // a change of its own.
  assert_eq(fixture.service.set(agent, "/proj/inside"), "/proj/inside")
  assert_eq(fixture.service.set(agent, "/outside"), "/outside")
  assert_eq(logged_moves(agent.session), ["/proj/inside", "/outside"])
  let _ = agent.session.append(stored_change("/proj")) catch {
    error => abort("stored change rejected: " + error.message())
  }
  assert_eq(fixture.service.get(agent.session), "/outside")
  assert_eq(
    fixture.projections.state_of(agent.session, "workingDirectory"),
    Some(Json::string("/outside")),
  )
  (fixture.dispose)()
}

///|
test "a version-1 projection row refolds the journal instead of being trusted" {
  let fixture = mount(directories=["/proj", "/proj/child"])
  let agent = agent_over(fixture, "refolded", Some("/proj"), [])
  let _ = fixture.service.set(agent, "/proj/child")
  let events = agent.session.snapshot_events()
  let stale = @session_projection.ProjectionCheckpointRow::new(
    1,
    @session.At(events[events.length() - 1].seq),
    Json::string("/stale"),
  )
  let checkpoint : @session_projection.ProjectionCheckpoint = Map([
    ("workingDirectory", stale),
  ])
  let restored = fixture.projections.restore(
    checkpoint,
    events,
    offset(0),
    header_of("refolded", Some("/proj")),
    offset(0),
  ) catch {
    error => abort("restore rejected: " + error.message())
  }
  let row = match restored.checkpoint.get("workingDirectory") {
    Some(row) => row
    None => abort("no workingDirectory row")
  }
  assert_eq(row.ver, 3)
  assert_eq(row.val, Json::string("/proj/child"))
  (fixture.dispose)()
}

///|
test "typed failures carry their upstream codes" {
  let fixture = mount(directories=["/proj"])
  let agent = agent_over(fixture, "owner", Some("/proj"), [])
  assert_eq(
    rejection(fn() raise Error {
      let _ = fixture.service.set(agent, "")
      ()
    }),
    "working-directory: path must not be empty",
  )
  match
    (try {
      let _ = fixture.service.set(agent, "")
      Ok(())
    } catch {
      error => Err(error)
    }) {
    Ok(_) => fail("an empty path must be rejected")
    Err(@working_directory.WorkingDirectoryError::EmptyPath) =>
      assert_eq(
        @working_directory.WorkingDirectoryError::EmptyPath.code(),
        Some("WORKING_DIRECTORY_INVALID"),
      )
    Err(_) => fail("unexpected failure arm")
  }
  match
    (try {
      let _ = fixture.service.set(agent, "missing")
      Ok(())
    } catch {
      error => Err(error)
    }) {
    Ok(_) => fail("a missing directory must be rejected")
    Err(@working_directory.WorkingDirectoryError::DirectoryMissing(_)) =>
      assert_eq(
        @working_directory.WorkingDirectoryError::DirectoryMissing("missing").code(),
        Some("WORKING_DIRECTORY_NOT_FOUND"),
      )
    Err(_) => fail("unexpected failure arm")
  }
  (fixture.dispose)()
}

///|
test "recovery reports the original project and the recorded directory as unavailable" {
  let before = mount(directories=["/proj", "/proj/old"])
  let owner = agent_over(before, "owner", Some("/proj"), [])
  let _ = before.service.set(owner, "/proj/old")
  // The same log on a filesystem where both the recorded directory and the
  // original project are gone.
  let after = mount(directories=[], default="/fallback")
  let restored = restored_agent(
    after,
    "owner",
    Some("/proj"),
    owner.session.snapshot_events(),
    [],
  )
  match
    (try {
      let _ = after.service.ensure(restored)
      Ok(())
    } catch {
      error => Err(error)
    }) {
    Ok(_) => fail("missing original must fail")
    Err(
      @working_directory.WorkingDirectoryError::Unavailable(original, current)
    ) => {
      assert_eq(original, "/proj")
      assert_eq(current, "/proj/old")
      assert_eq(
        @working_directory.WorkingDirectoryError::Unavailable(
          "/proj", "/proj/old",
        ).code(),
        Some("WORKING_DIRECTORY_UNAVAILABLE"),
      )
    }
    Err(error) => fail("unexpected failure arm: " + error.message())
  }
  (before.dispose)()
  (after.dispose)()
}

///|
test "the disposed owning context answers the unavailable code" {
  let fixture = mount(directories=["/proj"])
  let key = @scope.ScopeKey::new()
  let scope = match @scope.create_scope(fixture.ctx, key) {
    Ok(scope) => scope
    Err(_error) => abort("scope rejected")
  }
  let session = fixture.sessions.create(
    id=@session.session_id("disposed"),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some(no_meta(Some("/proj"))),
    }),
  ) catch {
    error => abort("session rejected: " + error.message())
  }
  let scoped = @agent.Agent::new(
    id=session.id(),
    session~,
    ctx=scope.ctx(),
    driver=recording_driver([]),
  )
  publish_agent(fixture, scoped)
  scope.dispose()
  match
    (try {
      let _ = fixture.service.ensure(scoped)
      Ok(())
    } catch {
      error => Err(error)
    }) {
    Ok(_) => fail("a disposed context must be rejected")
    Err(@working_directory.WorkingDirectoryError::AgentInactive) =>
      assert_eq(
        @working_directory.WorkingDirectoryError::AgentInactive.code(),
        Some("WORKING_DIRECTORY_UNAVAILABLE"),
      )
    Err(error) => fail("unexpected failure arm: " + error.message())
  }
  (fixture.dispose)()
}

///|
test "errno classification keeps the shared filesystem codes" {
  let classified = @working_directory.fs_error_from_errno(
    "read", "~/a", "ENOENT", "",
  )
  assert_eq(classified.message, "cannot read \"~/a\": not found")
  assert_eq(classified.code.name(), "FS_NOT_FOUND")
  assert_eq(
    @working_directory.fs_error_from_errno("stat", "a", "EPERM", "").code.name(),
    "FS_PERMISSION_DENIED",
  )
  assert_eq(
    @working_directory.fs_error_from_errno("write", "a", "EISDIR", "").code.name(),
    "FS_NOT_REGULAR_FILE",
  )
  let unclassified = @working_directory.fs_error_from_errno(
    "read", "a", "ELOOP", "ELOOP: injected",
  )
  assert_eq(unclassified.message, "cannot read \"a\": ELOOP: injected")
  assert_eq(unclassified.code.name(), "FS_IO_ERROR")
  assert_eq(@working_directory.fs_error_codes.length(), 16)
  assert_eq(
    @working_directory.fs_error_code_of("FS_PATCH_MISMATCH").map(fn(code) {
      code.name()
    }),
    Some("FS_PATCH_MISMATCH"),
  )
}
