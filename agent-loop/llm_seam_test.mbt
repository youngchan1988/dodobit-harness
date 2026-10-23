// The `LlmSeam.prepare_call` surface: what the loop passes, and what a host
// owes a `configure` callback.
//
// Ported from deepseek-harness `packages/llm/llm/src/index.ts:956-967`
// (`LlmRuntime.prepareCall`'s optional `configure`) and
// `packages/core/agent-loop/src/agent.ts:604` (the loop's one call site, which
// passes no callback).
//
// The runtime plumbing around `configure` — deep-freezing detached inputs,
// adapter defaults, validation — belongs to the unported `LlmRuntime`; what
// these two cases lock is the seam shape: the loop never supplies a callback,
// and a host that does can select controls without moving the route.

///|
/// A seam that records what preparation was asked for and answers each
/// `stream` from a fixed script, so a driver case can assert what the loop
/// handed its host.
struct RecordingLlmSeam {
  configs : Array[@llm.LlmCallConfig]
  /// `Some`/`None` as received: the `ConfigureCall` itself is opaque once
  /// recorded, so only presence is asserted.
  configure_callbacks : Array[Bool]
  responses : Array[Array[@llm.StreamChunk]]
  cursor : Ref[Int]
}

///|
/// An empty recording seam.
fn RecordingLlmSeam::new() -> RecordingLlmSeam {
  { configs: [], configure_callbacks: [], responses: [], cursor: { val: 0, }, }
}

///|
/// Queue one response for the next dispatch.
fn RecordingLlmSeam::push(
  self : RecordingLlmSeam,
  chunks : Array[@llm.StreamChunk],
) -> Unit {
  self.responses.push(chunks)
}

///|
/// The seam this recorder drives.
fn RecordingLlmSeam::seam(self : RecordingLlmSeam) -> @agent_loop.LlmSeam {
  {
    prepare_call: fn(config, _signal, configure) {
      self.configs.push(config)
      self.configure_callbacks.push(configure is Some(_))
      Ok(None)
    },
    stream: fn(_request) {
      let index = self.cursor.val
      self.cursor.val = index + 1
      if index < self.responses.length() {
        self.responses[index]
      } else {
        []
      }
    },
  }
}

///|
/// Source: `agent.ts:604` — the loop prepares the proposed config as-is. The
/// third seam argument is `None` on every step, so no `ConfigureCall` runs on
/// a loop-built request; `AgentOptions` intentionally has no `configure` field
/// to supply one.
test "prepares each request with no configure callback (agent.ts:604)" {
  let recorder = RecordingLlmSeam::new()
  recorder.push(text_response("done"))
  let harness = driver_harness(options=mock_options(), llm_seam=recorder.seam())
  followup(harness, "go")
  assert_eq(recorder.configs.length(), 1)
  assert_eq(recorder.configure_callbacks, [false])
  // The config preparation saw is the loop's own proposal, not a configured one.
  assert_eq(recorder.configs[0].provider, "mock")
  assert_eq(recorder.configs[0].model, "mock")
  assert_true(
    match turn_end_reason(harness.session) {
      Some(@session.Completed) => true
      _ => false
    },
  )
}

///|
/// The metadata a host resolves before running the callback.
fn seam_model_info() -> @llm.LlmResolvedModelInfo {
  {
    provider: "mock",
    id: "mock-2026",
    name: "Mock",
    description: None,
    input_modalities: None,
    context: None,
    default_max_tokens: Some(1024),
    reasoning: Some({
      efforts: [
        { id: @llm.reasoning_effort_id("low"), name: "low", description: None, },
      ],
      default_effort: Some(@llm.reasoning_effort_id("low")),
    }),
    system_prompt_update: None,
    tool_update: None,
  }
}

///|
/// The preparation half of a host that honors the seam's stated contract:
/// resolve the captured route's metadata, run `configure` once over the
/// detached controls, then widen the result back onto the captured
/// `provider`/`model`. Source: `index.ts:956-967`.
fn configuring_seam(seen : Array[@llm.LlmCallConfig]) -> @agent_loop.LlmSeam {
  {
    prepare_call: fn(config, _signal, configure) {
      let model = seam_model_info()
      let controls = match configure {
        Some(callback) => (callback.apply)(config.controls(), model)
        None => config.controls()
      }
      // The route comes from the captured config, never from the callback.
      let resolved : @llm.LlmCallConfig = {
        provider: config.provider,
        model: config.model,
        reasoning_effort: controls.reasoning_effort,
        temperature: controls.temperature,
        max_tokens: controls.max_tokens,
        stop: controls.stop,
      }
      seen.push(resolved)
      Ok(
        Some({
          config: resolved,
          adapter_defaults: { reasoning_effort: false, max_tokens: false, },
          system_prompt_update: None,
          context_window: None,
          tool_update: model.tool_update,
          stream: fn(_request) { [] },
        }),
      )
    },
    stream: fn(_request) { [] },
  }
}

///|
/// Source: `index.ts:956-967` — `Some(configure)` is accepted by the seam and
/// the callback reaches the controls: it is called exactly once with the
/// config's detached controls and the resolved metadata, its chosen values
/// land on the prepared config, and the proposed route survives untouched
/// even though the resolved model id differs from it.
test "applies ConfigureCall under the captured route (index.ts:956)" {
  let seen : Array[@llm.LlmCallConfig] = []
  let seam = configuring_seam(seen)
  let observations : Array[(@llm.LlmCallControls, @llm.LlmResolvedModelInfo)] = []
  let proposed : @llm.LlmCallConfig = {
    provider: "mock",
    model: "mock",
    reasoning_effort: None,
    temperature: Some(0.2),
    max_tokens: None,
    stop: Some(["END"]),
  }
  let configure : @llm.ConfigureCall = {
    apply: (controls, model) => {
      observations.push((controls, model))
      {
        ..controls,
        reasoning_effort: Some(model.reasoning.unwrap().efforts[0].id),
        max_tokens: model.default_max_tokens,
      }
    },
  }
  let prepared = driver_ok(
    (seam.prepare_call)(proposed, @agent.CancelSignal::new(), Some(configure)),
  )
  // Called once, over detached controls and the resolved metadata.
  assert_eq(observations.length(), 1)
  assert_eq(observations[0].0, proposed.controls())
  assert_eq(observations[0].1, seam_model_info())
  let call = match prepared {
    Some(call) => call
    None => abort("expected the configured route to prepare a call")
  }
  // The callback's selections landed; fields it left alone kept their values.
  assert_eq(call.config.reasoning_effort, Some(@llm.reasoning_effort_id("low")))
  assert_eq(call.config.max_tokens, Some(1024))
  assert_eq(call.config.temperature, Some(0.2))
  assert_eq(call.config.stop, Some(["END"]))
  // The route is the captured one, not the resolved model id the callback saw.
  assert_eq(call.config.provider, "mock")
  assert_eq(call.config.model, "mock")
  assert_eq(seen, [call.config])
  // `None` prepares the unconfigured controls through the same seam.
  let plain = driver_ok(
    (seam.prepare_call)(proposed, @agent.CancelSignal::new(), None),
  )
  assert_eq(plain.unwrap().config, {
    provider: "mock",
    model: "mock",
    reasoning_effort: None,
    temperature: Some(0.2),
    max_tokens: None,
    stop: Some(["END"]),
  })
}
