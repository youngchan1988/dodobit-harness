// Blackbox tests for field-wise call-configuration equality.
// Cases mirror `packages/llm/llm/tests/call-config.spec.ts`.

///|
fn base_config() -> @llm.LlmCallConfig {
  {
    provider: "p",
    model: "m",
    reasoning_effort: None,
    temperature: None,
    max_tokens: None,
    stop: None,
  }
}

///|
test "compares every field, including the stop list element-wise (call-config.spec.ts:14)" {
  let base = base_config()
  assert_true(@llm.call_config_equals(base, base))
  assert_false(@llm.call_config_equals(base, { ..base, provider: "x", }))
  assert_false(@llm.call_config_equals(base, { ..base, model: "x", }))
  assert_false(
    @llm.call_config_equals(
      { ..base, reasoning_effort: Some(@llm.reasoning_effort_id("high")), },
      base,
    ),
  )
  assert_true(
    @llm.call_config_equals(
      { ..base, reasoning_effort: Some(@llm.reasoning_effort_id("high")), },
      { ..base, reasoning_effort: Some(@llm.reasoning_effort_id("high")), },
    ),
  )
  assert_false(
    @llm.call_config_equals({ ..base, temperature: Some(0.5), }, base),
  )
  assert_false(
    @llm.call_config_equals({ ..base, max_tokens: Some(1), }, {
      ..base,
      max_tokens: Some(2),
    }),
  )
  assert_false(@llm.call_config_equals({ ..base, stop: Some(["a"]), }, base))
  assert_false(
    @llm.call_config_equals({ ..base, stop: Some(["a"]), }, {
      ..base,
      stop: Some(["a", "b"]),
    }),
  )
  assert_false(
    @llm.call_config_equals({ ..base, stop: Some(["a"]), }, {
      ..base,
      stop: Some(["b"]),
    }),
  )
  assert_true(
    @llm.call_config_equals({ ..base, stop: Some(["a", "b"]), }, {
      ..base,
      stop: Some(["a", "b"]),
    }),
  )
}

///|
test "distinguishes an absent field from a present default (call-config.ts:23 LlmCallConfig)" {
  let base = base_config()
  assert_false(
    @llm.call_config_equals({ ..base, temperature: Some(0.0), }, base),
  )
  assert_false(@llm.call_config_equals({ ..base, max_tokens: Some(0), }, base))
  assert_false(
    @llm.call_config_equals(
      { ..base, reasoning_effort: Some(@llm.reasoning_effort_id("")), },
      base,
    ),
  )
  assert_true(
    @llm.call_config_equals(
      { ..base, reasoning_effort: Some(@llm.reasoning_effort_id("")), },
      { ..base, reasoning_effort: Some(@llm.reasoning_effort_id("")), },
    ),
  )
}

///|
test "records which effective fields adapter resolution supplied (call-config.ts:36)" {
  let defaults : @llm.LlmCallConfigAdapterDefaults = {
    reasoning_effort: true,
    max_tokens: false,
  }
  assert_true(defaults.reasoning_effort)
  assert_false(defaults.max_tokens)
  assert_true(defaults == { reasoning_effort: true, max_tokens: false, })
}

///|
/// The pure composition fragment of `service.spec.ts:1077` ("composes
/// controls once before defaults while retaining the captured route"): the
/// runtime plumbing (one call, frozen inputs, route widening, adapter
/// defaults) belongs to the not-ported `LlmRuntime` and is declared
/// unportable in this package's test headers; what a `ConfigureCall` is —
/// ordered composition where later writes replace earlier ones — is pure
/// and ported here.
test "ConfigureCall composes pure control selection (service.spec.ts:1077)" {
  let metadata : @llm.LlmResolvedModelInfo = {
    provider: "route",
    id: "model",
    name: "Model",
    description: None,
    input_modalities: None,
    context: None,
    default_max_tokens: Some(8192),
    reasoning: Some({
      efforts: [
        { id: @llm.reasoning_effort_id("low"), name: "low", description: None, },
        {
          id: @llm.reasoning_effort_id("high"),
          name: "high",
          description: None,
        },
      ],
      default_effort: Some(@llm.reasoning_effort_id("high")),
    }),
    system_prompt_update: None,
    tool_update: None,
  }
  let select_least : @llm.ConfigureCall = {
    apply: (controls, model) => {
      let effort = match model.reasoning {
        Some(reasoning) => Some(reasoning.efforts[0].id)
        None => controls.reasoning_effort
      }
      { ..controls, reasoning_effort: effort, max_tokens: Some(256), }
    },
  }
  let select_output : @llm.ConfigureCall = {
    apply: (controls, _model) => { ..controls, max_tokens: Some(128), },
  }
  let proposed : @llm.LlmCallControls = {
    reasoning_effort: None,
    temperature: Some(0.2),
    max_tokens: None,
    stop: Some(["END"]),
  }
  // Later writes replace earlier ones: `select_output` wins on max_tokens.
  let once = (select_least.apply)(proposed, metadata)
  let composed = (select_output.apply)(once, metadata)
  assert_eq(composed, {
    reasoning_effort: Some(@llm.reasoning_effort_id("low")),
    temperature: Some(0.2),
    max_tokens: Some(128),
    stop: Some(["END"]),
  })
  // The controls detach from the route: provider/model live on the config.
  let config : @llm.LlmCallConfig = {
    provider: "route",
    model: "model",
    reasoning_effort: composed.reasoning_effort,
    temperature: composed.temperature,
    max_tokens: composed.max_tokens,
    stop: composed.stop,
  }
  let detached : @llm.LlmCallControls = {
    reasoning_effort: Some(@llm.reasoning_effort_id("low")),
    temperature: Some(0.2),
    max_tokens: Some(128),
    stop: Some(["END"]),
  }
  assert_eq(config.controls(), detached)
}
