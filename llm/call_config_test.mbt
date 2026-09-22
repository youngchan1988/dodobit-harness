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
