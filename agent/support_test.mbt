// Shared builders for the agent blackbox suites.
//
// The port's stand-in for `ctx.agents` is `registry_of(ctx)`: TS reaches the
// service through Cordis's tracker, which rebinds the instance's `ctx` to
// whichever context performed the read. The ported service is a plain record, so
// the handle is registered into the host value type and read back through
// `from_context`, exactly as the system-prompt suite does for its own service
// (`system-prompt/support_test.mbt:9-14`).

///|
/// The host's service value type for these tests: the two service handles a
/// context may carry, either of which may be absent.
///
/// One MoonBit context holds a single value type (`cordis/service.mbt:8-13`),
/// so a host that needs two services carries them in one value rather than
/// relying on an `any`-typed reflect store.
struct TestService {
  agents : @agent.AgentRegistry[TestService]?
  prompt : @system_prompt.SystemPrompt[TestService]?
}

///|
/// Unwrap the `agents` registration, or report that this context holds none.
fn unwrap_agents(service : TestService) -> @agent.AgentRegistry[TestService]? {
  service.agents
}

///|
/// Unwrap the `systemPrompt` registration.
fn unwrap_prompt(
  service : TestService,
) -> @system_prompt.SystemPrompt[TestService]? {
  service.prompt
}

///|
/// Mount an agent registry on a fresh context and register it as that context's
/// `agents` service.
/// Source: `agent.spec.ts:69-70` — `await ctx.plugin(AgentRegistry)`.
fn mount() -> (@cordis.Context[TestService], @agent.AgentRegistry[TestService]) {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let registry = @agent.AgentRegistry::new(ctx)
  let _ = registry.provide(fn(_) { { agents: Some(registry), prompt: None, } })
  (ctx, registry)
}

///|
/// Mount a prompt registry beside an agent registry on one context.
/// Source: `model-selection.spec.ts:41-42` — `await ctx.plugin(SystemPrompt)`.
fn mount_with_prompt() -> (
  @cordis.Context[TestService],
  @agent.AgentRegistry[TestService],
  @system_prompt.SystemPrompt[TestService],
) {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let registry = @agent.AgentRegistry::new(ctx)
  let prompt = match @system_prompt.SystemPrompt::new(ctx) {
    Ok(prompt) => prompt
    Err(message) => abort("prompt registry rejected: " + message)
  }
  let _ = registry.provide(fn(_) {
    { agents: Some(registry), prompt: Some(prompt), }
  })
  let _ = prompt.register(fn(_) { { agents: None, prompt: Some(prompt), } })
  (ctx, registry, prompt)
}

///|
/// The registry as seen from `ctx` — the port of `ctx.agents`.
fn registry_of(
  ctx : @cordis.Context[TestService],
) -> @agent.AgentRegistry[TestService] {
  match @agent.AgentRegistry::from_context(ctx, unwrap_agents) {
    Some(registry) => registry
    None => abort("this context does not resolve an agents service")
  }
}

///|
/// One live session under a fresh test id.
/// Source: `agent.spec.ts:18` — `Session.create(id)`.
fn stub_session(id : String) -> @session.Session {
  @session.Session::create(@session.session_id(id)) catch {
    _ => abort("could not create a session for " + id)
  }
}

///|
/// A live agent with the supplied identity and no driver.
/// Source: `agent.spec.ts:16-39` `stubAgent` — the structural object literal
/// whose `session`, `ctx`, `inbox`, and driver this composition spells out.
fn stub_agent(
  ctx : @cordis.Context[TestService],
  id : String,
) -> @agent.Agent[TestService] {
  let session_id = @session.session_id(id)
  let session = stub_session(id)
  @agent.Agent::new(id=session_id, session~, ctx~)
}

///|
/// A live agent whose session carries a different identity than the agent.
/// Source: `agent.spec.ts:90` — the mismatch `enter` must reject.
fn mismatched_agent(
  ctx : @cordis.Context[TestService],
) -> @agent.Agent[TestService] {
  @agent.Agent::new(
    id=@session.session_id("agent-id"),
    session=stub_session("session-id"),
    ctx~,
  )
}

///|
/// One arbitrary route a pre-step payload carries when the test does not care
/// which model is selected.
fn test_model_selection() -> @agent.ModelSelection {
  { provider: "test", model: "test", reasoning_effort: None, }
}

///|
/// One identified user message carrying `text`.
/// Source: `consumed-work.spec.ts:8-10` `message(text)`.
fn user_message(text : String) -> @llm.Message {
  @llm.create_user_message(
    id=@llm.message_id("msg-" + text),
    content=[@llm.Text(@llm.TextBlock::{ text, })],
    source=@llm.MessageSource::User,
  )
}

///|
/// Whether the registry holds this exact agent under its id — the port's
/// `ctx.agents.get(id) === agent`.
/// Source: `agent.spec.ts:77`.
fn holds(
  registry : @agent.AgentRegistry[TestService],
  agent : @agent.Agent[TestService],
) -> Bool {
  match registry.get(agent.id()) {
    Some(live) => live.identity() == agent.identity()
    None => false
  }
}

///|
/// The rejection message of one registry operation, or `"accepted"` when it did
/// not reject.
fn rejection(run : () -> Unit raise @agent.AgentRegistryError) -> String {
  try {
    run()
    "accepted"
  } catch {
    error => error.message()
  }
}

///|
/// The rejection message of one initiator-scope operation, or `"accepted"` when
/// it did not reject.
///
/// The parameter is `raise`-untyped because a boundary re-raises whatever its
/// operation raised (TS's `withInitiator` does the same); the two failures the
/// scope itself produces are named so a test reads the message the TS assertion
/// reads.
fn scope_rejection(run : () -> Unit raise) -> String {
  try {
    run()
    "accepted"
  } catch {
    error =>
      // The two messages are read off the registry's own rendering, not
      // restated here, so the assertion and the diagnostic cannot drift.
      match error {
        @agent.AgentRegistryError::InitiatorScopeDisposed =>
          @agent.AgentRegistryError::InitiatorScopeDisposed.message()
        @agent.AgentRegistryError::NoInitiatingAgent =>
          @agent.AgentRegistryError::NoInitiatingAgent.message()
        _ => "unexpected error"
      }
  }
}

///|
/// Register one agent and report whether it was accepted.
fn try_register(
  registry : @agent.AgentRegistry[TestService],
  agent : @agent.Agent[TestService],
) -> String {
  rejection(fn() raise @agent.AgentRegistryError {
    let _ = registry.register_agent(agent)
  })
}

///|
/// Register one agent, aborting if the registry rejected it.
fn register(
  registry : @agent.AgentRegistry[TestService],
  agent : @agent.Agent[TestService],
) -> () -> Unit {
  registry.register_agent(agent) catch {
    error => abort("registration rejected: " + error.message())
  }
}

///|
/// Wrap one agent as an owned handle whose disposer does nothing.
/// Source: `agent.spec.ts:293` — `{ agent, dispose: () => Promise.resolve() }`.
fn handle_of(
  agent : @agent.Agent[TestService],
) -> @agent.AgentHandle[TestService] {
  @agent.AgentHandle::new(agent~, dispose=fn() { () })
}

///|
/// A factory that records the owner context and the request it was handed, then
/// mints a handle for the requested identity.
/// Source: `agent.spec.ts:285-301` `stubFactory`, with each recorded field
/// spelled out so a test can assert on it.
fn recording_factory(
  ctx : @cordis.Context[TestService],
  seen : Ref[Array[String]],
) -> @agent.AgentFactory[TestService] {
  @agent.AgentFactory::new(
    create_agent=fn(owner, options) {
      seen.val.push(
        "owner:" + (owner.get(@agent.agent_service) is Some(_)).to_string(),
      )
      seen.val.push("create:" + options.session_id.value)
      match options.parent_agent {
        Some(parent) => seen.val.push("parent:" + parent.id().value)
        None => ()
      }
      Ok(handle_of(stub_agent(ctx, options.session_id.value)))
    },
    resume_agent=fn(owner, options) {
      seen.val.push(
        "owner:" + (owner.get(@agent.agent_service) is Some(_)).to_string(),
      )
      seen.val.push("resume:" + options.resume_session_id.value)
      match options.parent_agent {
        Some(parent) => seen.val.push("parent:" + parent.id().value)
        None => ()
      }
      Ok(handle_of(stub_agent(ctx, options.resume_session_id.value)))
    },
  )
}

// ---------------------------------------------------------------------------
// Session-log builders for the consumed-work suite, ported from
// `consumed-work.spec.ts:12-36`.
// ---------------------------------------------------------------------------

///|
/// Append one event to a session log, aborting if the log rejected it.
fn append_event(
  session : @session.Session,
  data : @session.SessionEventData,
) -> Unit {
  try {
    let _ = session.append(data)
  } catch {
    error => abort("append rejected: " + error.message())
  }
}

///|
/// Log an accepted message the way `Inbox.append()` does.
/// Source: `consumed-work.spec.ts:13-15` `accept`.
fn accept(session : @session.Session, text : String) -> Unit {
  append_event(
    session,
    @session.AgentInboxSpliced({
      target: @session.NextTurn,
      start: 0,
      removed_count: None,
      inserted: [user_message(text)],
      canceled: false,
    }),
  )
}

///|
/// Log the step-boundary read of one pending message, as `Inbox.claim()` does.
/// Source: `consumed-work.spec.ts:18-20` `claim`.
fn claim(session : @session.Session) -> Unit {
  append_event(
    session,
    @session.AgentInboxSpliced({
      target: @session.NextTurn,
      start: 0,
      removed_count: Some(1),
      inserted: [],
      canceled: false,
    }),
  )
}

///|
/// Log a cancellation of one pending message, as `Inbox.clear()` does.
/// Source: `consumed-work.spec.ts:23-27` `cancelPending`.
fn cancel_pending(session : @session.Session) -> Unit {
  append_event(
    session,
    @session.AgentInboxSpliced({
      target: @session.NextTurn,
      start: 0,
      removed_count: Some(1),
      inserted: [],
      canceled: true,
    }),
  )
}

///|
/// Log the replacement of one pending message, as `Inbox.replace()` does.
/// Source: `consumed-work.spec.ts:139-147` — the canceled splice that inserts a
/// rewritten message.
fn replace_pending(session : @session.Session, text : String) -> Unit {
  append_event(
    session,
    @session.AgentInboxSpliced({
      target: @session.NextTurn,
      start: 0,
      removed_count: Some(1),
      inserted: [user_message(text)],
      canceled: true,
    }),
  )
}

///|
/// Run one whole turn that reached a model step.
/// Source: `consumed-work.spec.ts:29-36` `steppedTurn`.
fn stepped_turn(
  session : @session.Session,
  turn : Int,
  reason : @session.TurnEndReason,
) -> Unit {
  append_event(session, @session.TurnStart({ turn, }))
  claim(session)
  append_event(session, @session.StepStart({ turn, step: 1, }))
  append_event(session, @session.StepEnd({ turn, step: 1, }))
  append_event(session, @session.TurnEnd({ turn, reason, }))
}

///|
/// One adapter failure with the two fields every failure carries.
/// Source: `consumed-work.spec.ts:62` — `{ message: 'ENOSPC', code: 'UNKNOWN' }`.
fn llm_failure(message : String, code : String) -> @llm.LlmFailure {
  {
    message,
    code,
    status: None,
    provider_retry_after_ms: None,
    request_id: None,
    offload_images: None,
  }
}

///|
/// One turn that claimed input and then errored before any step.
/// Source: `consumed-work.spec.ts:60-63`.
fn errored_turn(session : @session.Session, turn : Int) -> Unit {
  append_event(session, @session.TurnStart({ turn, }))
  claim(session)
  append_event(
    session,
    @session.TurnEnd({
      turn,
      reason: @session.Error(llm_failure("ENOSPC", "UNKNOWN")),
    }),
  )
}

///|
/// One turn that claimed input and was then stopped before any step.
/// Source: `consumed-work.spec.ts:70-72`.
fn aborted_turn(
  session : @session.Session,
  turn : Int,
  cause : @session.AgentCancelCause,
) -> Unit {
  append_event(session, @session.TurnStart({ turn, }))
  claim(session)
  append_event(
    session,
    @session.TurnEnd({
      turn,
      reason: @session.Aborted(@session.TurnEndCancelCause::Cause(cause)),
    }),
  )
}

///|
/// One turn that opened, took nothing, and closed with `reason`.
/// Source: `consumed-work.spec.ts:79-85`.
fn empty_turn(
  session : @session.Session,
  turn : Int,
  reason : @session.TurnEndReason,
) -> Unit {
  append_event(session, @session.TurnStart({ turn, }))
  append_event(session, @session.TurnEnd({ turn, reason, }))
}

///|
/// Fold one session's committed log.
/// Source: `consumed-work.spec.ts:43` — `foldConsumedWork(session.snapshotEvents())`.
fn fold(session : @session.Session) -> @agent.ConsumedWork {
  @agent.fold_consumed_work(session.snapshot_events())
}

///|
/// The turn number one accounting turn closed over, or `None` when the fold
/// named no turn. Source: `consumed-work.spec.ts:51` — `result.end?.data.turn`.
fn ended_turn(work : @agent.ConsumedWork) -> Int? {
  match work.end {
    Some(event) =>
      match event.data {
        @session.TurnEnd(data) => Some(data.turn)
        _ => None
      }
    None => None
  }
}

///|
/// Record every lifecycle edge this registry announces.
/// Source: `agent.spec.ts:71-73` — the two `ctx.on(...)` registrations.
fn watch_lifecycle(
  registry : @agent.AgentRegistry[TestService],
  ctx : @cordis.Context[TestService],
  log : Array[String],
) -> Unit {
  let _ = registry.on_serial(
    fn(agent, event) {
      match event {
        @agent.Created(_) => log.push("created:" + agent.id().value)
        @agent.TurnStopping(_, _) => ()
      }
      Ok(())
    },
    ctx,
  )
  let _ = registry.on_notification(
    fn(agent, notification) {
      match notification {
        @agent.Disposed => log.push("disposed:" + agent.id().value)
        _ => ()
      }
      Ok(())
    },
    ctx,
  )
}

///|
/// The first or last `turn/end` event of one folded log — the port of the
/// spec's `find(event => event.type === 'turn/end')` and its `findLast`
/// counterpart. Source: `consumed-work.spec.ts:134` and `:156`.
fn turn_end_of(
  events : Array[@session.SessionEvent],
  last? : Bool = false,
) -> @session.SessionEvent? {
  let mut found : @session.SessionEvent? = None
  for event in events {
    if event.data is @session.TurnEnd(_) {
      match found {
        None => found = Some(event)
        Some(_) => if last { found = Some(event) }
      }
    }
  }
  found
}
