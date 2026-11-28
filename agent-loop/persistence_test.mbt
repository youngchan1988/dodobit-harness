// The optional session-persistence seam and the loop branches that read it.
//
// `sessionPersistence` is the one service the loop treats as *absent by
// default* (`index.ts:430`, `:732`, `:860`), so every branch that reads it has
// two arms and both are exercised here against an in-memory backend. The
// backend is a test double, not a port of `dsh-session-persistence` — see
// `persistence.mbt`'s header for why that package has no stage.

///|
/// An in-memory persistence backend: a per-identity event log plus the headers
/// and inherited counts stored with it.
struct FakePersistence {
  log : Map[String, Array[@session.SessionEvent]]
  headers : Map[String, @session.SessionHeader]
  inherited : Map[String, @session.SessionLogOffset]
  closed : Array[String]
  /// Identities `open` must refuse with `SessionPersistenceNotFoundError`, so a
  /// case can exercise the restore-then-create fallback (`index.ts:494-499`).
  absent : Array[String]
  /// Identities `open` must refuse with `SessionAlreadyOwnedError` — the
  /// non-absence backend failure the fallback must NOT swallow (`index.ts:497`).
  owned : Array[String]
  /// Fork parents `create` was handed, in call order.
  fork_sources : Array[@agent_loop.ForkParentSource]
  /// `flush:<id>` / `create` markers, so a case can assert the durability
  /// barrier ordering the loop owes a sharing backend.
  order : Array[String]
}

///|
/// An empty backend.
fn FakePersistence::new() -> FakePersistence {
  {
    log: Map([]),
    headers: Map([]),
    inherited: Map([]),
    closed: [],
    absent: [],
    owned: [],
    fork_sources: [],
    order: [],
  }
}

///|
/// Seed one stored identity with a durable log.
fn FakePersistence::seed(
  self : FakePersistence,
  id : @session.SessionId,
  header : @session.SessionHeader,
  inherited_event_count : @session.SessionLogOffset,
  events : Array[@session.SessionEvent],
) -> Unit {
  self.log.set(id.value, events)
  self.headers.set(id.value, header)
  self.inherited.set(id.value, inherited_event_count)
}

///|
/// Whether this backend holds a stored identity.
fn FakePersistence::holds(self : FakePersistence, id : String) -> Bool {
  self.log.contains(id)
}

///|
/// The stored log for one identity, or `[]`.
fn FakePersistence::events(
  self : FakePersistence,
  id : String,
) -> Array[@session.SessionEvent] {
  match self.log.get(id) {
    Some(events) => events
    None => []
  }
}

///|
/// One handle onto an identity this backend holds.
fn FakePersistence::handle(
  self : FakePersistence,
  id : @session.SessionId,
) -> @agent_loop.SessionHandle {
  @agent_loop.SessionHandle::new(
    id~,
    header=self.headers.get(id.value).unwrap(),
    inherited_event_count=self.inherited.get(id.value).unwrap(),
    access=@agent_loop.Write,
    read=fn(offset, length) {
      @agent_loop.SessionHandleReadResult::new(
        event_state=@session.Detached,
        events=event_window(self.events(id.value), offset.unwrap_or(0), length),
      )
    },
    append=fn(events) {
      let existing = self.events(id.value)
      let merged = existing.copy()
      merged.append(events)
      self.log.set(id.value, merged)
    },
    flush=fn() { () },
    close=fn() { self.closed.push(id.value) },
  )
}

///|
/// This backend as the service the loop reads.
fn FakePersistence::backend(
  self : FakePersistence,
) -> @agent_loop.SessionPersistence {
  @agent_loop.SessionPersistence::new(
    create=fn(header, inherited_event_count, parent_source) raise {
      let id = header.id
      if self.log.contains(id.value) {
        raise @agent_loop.SessionPersistenceError::SessionAlreadyExistsError(id)
      }
      self.order.push("create")
      // A sharing backend stores the supplied history — the child's complete
      // constructor log — and the loop must not append that prefix again.
      let stored = match parent_source {
        Some(source) => {
          self.fork_sources.push(source)
          source.events.copy()
        }
        None => []
      }
      self.seed(id, header, inherited_event_count, stored)
      self.handle(id)
    },
    open=fn(id, _access) raise {
      if self.owned.contains(id.value) {
        raise @agent_loop.SessionPersistenceError::SessionAlreadyOwnedError(id)
      }
      if self.absent.contains(id.value) || !self.log.contains(id.value) {
        raise @agent_loop.SessionPersistenceError::SessionPersistenceNotFoundError(
          id,
        )
      }
      self.handle(id)
    },
  )
}

///|
/// The `[start, start + length)` window of one event list, with the TS
/// `read(offset, length)` semantics: an offset at or past the end is empty.
fn event_window(
  events : Array[@session.SessionEvent],
  start : Int,
  length : Int?,
) -> Array[@session.SessionEvent] {
  let out : Array[@session.SessionEvent] = []
  if start >= events.length() {
    return out
  }
  let end = match length {
    Some(limit) =>
      if start + limit < events.length() {
        start + limit
      } else {
        events.length()
      }
    None => events.length()
  }
  for index = start; index < end; index = index + 1 {
    out.push(events[index])
  }
  out
}

///|
/// The durable log one session store holds, as the backend would store it.
fn durable_events(
  store : @session.SessionStore,
  id : @session.SessionId,
) -> Array[@session.SessionEvent] {
  match store.get(id) {
    Some(session) => session.snapshot_events()
    None => []
  }
}

///|
/// The refusal text of one call, or `"<ok>"`.
fn[T] persistence_refusal(action : () -> T raise) -> String {
  match
    (try {
      let _ = action()
      Ok("<ok>")
    } catch {
      error => Err(@llm.error_chain(error))
    }) {
    Ok(message) => message
    Err(error) => error
  }
}

///|
/// Source: `errors.ts:12-19` — the absent-session refusal's message is the TS
/// `super(...)` text verbatim.
test "renders the persistence refusals with the TS messages (errors.ts:12)" {
  let id = @session.session_id("missing")
  assert_eq(
    @agent_loop.SessionPersistenceError::SessionPersistenceNotFoundError(id).message(),
    "session \"missing\" not found",
  )
  assert_eq(
    @agent_loop.SessionPersistenceError::SessionAlreadyExistsError(id).message(),
    "session \"missing\" already exists",
  )
  assert_eq(
    @agent_loop.SessionPersistenceError::SessionAlreadyOwnedError(id).message(),
    "session \"missing\" is already owned by an active write handle",
  )
  assert_eq(
    @agent_loop.SessionPersistenceError::SessionReadOnlyError(id, "append").message(),
    "session \"missing\": append is not available on a read handle",
  )
  // `errors.ts:67-77` — the closed-handle refusal names the refused operation,
  // which is why the variant carries it.
  assert_eq(
    @agent_loop.SessionPersistenceError::SessionHandleClosedError(id, "append").message(),
    "session \"missing\": append on a closed handle",
  )
}

///|
/// Source: `index.ts:430`, `:732`, `:860` — every read is the typed
/// `ctx.get('sessionPersistence')`, so an unmounted service is `None` rather
/// than a failure.
test "resolve the persistence service by name, or not at all (index.ts:430)" {
  let ctx : @cordis.Context[AgentLoopHost] = @cordis.Context::new()
  assert_true(
    @agent_loop.SessionPersistence::from_context(ctx, fn(service) {
      match service {
        Persist(backend) => Some(backend)
        _ => None
      }
    })
    is None,
  )
}

///|
/// Source: `index.ts:731-739` — with a backend mounted, `create` takes the
/// fresh session's write ownership and flushes the unstored suffix before
/// publication, then the lifecycle's teardown closes the handle.
test "create stores the fresh session through the mounted backend (index.ts:731)" {
  let backend = FakePersistence::new()
  let harness = loop_harness(persistence=backend.backend())
  let agent = loop_create(harness, "stored", options=mock_options())
  // What the loop flushed before publication is the session's own log at that
  // point — the constructor seed and nothing else.
  let stored = backend.events("stored")
  assert_eq(
    stored.length(),
    durable_events(harness.sessions, loop_agent_id("stored")).length(),
  )
  // A live turn appends to the session. Routing those events into the handle is
  // the mounted backend's job (`index.ts:671-672`: "the mounted backend routes
  // announced live events into the active write handle by session id; the loop
  // only owns the handle itself"), so the stored prefix does not grow here.
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  assert_eq(backend.events("stored").length(), stored.length())
  assert_true(
    durable_events(harness.sessions, loop_agent_id("stored")).length() >
    stored.length(),
  )
  // The lifecycle's teardown closes the write path it took.
  harness.ctx.dispose()
  assert_true(backend.closed.contains("stored"))
}

///|
/// Source: `index.ts:859-865` — `resume` with no backend mounted refuses with
/// the TS message rather than creating a fresh session.
test "resume without a mounted backend refuses with the TS message (index.ts:859)" {
  let harness = loop_harness()
  let refused = persistence_refusal(fn() raise {
    harness.agents.resume_agent(
      @agent.ResumeAgentOptions::of(loop_agent_id("unresumable")),
    )
  })
  assert_eq(
    refused, "cannot resume: session persistence is not configured (load a dsh-session-persistence backend)",
  )
  assert_true(harness.sessions.get(loop_agent_id("unresumable")) is None)
}

///|
/// Source: `index.ts:895-916` — a mounted backend that holds the identity is
/// resumed: the stored log becomes the session's seed and the agent runs on it.
test "resumes a stored identity from the mounted backend (index.ts:895)" {
  let backend = FakePersistence::new()
  // A balanced stored turn: `interruptedTurnClosers` leaves it untouched, so
  // the resumed session's log is exactly what was stored.
  let scratch = @session.SessionStore::new()
  let id = loop_agent_id("resumed")
  let seed_session = scratch.create(id~)
  let _ = seed_session.append(@session.TurnStart({ turn: 1, }))
  let _ = seed_session.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  let persisted = seed_session.snapshot_events()
  backend.seed(
    id,
    seed_session.header,
    @session.session_log_offset(0).unwrap(),
    persisted,
  )
  let harness = loop_harness(persistence=backend.backend())
  let handle = harness.agents.resume_agent(@agent.ResumeAgentOptions::of(id))
  assert_eq(handle.agent().id().value, "resumed")
  // The stored prefix is the seed; the restored session closes it with the
  // seed-end marker `Session::from_restore` appends.
  assert_eq(event_types(handle.agent().session()), [
    "turn/start", "turn/end", "session/end-seed",
  ])
  assert_eq(handle.agent().session().snapshot_events().length(), 3)
}

///|
/// Source: `index.ts:481-499` — the config-driven restore falls back to first
/// creation only when the stored identity is genuinely absent.
test "config restore falls back to creation for an absent identity (index.ts:481)" {
  let backend = FakePersistence::new()
  let id = loop_agent_id("absent-in-backend")
  backend.absent.push(id.value)
  let harness = loop_harness(
    config={
      max_parallel_tool_calls: None,
      agents: [
        @agent_loop.ConfiguredAgent::new(
          id="absent",
          session_id=id,
          options=mock_options(),
        ),
      ],
    },
    persistence=backend.backend(),
  )
  // First creation succeeded, and it stored the fresh session on the way.
  assert_true(harness.agents.get(id) is Some(_))
  assert_true(harness.sessions.get(id) is Some(_))
}

///|
/// Source: `index.ts:494-497` — only a genuinely absent stored session falls
/// back to first creation; an ownership conflict stays loud and is reported
/// through the loop's warning sink.
test "config restore reports a non-absence backend failure (index.ts:494)" {
  let backend = FakePersistence::new()
  let id = loop_agent_id("owned-in-backend")
  let scratch = @session.SessionStore::new()
  let stored = scratch.create(id~)
  backend.seed(id, stored.header, @session.session_log_offset(0).unwrap(), [])
  backend.owned.push(id.value)
  let harness = loop_harness(
    config={
      max_parallel_tool_calls: None,
      agents: [
        @agent_loop.ConfiguredAgent::new(
          id="owned",
          session_id=id,
          options=mock_options(),
        ),
      ],
    },
    persistence=backend.backend(),
  )
  // The failure is reported, and no session was created over the conflict.
  assert_true(harness.warnings.length() > 0)
  assert_true(
    harness.warnings[0].contains("is already owned by an active write handle"),
  )
  assert_true(harness.sessions.get(id) is None)
}

///|
/// Source: `index.ts:430` / `:859` and `shutdown-drain.spec.ts:51` (`describe.each`) / `:52`
/// (`it`) and its `loop-first` ordering — every read of the persistence service is a call-site
/// `ctx.get`, so a backend mounted *after* the loop constructed is visible to
/// every later lifecycle.
test "a backend mounted after the loop is visible to later lifecycles (index.ts:430)" {
  let backend = FakePersistence::new()
  let harness = loop_harness()
  let id = loop_agent_id("late-mount")
  // Before the mount there is no backend, which is the `:859` refusal.
  assert_eq(
    persistence_refusal(fn() raise {
      harness.agents.resume_agent(@agent.ResumeAgentOptions::of(id))
    }),
    "cannot resume: session persistence is not configured (load a dsh-session-persistence backend)",
  )
  harness.mount_persistence(backend.backend())
  // The same call now resolves the backend, because the lookup happens at the
  // call site rather than in the constructor.
  let scratch = @session.SessionStore::new()
  let stored = scratch.create(id~)
  let _ = stored.append(@session.TurnStart({ turn: 1, }))
  let _ = stored.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  backend.seed(
    id,
    stored.header,
    @session.session_log_offset(0).unwrap(),
    stored.snapshot_events(),
  )
  let handle = harness.agents.resume_agent(@agent.ResumeAgentOptions::of(id))
  assert_eq(handle.agent().id().value, "late-mount")
  // A plain create takes the write path the same live lookup opened.
  let _ = loop_create(harness, "late-created", options=mock_options())
  assert_true(backend.holds("late-created"))
}

///|
/// Source: `resume.spec.ts:136` — "createAgent uses the caller-supplied
/// sessionId (not `${id}-session`)". The factory path takes the identity it is
/// handed; only the config-driven path mints one.
test "createAgent uses the caller-supplied sessionId (resume.spec.ts:136)" {
  let harness = loop_harness()
  let handle = loop_create_via_factory(harness, "caller-supplied")
  assert_eq(handle.agent().id().value, "caller-supplied")
  assert_eq(handle.agent().session().id().value, "caller-supplied")
  // The generated identity the config path mints does not exist.
  assert_true(
    harness.sessions.get(@session.session_id("main-session-fresh-1")) is None,
  )
}

///|
/// Source: `resume.spec.ts:592` — "agent/created fires 'startup' for createAgent
/// and 'resume' for resume()".
test "agent/created reports startup for a create and resume for a resume (resume.spec.ts:592)" {
  let backend = FakePersistence::new()
  let harness = loop_harness(persistence=backend.backend())
  let sources : Array[@agent.SessionStartSource] = []
  let _ = harness.agents.on_serial(
    fn(_agent, event) {
      match event {
        @agent.Created(source) => sources.push(source)
        @agent.TurnStopping(_, _) => ()
      }
      Ok(())
    },
    harness.ctx,
  )
  let _ = loop_create_via_factory(harness, "start-sess")
  assert_eq(sources, [@agent.Startup])
  // A stored identity for the resume half.
  let id = loop_agent_id("resumed-sess")
  let scratch = @session.SessionStore::new()
  let stored = scratch.create(id~)
  let _ = stored.append(@session.TurnStart({ turn: 1, }))
  let _ = stored.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  backend.seed(
    id,
    stored.header,
    @session.session_log_offset(0).unwrap(),
    stored.snapshot_events(),
  )
  let _ = harness.agents.resume_agent(@agent.ResumeAgentOptions::of(id))
  assert_eq(sources, [@agent.Startup, @agent.Resume])
}

///|
/// Source: `config-session-id.spec.ts:384` — "config-driven create uses a fresh
/// `${id}-session-<uuid>` per run (restart-safe)". The port's token is a
/// counter rather than a uuid (`loop.mbt` header), so the *pattern* differs and
/// is declared; what the case protects is that a second run over the same
/// config mints a different identity rather than colliding with the first.
test "config-driven create mints a fresh session identity per run (config-session-id.spec.ts:384)" {
  let config : @agent_loop.AgentLoopConfig = {
    max_parallel_tool_calls: None,
    agents: [@agent_loop.ConfiguredAgent::new(id="cfg", options=mock_options())],
  }
  let first = loop_harness(config~)
  let first_live = first.sessions.list()
  assert_eq(first_live.length(), 1)
  let first_id = first_live[0].id().value
  assert_true(first_id.contains("cfg-session-"))
  // The config label itself is not an identity the loop publishes.
  assert_true(first.sessions.get(@session.session_id("cfg")) is None)
  let second = loop_harness(config~)
  let second_live = second.sessions.list()
  assert_eq(second_live.length(), 1)
  // A fresh identity per run: a fixed `${id}-session` would collide here.
  assert_true(second_live[0].id().value != first_id)
}

///|
/// Source: `config-session-id.spec.ts:432` — "config-driven resumeSessionId
/// continues a persisted session". The deferred arm runs through `ctx.inject`
/// (`index.ts:444-454`), so the mounted backend is what makes it runnable.
test "config-driven resumeSessionId continues a persisted session (config-session-id.spec.ts:432)" {
  let backend = FakePersistence::new()
  let id = loop_agent_id("cfg-persisted")
  let scratch = @session.SessionStore::new()
  let stored = scratch.create(id~)
  let _ = stored.append(@session.TurnStart({ turn: 1, }))
  let _ = stored.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  backend.seed(
    id,
    stored.header,
    @session.session_log_offset(0).unwrap(),
    stored.snapshot_events(),
  )
  let harness = loop_harness(
    config={
      max_parallel_tool_calls: None,
      agents: [
        @agent_loop.ConfiguredAgent::new(
          id="cfg",
          resume_session_id=id,
          options=mock_options(),
        ),
      ],
    },
    persistence=backend.backend(),
  )
  assert_true(harness.agents.get(id) is Some(_))
  // The resumed session carries the stored prefix, the seed-end marker, and the
  // configured route its setup recorded (`index.ts:373`).
  assert_eq(event_types(loop_session_value(harness, id)), [
    "turn/start", "turn/end", "session/end-seed", "model/selection",
  ])
  assert_eq(
    harness.agents.get(id).unwrap().model().current(),
    Some(@agent.ModelSelection::{
      provider: "mock",
      model: "mock",
      reasoning_effort: None,
    }),
  )
  // The setup suffix is stored exactly once through the write handle, which the
  // seam has no live listener for (`loop.mbt` file header).
  assert_eq(backend.events(id.value).map(fn(event) { event.event_type() }), [
    "turn/start", "turn/end", "session/end-seed", "model/selection",
  ])
}

///|
/// Source: `index.ts:373-382` `applyConfiguredRoute` — a configured route with
/// no effort inherits the effort an earlier selection on the same route
/// carried, so resuming does not silently drop it.
test "a configured resume inherits the effort of the same route's earlier selection (index.ts:373)" {
  let backend = FakePersistence::new()
  let id = loop_agent_id("cfg-effort")
  let scratch = @session.SessionStore::new()
  let stored = scratch.create(id~)
  let _ = stored.append(@session.TurnStart({ turn: 1, }))
  let _ = stored.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  let _ = stored.append(
    @session.Extension(
      "model/selection",
      @agent.model_selection_to_json({
        provider: "mock",
        model: "mock",
        reasoning_effort: Some(@llm.reasoning_effort_id("high")),
      }),
    ),
  )
  backend.seed(
    id,
    stored.header,
    @session.session_log_offset(0).unwrap(),
    stored.snapshot_events(),
  )
  let harness = loop_harness(
    config={
      max_parallel_tool_calls: None,
      agents: [
        @agent_loop.ConfiguredAgent::new(
          id="cfg",
          resume_session_id=id,
          options=mock_options(),
        ),
      ],
    },
    persistence=backend.backend(),
  )
  assert_eq(
    harness.agents.get(id).unwrap().model().current(),
    Some(@agent.ModelSelection::{
      provider: "mock",
      model: "mock",
      reasoning_effort: Some(@llm.reasoning_effort_id("high")),
    }),
  )
}

///|
/// Source: `resume.spec.ts:303` — "stores setup events exactly once after
/// Session creation completes". Setup appends through the live event feed the
/// announcement opened, and the loop stores that suffix once.
test "stores setup events exactly once after Session creation completes (resume.spec.ts:303)" {
  let backend = FakePersistence::new()
  let harness = loop_harness(persistence=backend.backend())
  let session_id = loop_agent_id("setup-event-feed")
  let pending = user_message("setup context")
  let setup_refusal : Ref[String?] = { val: None, }
  let handle = harness.agents.create(@agent.CreateAgentOptions::{
    session_id,
    parent_source: None,
    meta: None,
    inherited_event_count: None,
    seed: None,
    agent_options: Some(mock_options()),
    setup: Some(fn(_ctx, agent) {
      setup_refusal.val = try {
        agent.inbox().append(@session.NextStep, pending)
        None
      } catch {
        error => Some(@llm.error_chain(error))
      }
      Ok(None)
    }),
  })
  assert_eq(setup_refusal.val, None)
  assert_eq(handle.agent().inbox().next_step(), [pending])
  let live = loop_session_value(harness, session_id)
  assert_eq(event_types(live), ["agent/inbox/spliced"])
  assert_eq(
    backend.events(session_id.value).map(fn(event) { event.event_type() }),
    ["agent/inbox/spliced"],
  )
}

///|
/// The live session for one id, or a loud failure.
fn loop_session_value(
  harness : LoopHarness,
  id : @session.SessionId,
) -> @session.Session {
  match harness.sessions.get(id) {
    Some(session) => session
    None => abort("the loop did not leave a live session")
  }
}

///|
/// Source: `config-session-id.spec.ts:75` — "rejects an empty exact id before
/// publishing an agent". The refusal is the zod `min(1)` message (`:368`), which
/// the port states in its own validation because it has no declarative schema.
test "rejects an empty exact session id before publishing (config-session-id.spec.ts:75)" {
  let refused = loop_harness_try(config={
    max_parallel_tool_calls: None,
    agents: [
      @agent_loop.ConfiguredAgent::new(id="main", session_id=loop_agent_id("")),
    ],
  })
  assert_eq(refused, "expected string length >= 1")
}

///|
/// Source: `resume.spec.ts:565` — "createAgent works without meta (no cwd)".
test "createAgent works without meta and leaves cwd unset (resume.spec.ts:565)" {
  let harness = loop_harness()
  let handle = loop_create_via_factory(harness, "no-meta")
  assert_eq(handle.agent().session().header.cwd, None)
}

///|
/// Source: `resume.spec.ts:574` — "resume of a session with no cwd carries an
/// undefined cwd header".
test "resume of a session with no cwd carries no cwd header (resume.spec.ts:574)" {
  let backend = FakePersistence::new()
  let id = loop_agent_id("no-cwd")
  let scratch = @session.SessionStore::new()
  let stored = scratch.create(id~)
  assert_eq(stored.header.cwd, None)
  let _ = stored.append(@session.TurnStart({ turn: 1, }))
  let _ = stored.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  backend.seed(
    id,
    stored.header,
    @session.session_log_offset(0).unwrap(),
    stored.snapshot_events(),
  )
  let harness = loop_harness(persistence=backend.backend())
  let handle = harness.agents.resume_agent(@agent.ResumeAgentOptions::of(id))
  assert_eq(handle.agent().session().header.cwd, None)
}

///|
/// Source: `resume.spec.ts:972` — "resume reloads a persisted session: history +
/// turn numbering continue, no duplicate seqs". The resumed driver reads its
/// turn counter out of the `turnBoundary` cell the stored log folds to
/// (`agent.ts:108`), which is exactly what the loop registers at `index.ts:416`.
test "resume continues turn numbering and sequence numbers (resume.spec.ts:972)" {
  let backend = FakePersistence::new()
  let id = loop_agent_id("continued")
  let scratch = @session.SessionStore::new()
  let stored = scratch.create(id~)
  let _ = stored.append(@session.TurnStart({ turn: 1, }))
  let _ = stored.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  backend.seed(
    id,
    stored.header,
    @session.session_log_offset(0).unwrap(),
    stored.snapshot_events(),
  )
  let harness = loop_harness(persistence=backend.backend())
  let handle = harness.agents.resume_agent(@agent.ResumeAgentOptions::of(id))
  let agent = handle.agent()
  harness.llm.push(text_response("resumed"))
  loop_followup(harness, agent, "carry on")
  // The stored turn was 1, so the live turn is 2 — the counter continued rather
  // than restarting — and every sequence number is strictly increasing.
  let turns : Array[Int] = []
  let seqs : Array[Int] = []
  for event in agent.session().snapshot_events() {
    match event.data {
      @session.TurnStart(data) => turns.push(data.turn)
      _ => ()
    }
    seqs.push(event.seq.value)
  }
  assert_eq(turns, [1, 2])
  let mut increasing = true
  for index = 1; index < seqs.length(); index = index + 1 {
    if seqs[index] <= seqs[index - 1] {
      increasing = false
    }
  }
  assert_true(increasing)
}

///|
/// Source: `config-session-id.spec.ts:235` — "contains a configured fresh-create
/// failure without persistence". A relative cwd fails session preparation
/// (`session/session.mbt:299` validates the header's `cwd`), and the failure is
/// reported rather than raised out of the constructor.
test "contains a configured fresh-create failure without persistence (config-session-id.spec.ts:235)" {
  let harness = loop_harness(config={
    max_parallel_tool_calls: None,
    agents: [
      @agent_loop.ConfiguredAgent::new(
        id="main",
        cwd="relative",
        options=mock_options(),
      ),
    ],
  })
  assert_eq(harness.agents.list().length(), 0)
  assert_eq(harness.sessions.list().length(), 0)
  assert_true(harness.warnings.length() == 1)
  assert_true(harness.warnings[0].contains("config-driven restore"))
  assert_true(harness.warnings[0].contains("absolute path"))
}

///|
/// Source: `config-session-id.spec.ts:479` — "config-driven resume of a missing
/// session is contained: logs a warning, no agent, no crash". The spec mounts
/// the loop *before* the persistence backend, so the deferred `ctx.inject` arm
/// (`index.ts:444-454`) is what runs — the ordering
/// `shutdown-drain.spec.ts:51`'s `describe.each` calls `loop-first`; the case
/// itself is the `it` at `:52`.
test "contains a config-driven resume of a missing session (config-session-id.spec.ts:479)" {
  let backend = FakePersistence::new()
  let missing = loop_agent_id("does-not-exist")
  let harness = loop_harness(config={
    max_parallel_tool_calls: None,
    agents: [
      @agent_loop.ConfiguredAgent::new(
        id="main",
        resume_session_id=missing,
        options=mock_options(),
      ),
    ],
  })
  // Nothing happened at construction: with no backend the fiber never loads,
  // and an un-runnable fiber reports nothing.
  assert_eq(harness.warnings.length(), 0)
  assert_eq(harness.agents.list().length(), 0)
  // Mounting the backend afterwards runs the deferred resume, which fails
  // because the identity is absent — contained as a report, not a crash.
  harness.mount_persistence(backend.backend())
  assert_true(harness.warnings.length() == 1)
  assert_true(
    harness.warnings[0].contains(
      "config-driven resume of \"does-not-exist\" failed",
    ),
  )
  assert_eq(harness.agents.list().length(), 0)
}

///|
/// The creation metadata a seeded fork carries.
fn fork_meta() -> @session.SessionMetaOptions {
  {
    cwd: None,
    parent_session: None,
    created_at: None,
    is_seeded: Some(true),
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
}

///|
/// Source: `fork-source.spec.ts:20` — "stores a prepared open-prefix seed
/// without changing its marker or repair order". The loop hands the backend the
/// parent identity, the cut, and the child's complete constructor log, and
/// marks that log stored so publication appends only its own suffix.
test "stores a shared fork parent source at creation without re-appending its prefix (fork-source.spec.ts:20)" {
  let backend = FakePersistence::new()
  let harness = loop_harness(persistence=backend.backend())
  let parent_id = loop_agent_id("fork-parent")
  let parent = harness.sessions.create(id=parent_id)
  let _ = parent.append(@session.TurnStart({ turn: 1, }))
  let _ = parent.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  let seed = parent.snapshot_events()
  let offset = match @session.session_log_offset(seed.length()) {
    Ok(value) => value
    Err(message) => abort(message)
  }
  let _ = harness.sessions.on_flush(fn(session) {
    backend.order.push("flush:" + session.id().value)
  })
  let handle = harness.agents.create(@agent.CreateAgentOptions::{
    session_id: loop_agent_id("fork-child"),
    parent_source: Some(
      @agent.ParentSource::new(session_id=parent.id(), end_seq=offset),
    ),
    meta: Some(fork_meta()),
    inherited_event_count: Some(offset),
    seed: Some(seed),
    agent_options: Some(mock_options()),
    setup: None,
  })
  let child = handle.agent()
  // The parent's selected prefix is durable before the backend shares it.
  assert_eq(backend.order[0], "flush:\{parent_id.value}")
  assert_eq(backend.order[1], "create")
  assert_eq(backend.fork_sources.length(), 1)
  let source = backend.fork_sources[0]
  assert_eq(source.session_id, parent.id())
  assert_eq(source.end_seq, offset)
  let child_events = child.session().snapshot_events()
  assert_eq(source.events, child_events)
  // The seed prefix is byte-for-byte the parent's history plus the child-owned
  // fork markers the constructor appends.
  assert_eq(admission_prefix_events(source.events, seed.length()), seed)
  // The stored log starts with exactly the supplied history — no duplicate
  // prefix from `appendUnstoredSuffix`.
  let stored = backend.events(handle.agent().id().value)
  assert_eq(
    admission_prefix_events(stored, source.events.length()),
    source.events,
  )
  for index, event in stored {
    assert_eq(event.seq.value, index)
  }
  handle.dispose()
}

///|
/// A cold parent (never live in this store) was read from storage, so its
/// prefix is already durable and no flush applies; the backend still receives
/// the source.
test "does not flush a cold fork parent before creation (fork-source.spec.ts:138)" {
  let backend = FakePersistence::new()
  let harness = loop_harness(persistence=backend.backend())
  let parent_id = loop_agent_id("cold-parent")
  // A cold parent: its prefix was read from storage, so it is not live in this
  // harness's store and the loop has nothing to flush.
  let cold_store = @session.SessionStore::new()
  let cold_parent = cold_store.create(id=parent_id)
  let _ = cold_parent.append(@session.TurnStart({ turn: 1, }))
  let seed = cold_parent.snapshot_events()
  let offset = match @session.session_log_offset(seed.length()) {
    Ok(value) => value
    Err(message) => abort(message)
  }
  let flushes : Array[String] = []
  let _ = harness.sessions.on_flush(fn(session) {
    flushes.push(session.id().value)
  })
  let handle = harness.agents.create(@agent.CreateAgentOptions::{
    session_id: loop_agent_id("cold-child"),
    parent_source: Some(
      @agent.ParentSource::new(session_id=parent_id, end_seq=offset),
    ),
    meta: Some(fork_meta()),
    inherited_event_count: Some(offset),
    seed: Some(seed),
    agent_options: Some(mock_options()),
    setup: None,
  })
  assert_eq(flushes, [])
  assert_eq(backend.fork_sources.length(), 1)
  assert_eq(backend.fork_sources[0].session_id.value, parent_id.value)
  handle.dispose()
}

///|
/// The first `count` events of a list.
fn admission_prefix_events(
  events : Array[@session.SessionEvent],
  count : Int,
) -> Array[@session.SessionEvent] {
  let prefix : Array[@session.SessionEvent] = []
  let mut index = 0
  while index < count && index < events.length() {
    prefix.push(events[index])
    index = index + 1
  }
  prefix
}
