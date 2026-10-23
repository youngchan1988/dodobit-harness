// Blackbox tests for `install_model_selection`.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/agent/tests/model-selection.spec.ts`, named
// with the line it comes from. The port's installer takes the two service
// handles explicitly (see `agent/model_selection.mbt`) rather than reaching them
// off one context, so `mount_with_prompt` stands in for
// `await ctx.plugin(SystemPrompt)`.

///|
/// One selection of a provider, a model, and an optional effort.
/// Source: `model-selection.spec.ts:89-93`.
fn selection_of(
  provider : String,
  model : String,
  effort? : @llm.ReasoningEffortId,
) -> @agent.ModelSelection {
  { provider, model, reasoning_effort: effort, }
}

///|
/// One frozen call configuration with no route extras.
/// Source: `model-selection.spec.ts:81` — `{ provider, model, temperature }`.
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
/// This configuration with a temperature.
fn config_with_temperature(
  config : @llm.LlmCallConfig,
  temperature : Double,
) -> @llm.LlmCallConfig {
  { ..config, temperature: Some(temperature), }
}

///|
/// This configuration with a reasoning effort.
fn config_with_effort(
  config : @llm.LlmCallConfig,
  effort : @llm.ReasoningEffortId,
) -> @llm.LlmCallConfig {
  { ..config, reasoning_effort: Some(effort), }
}

///|
/// One recorded request header event carrying `config`.
/// Source: `model-selection.spec.ts:47` — `agent.session.append('request/header',
/// { header: { config: previous }, reason: 'initial' })`.
fn record_route(
  session : @session.Session,
  config : @llm.LlmCallConfig,
) -> Unit {
  append_event(
    session,
    @session.RequestHeader({
      header: { config, adapter_defaults: None, tools: None, },
      reason: @session.Initial,
      starts_series: false,
    }),
  )
}

///|
/// Run one prompt assembly and report its variables.
/// Source: `model-selection.spec.ts:48` — `await ctx.systemPrompt.assemble()`.
fn assembly_variables(
  prompt : @system_prompt.SystemPrompt[TestService],
) -> Map[String, String?] {
  match prompt.assemble() {
    Ok(assembly) => assembly.variables
    Err(message) => abort("assembly rejected: " + message)
  }
}

///|
/// Dispatch one `agent/request` waterfall and unwrap its result.
/// Source: `model-selection.spec.ts:85-87`.
fn request_config(
  registry : @agent.AgentRegistry[TestService],
  agent : @agent.Agent[TestService],
  turn : Int,
  step : Int,
  signal : @agent.CancelSignal,
  default_config : @llm.LlmCallConfig,
) -> @llm.LlmCallConfig {
  match
    @agent.agent_events(registry, agent).waterfall_request(
      @agent.RequestPayload::{ turn, step, signal, },
      fn() { default_config },
    ) {
    Ok(config) => config
    Err(message) => abort("request dispatch rejected: " + message)
  }
}

///|
/// Dispatch one `agent/pre-step` waterfall.
/// Source: `model-selection.spec.ts:52-72` `preStep`, whose `messages` become the
/// decision and whose `offered` become the payload.
fn pre_step(
  registry : @agent.AgentRegistry[TestService],
  agent : @agent.Agent[TestService],
  messages : Array[@llm.Message],
  offered : Array[@llm.Message],
  step : Int,
  signal : @agent.CancelSignal,
) -> @agent.PreStepDecision {
  match
    @agent.agent_events(registry, agent).waterfall_pre_step(
      @agent.PreStepPayload::{ turn: 1, step, messages: offered, signal, },
      fn() {
        @agent.Enter(@agent.EnterStep::{
          messages,
          starts_request_series: false,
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
      @agent.PreStepPayload::{ turn: 1, step: 1, messages: [], signal, },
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
/// 0.2.1-rc.2's spec expects the dedicated `model-selection` source kind; the
/// port asserts the structural stand-in its closed `MessageSource` carries
/// instead (`Named("model-selection", Notice(summary))`) — see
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
test "snapshots prompt variables and request routing together, then disposes its listeners (model-selection.spec.ts:75)" {
  let (ctx, registry, prompt) = mount_with_prompt()
  let selection = @agent.ModelSelectionRef::new()
  let dispose = @agent.install_model_selection(registry, prompt, ctx, selection)
  let agent = stub_agent(ctx, "model-selection")
  let seed = config_with_temperature(call_config("seed", "seed"), 0.2)
  let signal = @agent.CancelSignal::new()

  assert_eq(assembly_variables(prompt).length(), 0)
  assert_eq(request_config(registry, agent, 1, 0, signal, seed), seed)

  // A pre-existing variable survives the rewrite the selection applies.
  let _ = prompt.variable("existing", fn(_) { Some("kept") })
  selection.current = Some(
    selection_of("alpha", "a1", effort=@llm.reasoning_effort_id("high")),
  )
  let routed = assembly_variables(prompt)
  assert_eq(routed.get("provider"), Some(Some("alpha")))
  assert_eq(routed.get("model"), Some(Some("a1")))
  assert_eq(routed.get("existing"), Some(Some("kept")))

  // The request still uses the selection the assembly captured, not the one
  // selected after it.
  selection.current = Some(selection_of("beta", "b1"))
  assert_eq(
    request_config(registry, agent, 1, 0, signal, seed),
    config_with_temperature(
      config_with_effort(
        call_config("alpha", "a1"),
        @llm.reasoning_effort_id("high"),
      ),
      0.2,
    ),
  )
  assert_eq(assembly_variables(prompt).get("provider"), Some(Some("beta")))

  // An absent selected effort clears an inherited one.
  let inherited = config_with_temperature(
    config_with_effort(
      call_config("alpha", "a1"),
      @llm.reasoning_effort_id("max"),
    ),
    0.2,
  )
  assert_eq(
    request_config(registry, agent, 1, 1, signal, inherited),
    config_with_temperature(call_config("beta", "b1"), 0.2),
  )

  dispose()
  // The selection's contribution is gone; the pre-existing variable remains.
  let after = assembly_variables(prompt)
  assert_eq(after.get("provider"), None)
  assert_eq(after.get("model"), None)
  assert_eq(after.get("existing"), Some(Some("kept")))
  assert_eq(request_config(registry, agent, 2, 0, signal, seed), seed)
  ctx.dispose()
}

///|
test "announces same-provider and cross-provider route changes (model-selection.spec.ts:124)" {
  let (ctx, registry, prompt) = mount_with_prompt()
  let selection = @agent.ModelSelectionRef::new()
  selection.current = Some(selection_of("alpha", "a1"))
  let dispose = @agent.install_model_selection(registry, prompt, ctx, selection)
  let agent = stub_agent(ctx, "model-selection")
  let input = user_message("continue")
  let signal = @agent.CancelSignal::new()
  record_route(agent.session(), call_config("alpha", "a0"))
  let _ = assembly_variables(prompt)

  let first = entered_messages(
    pre_step(registry, agent, [input], [input], 1, signal),
  )
  assert_eq(first.length(), 2)
  assert_notice(first[1], "a0", "a1")

  // A switch assembled after a different selection announces against the last
  // assembled route, not the header the first step saw.
  selection.current = Some(selection_of("beta", "b1"))
  let _ = assembly_variables(prompt)
  selection.current = Some(selection_of("alpha", "a2"))
  let second = entered_messages(
    pre_step(registry, agent, [input], [input], 1, signal),
  )
  assert_eq(second.length(), 2)
  assert_notice(second[1], "alpha/a0", "beta/b1")

  let _ = assembly_variables(prompt)
  let third = entered_messages(
    pre_step(registry, agent, [input], [input], 1, signal),
  )
  assert_eq(third.length(), 2)
  assert_notice(third[1], "a0", "a2")

  dispose()
  ctx.dispose()
}

///|
test "does not announce initial, same-route, effort-only, rejected, aborted, or disposed steps (model-selection.spec.ts:148)" {
  let (ctx, registry, prompt) = mount_with_prompt()
  let selection = @agent.ModelSelectionRef::new()
  selection.current = Some(selection_of("alpha", "a0"))
  let dispose = @agent.install_model_selection(registry, prompt, ctx, selection)
  let agent = stub_agent(ctx, "model-selection")
  let input = user_message("continue")
  let signal = @agent.CancelSignal::new()

  let _ = assembly_variables(prompt)
  // No header yet, so there is no previous route to announce against.
  assert_eq(
    entered_messages(pre_step(registry, agent, [input], [input], 1, signal)),
    [input],
  )
  record_route(agent.session(), call_config("alpha", "a0"))

  // An effort-only change keeps the route.
  selection.current = Some(
    selection_of("alpha", "a0", effort=@llm.reasoning_effort_id("high")),
  )
  let _ = assembly_variables(prompt)
  assert_eq(
    entered_messages(pre_step(registry, agent, [input], [input], 1, signal)),
    [input],
  )

  selection.current = Some(selection_of("alpha", "a1"))
  let _ = assembly_variables(prompt)
  assert_eq(rejected_step(registry, agent, signal), @agent.Reject)

  let aborted = @agent.CancelSignal::new()
  aborted.abort()
  assert_eq(
    entered_messages(pre_step(registry, agent, [input], [input], 1, aborted)),
    [input],
  )

  dispose()
  assert_eq(
    entered_messages(pre_step(registry, agent, [input], [input], 1, signal)),
    [input],
  )
  ctx.dispose()
}

///|
test "preserves empty no-call decisions and announces an empty tool continuation (model-selection.spec.ts:179)" {
  let (ctx, registry, prompt) = mount_with_prompt()
  let selection = @agent.ModelSelectionRef::new()
  selection.current = Some(selection_of("alpha", "a1"))
  let dispose = @agent.install_model_selection(registry, prompt, ctx, selection)
  let agent = stub_agent(ctx, "model-selection")
  let input = user_message("continue")
  let signal = @agent.CancelSignal::new()
  record_route(agent.session(), call_config("alpha", "a0"))
  let _ = assembly_variables(prompt)

  // An empty first step is the loop's own opening move: nothing to announce.
  assert_eq(
    entered_messages(pre_step(registry, agent, [], [input], 1, signal)).length(),
    0,
  )
  // An emptied offered continuation still carries the offered batch.
  assert_eq(
    entered_messages(pre_step(registry, agent, [], [input], 2, signal)).length(),
    0,
  )
  // An empty tool continuation is a real request, so the change is announced.
  let announced = entered_messages(pre_step(registry, agent, [], [], 2, signal))
  assert_eq(announced.length(), 1)
  assert_notice(announced[0], "a0", "a1")

  dispose()
  ctx.dispose()
}
