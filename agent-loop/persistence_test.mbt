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
    create=fn(header, inherited_event_count) raise {
      let id = header.id
      if self.log.contains(id.value) {
        raise @agent_loop.SessionPersistenceError::SessionAlreadyExistsError(id)
      }
      self.seed(id, header, inherited_event_count, [])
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
/// Source: `errors.ts:12-20` — the absent-session refusal's message is the TS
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
