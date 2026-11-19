// Blackbox tests for the agent-owned model selection.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/agent/tests/model-selection.spec.ts` (rc.3),
// named with the line it comes from. Two port substitutions are visible here:
// the projection state is `Json` (parsed through
// `model_selection_state_of`), and the installer takes the agent event family
// plus its owner context instead of reaching the global cordis bus.

///|
/// One selection of a provider, a model, and an optional effort.
/// Source: `model-selection.spec.ts:29` `INITIAL` and the per-case selection
/// literals.
fn selection_of(
  provider : String,
  model : String,
  effort? : @llm.ReasoningEffortId,
) -> @agent.ModelSelection {
  { provider, model, reasoning_effort: effort, }
}

///|
/// Agent options naming one route.
fn agent_options(
  provider : String,
  model : String,
  effort? : @llm.ReasoningEffortId,
) -> @agent.AgentOptions {
  {
    ..@agent.AgentOptions::none(),
    provider: Some(provider),
    model: Some(model),
    reasoning_effort: effort,
  }
}

///|
/// One frozen call configuration with no route extras.
fn call_config(provider : String, model : String) -> @llm.LlmCallConfig {
  {
    provider,
    model,
    reasoning_effort: None,
    temperature: None,
    max_tokens: None,
    stop: None,
  }
}

///|
/// One recorded request header carrying `config`.
/// Source: `model-selection.spec.ts:59-61` — the `header` fixture.
fn record_route(
  session : @session.Session,
  config : @llm.LlmCallConfig,
  defaults? : @llm.LlmCallConfigAdapterDefaults,
) -> Unit {
  append_event(
    session,
    @session.RequestHeader({
      header: { config, adapter_defaults: defaults, tools: None, },
      reason: @session.Initial,
      starts_series: false,
    }),
  )
}

///|
/// Everything one AgentModel case drives.
struct SelectionHarness {
  ctx : @cordis.Context[TestService]
  projections : @session_projection.SessionProjectionRegistry[TestService]
  handle : @session_projection.ProjectionHandle
  session : @session.Session
  model : @agent.Model
}

///|
/// Mount the `modelSelection` projection and one AgentModel over a fresh
/// session. Source: `model-selection.spec.ts:34-45` `harness`.
fn selection_harness(options? : @agent.AgentOptions) -> SelectionHarness raise {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let store = @session.SessionStore::new()
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, store,
  )
  let handle = projections.register(
    @agent.model_selection_projection_definition(),
  )
  let session = store.create(id=@session.session_id("model-selection"))
  let read_state = fn() {
    handle.state_of(session) catch {
      _ => @agent.model_selection_initial_state()
    }
  }
  let model = @agent.agent_model(
    read_state,
    session,
    options.unwrap_or(@agent.AgentOptions::none()),
  )
  { ctx, projections, handle, session, model, }
}

///|
/// One session's current model-selection cell.
fn selection_state(harness : SelectionHarness) -> Json raise {
  harness.handle.state_of(harness.session)
}

///|
/// The current owner-context, kept accessible for `ctx.dispose()`.
/// (The struct field is public; this alias just keeps call sites short.)

///|
/// Source: `model-selection.spec.ts:76` — "uses initial options only until a
/// selection or request is recorded and returns detached values".
test "uses initial options only until a selection or request is recorded (model-selection.spec.ts:76)" {
  let h = selection_harness(options=@agent.AgentOptions::none())
  assert_eq(h.model.current(), None)
  assert_eq(
    @agent.model_selection_wire_view(selection_state(h)),
    Json::object({ "lastUsed": Json::null(), "next": Json::null() }),
  )
  h.model.select(selection_of("alpha", "a0"))
  assert_eq(h.session.snapshot_events().map(fn(event) { event.event_type() }), [
    "model/selection",
  ])
  let selected = selection_of(
    "beta",
    "b1",
    effort=@llm.reasoning_effort_id("high"),
  )
  h.model.select(selected)
  assert_eq(
    h.model.current(),
    Some(selection_of("beta", "b1", effort=@llm.reasoning_effort_id("high"))),
  )
  h.model.select(selected)
  assert_eq(h.session.snapshot_events().length(), 2)
  h.ctx.dispose()
}

///|
/// Source: `model-selection.spec.ts:43-44` — the option fallback: provider and
/// model are both required before the fallback names a selection.
test "falls back to AgentOptions only when both provider and model are set (model-selection.spec.ts:43)" {
  let h = selection_harness(options=@agent.AgentOptions::none())
  assert_eq(h.model.current(), None)
  let h2 = selection_harness(options={
    ..@agent.AgentOptions::none(),
    provider: Some("alpha"),
    model: Some("a0"),
  })
  assert_eq(h2.model.current(), Some(selection_of("alpha", "a0")))
  h.ctx.dispose()
  h2.ctx.dispose()
}

///|
/// Source: `model-selection.spec.ts:98` — "retires only a matching pending
/// selection and reconstructs it from the log".
test "retires only a matching pending selection and reconstructs it from the log (model-selection.spec.ts:98)" {
  let h = selection_harness(options=agent_options("alpha", "a0"))
  record_route(h.session, call_config("alpha", "a0"))
  let selected = selection_of(
    "beta",
    "b1",
    effort=@llm.reasoning_effort_id("high"),
  )
  h.model.select(selected)
  for
    config in [
      { ..selected, provider: "other", },
      { ..selected, model: "other", },
      { ..selected, reasoning_effort: Some(@llm.reasoning_effort_id("low")), },
    ] {
    record_route(h.session, {
      provider: config.provider,
      model: config.model,
      reasoning_effort: config.reasoning_effort,
      temperature: None,
      max_tokens: None,
      stop: None,
    })
    assert_eq(
      @agent.model_selection_state_of(selection_state(h)).pending,
      Some(selected),
    )
  }
  // A restored session folds the same pending selection.
  let restored = @session.Session::create(
    @session.session_id("restored"),
    seed=h.session.snapshot_events(),
  ) catch {
    _ => abort("could not restore the session")
  }
  let restored_handle = h.projections.register(
    @agent.model_selection_projection_definition(),
  )
  let restored_model = @agent.agent_model(
    fn() {
      restored_handle.state_of(restored) catch {
        _ => @agent.model_selection_initial_state()
      }
    },
    restored,
    @agent.AgentOptions::none(),
  )
  assert_eq(restored_model.current(), Some(selected))
  record_route(h.session, {
    provider: "beta",
    model: "b1",
    reasoning_effort: Some(@llm.reasoning_effort_id("high")),
    temperature: None,
    max_tokens: None,
    stop: None,
  })
  assert_eq(@agent.model_selection_state_of(selection_state(h)), {
    last_used: Some(selected),
    pending: None,
  })
  assert_eq(h.model.current(), Some(selected))
  let state = selection_state(h)
  record_route(h.session, {
    provider: "beta",
    model: "b1",
    reasoning_effort: Some(@llm.reasoning_effort_id("high")),
    temperature: None,
    max_tokens: None,
    stop: None,
  })
  assert_true(@session_projection.json_identity(state, selection_state(h)))
  h.ctx.dispose()
}

///|
/// Source: `model-selection.spec.ts:133` — "leaves adapter-defaulted reasoning
/// unselected while retaining explicit effort".
test "leaves adapter-defaulted reasoning unselected while retaining explicit effort (model-selection.spec.ts:133)" {
  let h = selection_harness(options=agent_options("alpha", "a0"))
  let selected = selection_of("beta", "b1")
  h.model.select(selected)
  record_route(
    h.session,
    {
      provider: "beta",
      model: "b1",
      reasoning_effort: Some(@llm.reasoning_effort_id("high")),
      temperature: None,
      max_tokens: None,
      stop: None,
    },
    defaults={ reasoning_effort: true, max_tokens: false, },
  )
  assert_eq(@agent.model_selection_state_of(selection_state(h)), {
    last_used: Some(selected),
    pending: None,
  })
  assert_eq(h.model.current(), Some(selected))
  assert_eq(
    @agent.model_selection_wire_view(selection_state(h)),
    Json::object({
      "lastUsed": @agent.model_selection_to_json(selected),
      "next": @agent.model_selection_to_json(selected),
    }),
  )
  record_route(h.session, {
    provider: "beta",
    model: "b1",
    reasoning_effort: Some(@llm.reasoning_effort_id("low")),
    temperature: None,
    max_tokens: None,
    stop: None,
  })
  assert_eq(
    h.model.current(),
    Some(selection_of("beta", "b1", effort=@llm.reasoning_effort_id("low"))),
  )
  h.ctx.dispose()
}

///|
/// Source: `model-selection.spec.ts:152` — "reuses fold state for duplicate
/// recorded selections and unrelated events".
test "reuses fold state for duplicate recorded selections and unrelated events (model-selection.spec.ts:152)" {
  let h = selection_harness(options=agent_options("alpha", "a0"))
  let selected = selection_of("beta", "b1")
  h.model.select(selected)
  let state = selection_state(h)
  append_event(
    h.session,
    @session.Extension(
      "model/selection",
      @agent.model_selection_to_json(selected),
    ),
  )
  let _ = h.session.append(
    @session.UserMessage(user_message("continue")),
    surface_op=@session.Append,
  ) catch {
    error => abort("append rejected: " + error.message())
  }
  assert_true(@session_projection.json_identity(state, selection_state(h)))
  h.ctx.dispose()
}

///|
/// Source: `model-selection.spec.ts:163` — "replaces the complete selection and
/// clears an omitted explicit effort". `8151a0271d`: an explicit selection
/// equal to the deployment default is still persisted.
test "replaces the complete selection and clears an omitted explicit effort (model-selection.spec.ts:163)" {
  let h = selection_harness(options=agent_options("alpha", "a0"))
  h.model.select(
    selection_of("alpha", "a0", effort=@llm.reasoning_effort_id("high")),
  )
  h.model.select(selection_of("alpha", "a0"))
  assert_eq(h.model.current(), Some(selection_of("alpha", "a0")))
  assert_eq(h.session.snapshot_events().length(), 2)
  h.model.select(selection_of("alpha", "a0"))
  assert_eq(h.session.snapshot_events().length(), 2)
  h.ctx.dispose()
}

///|
/// Source: `model-selection.spec.ts:181` — an options-only fallback is always
/// recorded, even when it names the deployment default.
test "records an explicit selection equal to the deployment default (model-selection.spec.ts:181)" {
  let h = selection_harness(options=agent_options("alpha", "a0"))
  h.model.select(selection_of("alpha", "a0"))
  assert_eq(h.session.snapshot_events().length(), 1)
  assert_eq(h.model.current(), Some(selection_of("alpha", "a0")))
  h.ctx.dispose()
}

// ---------------------------------------------------------------------------
// installModelSelection
// ---------------------------------------------------------------------------

///|
/// Dispatch one `agent/pre-step` waterfall.
/// Source: `model-selection.spec.ts:63-74` `preStep`, whose `messages` become
/// the decision and whose `offered` become the payload.
fn pre_step(
  registry : @agent.AgentRegistry[TestService],
  agent : @agent.Agent[TestService],
  messages : Array[@llm.Message],
  offered : Array[@llm.Message],
  step : Int,
  signal : @agent.CancelSignal,
  selection : @agent.ModelSelection,
) -> @agent.PreStepDecision {
  match
    @agent.agent_events(registry, agent).waterfall_pre_step(
      @agent.PreStepPayload::{
        turn: 1,
        step,
        messages: offered,
        signal,
        model_selection: selection,
      },
      fn() {
        @agent.Enter(@agent.EnterStep::{
          messages,
          starts_request_series: true,
        })
      },
    ) {
    Ok(decision) => decision
    Err(message) => abort("pre-step dispatch rejected: " + message)
  }
}

///|
/// The messages one decision admitted.
fn entered_messages(decision : @agent.PreStepDecision) -> Array[@llm.Message] {
  match decision {
    @agent.Enter(enter) => enter.messages
    @agent.Reject => abort("the step was rejected")
  }
}

///|
/// One `agent/pre-step` dispatch whose decision is a rejection.
/// Source: `model-selection.spec.ts:164-168`.
fn rejected_step(
  registry : @agent.AgentRegistry[TestService],
  agent : @agent.Agent[TestService],
  signal : @agent.CancelSignal,
) -> @agent.PreStepDecision {
  match
    @agent.agent_events(registry, agent).waterfall_pre_step(
      @agent.PreStepPayload::{
        turn: 1,
        step: 1,
        messages: [],
        signal,
        model_selection: selection_of("alpha", "a1"),
      },
      fn() { @agent.Reject },
    ) {
    Ok(decision) => decision
    Err(message) => abort("pre-step dispatch rejected: " + message)
  }
}

///|
/// The text of one text-only message, or `None` when it is not that shape.
fn message_text(message : @llm.Message) -> String? {
  match message.content.get(0) {
    Some(@llm.Text(block)) => Some(block.text)
    _ => None
  }
}

///|
/// Assert one model-switch notice names the route it came from and the route it
/// announces. Source: `model-selection.spec.ts:29-37` `expectedNotice`.
///
/// The port asserts its structural `MessageSource` stand-in
/// (`Named("model-selection", Notice(summary))`) — see
/// `model_selection.mbt` `model_switch_notice`.
fn assert_notice(
  message : @llm.Message,
  from : String,
  to : String,
) -> Unit raise {
  assert_eq(
    message_text(message),
    Some(
      "[model changed: assistant turns above this point were generated by " +
      from +
      "; the session continues with " +
      to +
      "]",
    ),
  )
  match message.source {
    @llm.Named(plugin, @llm.Notice(summary)) => {
      assert_eq(plugin, "model-selection")
      assert_eq(summary, from + " → " + to)
    }
    _ => abort("the notice is not a plugin notice")
  }
}

///|
/// A registry plus one live agent, with the installer bound to the context.
/// Source: `model-selection.spec.ts:34-45` `harness` plus `:183`
/// `installModelSelection`.
fn notice_harness() -> (
  @cordis.Context[TestService],
  @agent.AgentRegistry[TestService],
  @agent.Agent[TestService],
  () -> Bool,
) {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let registry = @agent.AgentRegistry::new(ctx)
  let agent = stub_agent(ctx, "model-selection")
  let dispose = @agent.install_model_selection(registry, ctx)
  (ctx, registry, agent, dispose)
}

///|
/// Source: `model-selection.spec.ts:183` — "announces the fixed step route,
/// preserves request-series declarations, and repeats before a header commits".
test "announces the fixed step route and repeats before a header commits (model-selection.spec.ts:183)" {
  let (ctx, registry, agent, dispose) = notice_harness()
  record_route(agent.session(), call_config("alpha", "a0"))
  let input = user_message("continue")
  let signal = @agent.CancelSignal::new()
  let selected = selection_of("beta", "b1")
  for _ in 0..<2 {
    let messages = entered_messages(
      pre_step(registry, agent, [input], [input], 1, signal, selected),
    )
    assert_eq(messages.length(), 2)
    assert_notice(messages[1], "alpha/a0", "beta/b1")
  }
  record_route(agent.session(), call_config("beta", "b1"))
  let same = entered_messages(
    pre_step(registry, agent, [input], [input], 1, signal, selected),
  )
  assert_eq(same, [input])
  let next = selection_of("beta", "b2")
  let switched = entered_messages(
    pre_step(registry, agent, [input], [input], 1, signal, next),
  )
  assert_eq(switched.length(), 2)
  assert_notice(switched[1], "b1", "b2")
  let _ = dispose()
  ctx.dispose()
}

///|
/// Source: `model-selection.spec.ts:205` — "does not announce initial,
/// same-route, effort-only, rejected, aborted, or disposed steps".
test "does not announce initial, same-route, effort-only, rejected, aborted, or disposed steps (model-selection.spec.ts:205)" {
  let (ctx, registry, agent, dispose) = notice_harness()
  let input = user_message("continue")
  let signal = @agent.CancelSignal::new()
  assert_eq(
    entered_messages(
      pre_step(
        registry,
        agent,
        [input],
        [input],
        1,
        signal,
        selection_of("alpha", "a0"),
      ),
    ),
    [input],
  )
  record_route(agent.session(), call_config("alpha", "a0"))
  assert_eq(
    entered_messages(
      pre_step(
        registry,
        agent,
        [input],
        [input],
        1,
        signal,
        selection_of("alpha", "a0"),
      ),
    ),
    [input],
  )
  assert_eq(
    entered_messages(
      pre_step(
        registry,
        agent,
        [input],
        [input],
        1,
        signal,
        selection_of("alpha", "a0", effort=@llm.reasoning_effort_id("high")),
      ),
    ),
    [input],
  )
  assert_eq(rejected_step(registry, agent, signal), @agent.Reject)
  let aborted = @agent.CancelSignal::new()
  aborted.abort()
  assert_eq(
    entered_messages(
      pre_step(
        registry,
        agent,
        [input],
        [input],
        1,
        aborted,
        selection_of("alpha", "a1"),
      ),
    ),
    [input],
  )
  let _ = dispose()
  assert_eq(
    entered_messages(
      pre_step(
        registry,
        agent,
        [input],
        [input],
        1,
        signal,
        selection_of("alpha", "a1"),
      ),
    ),
    [input],
  )
  ctx.dispose()
}

///|
/// Source: `model-selection.spec.ts:232` — "preserves empty no-call decisions
/// and announces an empty tool continuation".
test "preserves empty no-call decisions and announces an empty tool continuation (model-selection.spec.ts:232)" {
  let (ctx, registry, agent, dispose) = notice_harness()
  record_route(agent.session(), call_config("alpha", "a0"))
  let input = user_message("continue")
  let signal = @agent.CancelSignal::new()
  let selected = selection_of("alpha", "a1")
  // An empty first step is the loop's own opening move: nothing to announce.
  assert_eq(
    entered_messages(
      pre_step(registry, agent, [], [input], 1, signal, selected),
    ).length(),
    0,
  )
  // An emptied offered continuation still carries the offered batch.
  assert_eq(
    entered_messages(
      pre_step(registry, agent, [], [input], 2, signal, selected),
    ).length(),
    0,
  )
  // An empty tool continuation is a real request, so the change is announced.
  let announced = entered_messages(
    pre_step(registry, agent, [], [], 2, signal, selected),
  )
  assert_eq(announced.length(), 1)
  assert_notice(announced[0], "a0", "a1")
  let _ = dispose()
  ctx.dispose()
}
