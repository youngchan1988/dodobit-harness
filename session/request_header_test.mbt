// Blackbox tests for request-header canonicalization, equality, and folding.
// Behavior cases mirror `packages/core/session/tests/request-header.spec.ts`.

///|
fn config() -> @llm.LlmCallConfig {
  {
    provider: "mock",
    model: "m",
    reasoning_effort: None,
    temperature: None,
    max_tokens: None,
    stop: None,
  }
}

///|
fn tool(name : String, description? : String = "d") -> @llm.ToolSchema {
  {
    name,
    description,
    parameters: Json::object({ "type": Json::string("object") }),
    defer_loading: false,
  }
}

///|
/// One header. TS makes the two trailing fields optional; the port spells the
/// absence as `None`, so the builder keeps the call sites as short as the TS.
fn header(
  config : @llm.LlmCallConfig,
  adapter_defaults? : @llm.LlmCallConfigAdapterDefaults,
  tools? : Array[@llm.ToolSchema],
) -> @session.EpochHeader {
  { config, adapter_defaults, tools, }
}

///|
test "normalizes empty optional fields to absence and preserves populated fields (request-header.spec.ts:16)" {
  let normalized = @session.canonical_header(
    header(
      config(),
      adapter_defaults={ reasoning_effort: false, max_tokens: false, },
      tools=[],
    ),
  )
  assert_eq(normalized.adapter_defaults, None)
  assert_true(normalized.tools is None)
  assert_eq(normalized.config, config())

  let full = @session.canonical_header(
    header(
      { ..config(), max_tokens: Some(256000), },
      adapter_defaults={ reasoning_effort: false, max_tokens: true, },
      tools=[tool("a")],
    ),
  )
  assert_eq(
    full.adapter_defaults,
    Some({ reasoning_effort: false, max_tokens: true, }),
  )
  assert_eq(tool_names(full.tools), Some(["a"]))
  assert_eq(full.config.max_tokens, Some(256000))
}

///|
test "compares every canonical field and preserves tool order (request-header.spec.ts:38)" {
  let base = @session.canonical_header(header(config(), tools=[tool("a")]))
  assert_true(@session.header_equals(base, base))
  assert_false(
    @session.header_equals(base, {
      ..base,
      config: { ..config(), model: "other", },
    }),
  )
  assert_false(
    @session.header_equals(base, {
      ..base,
      config: {
        ..config(),
        reasoning_effort: Some(@llm.reasoning_effort_id("high")),
      },
    }),
  )
  // The same config with adapter defaults materialized is a different header.
  assert_false(
    @session.header_equals(
      { ..base, config: { ..config(), max_tokens: Some(256000), }, },
      {
        ..base,
        config: { ..config(), max_tokens: Some(256000), },
        adapter_defaults: Some({ reasoning_effort: false, max_tokens: true, }),
      },
    ),
  )
  assert_false(@session.header_equals(base, { ..base, tools: Some([]), }))
  assert_false(
    @session.header_equals(base, {
      ..base,
      tools: Some([tool("a", description="changed")]),
    }),
  )
  // Tool order is significant.
  assert_false(
    @session.header_equals(
      header(config(), tools=[tool("a"), tool("b")]),
      header(config(), tools=[tool("b"), tool("a")]),
    ),
  )
}

///|
test "treats absent and empty tool arrays as equivalent canonical absence (request-header.spec.ts:58)" {
  assert_true(
    @session.header_equals(header(config()), header(config(), tools=[])),
  )
  assert_true(
    @session.header_equals(header(config(), tools=[]), header(config())),
  )
  assert_true(@session.header_equals(header(config()), header(config())))
}

///|
test "treats absent adapter defaults as equivalent to a defaults record with no flag set (request-header.spec.ts:45)" {
  assert_true(
    @session.header_equals(
      header(config()),
      header(config(), adapter_defaults={
        reasoning_effort: false,
        max_tokens: false,
      }),
    ),
  )
  assert_false(
    @session.header_equals(
      header(config()),
      header(config(), adapter_defaults={
        reasoning_effort: false,
        max_tokens: true,
      }),
    ),
  )
}

///|
test "returns the supplied baseline when no snapshot follows (request-header.spec.ts:66)" {
  let events : Array[@session.SessionEvent] = [turn_start_event(0)]
  assert_eq(@session.fold_request_header(events), None)
  let baseline = header(config(), tools=[tool("baseline")])
  assert_eq(@session.fold_request_header(events, from=baseline), Some(baseline))
}

///|
test "takes the latest full snapshot and skips unrelated events (request-header.spec.ts:75)" {
  let events : Array[@session.SessionEvent] = [
    turn_start_event(0),
    request_header_event(
      1,
      header(config(), tools=[tool("first")]),
      @session.RequestHeaderReason::Initial,
    ),
    user_event(2),
    request_header_event(
      3,
      header({ ..config(), model: "other", }),
      @session.RequestHeaderReason::Change,
    ),
  ]
  assert_eq(
    @session.fold_request_header(events),
    Some(header({ ..config(), model: "other", })),
  )
}

///|
test "canonicalizes a folded snapshot the way a logged one is normalized (request-header.spec.ts:83)" {
  let events : Array[@session.SessionEvent] = [
    request_header_event(
      0,
      header(
        config(),
        adapter_defaults={ reasoning_effort: false, max_tokens: false, },
        tools=[],
      ),
      @session.RequestHeaderReason::Initial,
    ),
  ]
  assert_eq(@session.fold_request_header(events), Some(header(config())))
}
