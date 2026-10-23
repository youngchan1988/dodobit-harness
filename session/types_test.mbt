// Blackbox tests for the session log vocabulary.
// Behavior cases mirror `packages/core/session/tests/sequence-types.spec.ts`.

///|
test "admits non-negative values into distinct sequence roles (sequence-types.spec.ts:16)" {
  assert_eq(seq(3).value, 3)
  assert_eq(offset(4).value, 4)
  // Zero is the admitted lower bound of both roles.
  assert_eq(seq(0).value, 0)
  assert_eq(offset(0).value, 0)
}

///|
test "rejects a negative Session sequence position (sequence-types.spec.ts:29)" {
  match @session.session_seq(-1) {
    Ok(_) => fail("expected the negative sequence position to be rejected")
    Err(message) =>
      assert_eq(
        message, "SessionSeq must be a non-negative safe integer, got -1",
      )
  }
}

///|
test "rejects a negative Session log offset (sequence-types.spec.ts:29)" {
  match @session.session_log_offset(-7) {
    Ok(_) => fail("expected the negative log offset to be rejected")
    Err(message) =>
      assert_eq(
        message, "SessionLogOffset must be a non-negative safe integer, got -7",
      )
  }
}

///|
test "names the pre-first watermark and the absent position explicitly (sequence-types.spec.ts:25)" {
  let before : @session.SessionSeqCursor = @session.BeforeFirst
  assert_eq(before, @session.BeforeFirst)
  let at : @session.SessionSeqCursor = @session.At(seq(0))
  assert_eq(at, @session.At(seq(0)))
  let absent : @session.OptionalSessionSeq = None
  assert_true(absent is None)
  let present : @session.OptionalSessionSeq = Some(seq(2))
  assert_eq(present, Some(seq(2)))
}

///|
test "keeps fork lineage outside the logical header integer fields (sequence-types.spec.ts:60)" {
  // The header carries `is_seeded`; the inherited prefix length is session
  // state rather than header metadata, so the record has no `seed_length` field
  // for the spec's `'seedLength' in header` assertion to find.
  let header : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id("child"),
    created_at: 1,
    cwd: None,
    parent_session: Some(@session.session_id("source")),
    is_seeded: true,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  assert_true(header.is_seeded)
  assert_eq(header.version, @session.SESSION_FORMAT_VERSION)
  assert_eq(header.parent_session, Some(@session.session_id("source")))
  assert_eq(header.created_at, 1)
}

///|
test "classifies a subagent origin and a delegation depth separately (types.ts:116)" {
  let child : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id("sub"),
    created_at: 5,
    cwd: Some("/work"),
    parent_session: Some(@session.session_id("parent")),
    is_seeded: false,
    origin: Some(@session.SessionOrigin::Subagent),
    delegation_depth: Some(1),
    agent_preset: Some("preset"),
  }
  assert_eq(child.origin, Some(@session.SessionOrigin::Subagent))
  assert_eq(child.delegation_depth, Some(1))
  assert_eq(child.agent_preset, Some("preset"))
}

///|
test "reads an event type off its payload, extensions included (types.ts:409)" {
  assert_eq(turn_start_event(0).event_type(), "turn/start")
  assert_eq(user_event(0).event_type(), "user/message")
  assert_eq(tool_result_event(0, "c", "r").event_type(), "tool/result")
  let extension = event(
    0,
    @session.Extension("test/project", Json::string("payload")),
  )
  assert_eq(extension.event_type(), "test/project")
}

///|
test "splits surface eligibility from surface presence (types.ts:417)" {
  assert_true(@session.is_surface_event_type("system/message"))
  assert_true(@session.is_surface_event_type("user/message"))
  assert_true(@session.is_surface_event_type("assistant/message"))
  assert_true(@session.is_surface_event_type("tool/result"))
  assert_false(@session.is_surface_event_type("turn/start"))
  assert_false(@session.is_surface_event_type("assistant/attempt"))
  assert_false(@session.is_surface_event_type("session/title"))
  // Eligibility is about the type; presence also needs the marker.
  assert_true(user_event(0).is_surface_event())
  assert_false(turn_start_event(0).is_surface_event())
}

///|
test "carries turn-end reasons including the imported legacy cause (types.ts:200)" {
  assert_eq(@session.Completed, @session.Completed)
  assert_eq(
    @session.Aborted(@session.TurnEndCancelCause::Legacy),
    @session.Aborted(@session.TurnEndCancelCause::Legacy),
  )
  assert_eq(
    @session.Aborted(@session.TurnEndCancelCause::Cause(@session.Disposed)),
    @session.Aborted(@session.TurnEndCancelCause::Cause(@session.Disposed)),
  )
  assert_false(
    @session.Aborted(@session.TurnEndCancelCause::Legacy) ==
    @session.Aborted(@session.TurnEndCancelCause::Cause(@session.User)),
  )
  assert_eq(@session.MaxTokens, @session.MaxTokens)
  assert_eq(
    @session.TurnEndReason::Interrupted,
    @session.TurnEndReason::Interrupted,
  )
}

///|
test "records the released session format version (types.ts:88)" {
  assert_eq(@session.SESSION_FORMAT_VERSION, 4)
}

///|
/// `ToolSchema.deferLoading?: true` is written only when the tool defers, so a
/// request header's canonical schema text omits it for every ordinary tool and
/// still tells a deferred declaration apart.
test "compares tool schemas on the optional deferLoading flag (request-header.ts:33)" {
  let eager : @llm.ToolSchema = {
    defer_loading: false,
    name: "fetch",
    description: "fetch",
    parameters: Json::object({}),
  }
  let deferred : @llm.ToolSchema = { ..eager, defer_loading: true, }
  // Same name, description and parameters: only the flag differs.
  assert_false(@session.same_tool_schema(eager, deferred))
  assert_false(@session.same_tool_schema(deferred, eager))
  assert_true(@session.same_tool_schema(eager, { ..eager, }))
  assert_true(@session.same_tool_schema(deferred, { ..deferred, }))
}

///|
/// One payload of every declared variant, for the vocabulary and rendering
/// checks below.
fn every_event_data() -> Array[@session.SessionEventData] {
  [
    @session.TurnStart({ turn: 1, }),
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
    @session.StepStart({ turn: 1, step: 1, }),
    @session.StepEnd({ turn: 1, step: 1, }),
    @session.UserMessage(user_message("m", "u")),
    @session.SystemMessage({
      turn: 1,
      step: 1,
      message: system_message("m", "s"),
    }),
    @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: assistant_message("m", "a"),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    @session.AssistantAttempt({ turn: 1, step: 1, stream: [], }),
    @session.ToolCall({
      turn: 1,
      step: 1,
      call_id: @llm.tool_call_id("call"),
      name: "name",
      arguments: "{}",
    }),
    @session.ToolResult({
      turn: 1,
      step: 1,
      message: tool_result_message("m", "call", "result", false),
      error: None,
      meta: None,
    }),
    @session.RequestHeader({
      header: header(config()),
      reason: @session.RequestHeaderReason::Initial,
      starts_series: false,
    }),
    @session.RequestContextRecord({
      provider: "provider",
      model: "model",
      context_window: None,
      system_prompt_update: None,
    }),
    @session.SessionEndSeed({ inherited: false, }),
    @session.Extension("test/project", Json::string("payload")),
  ]
}

///|
test "names every declared payload variant, extensions included (types.ts:409)" {
  let names = every_event_data().map(fn(data) { event(0, data).event_type() })
  assert_eq(names, [
    "turn/start", "turn/end", "step/start", "step/end", "user/message", "system/message",
    "assistant/message", "assistant/attempt", "tool/call", "tool/result", "request/header",
    "request/context", "session/end-seed", "test/project",
  ])
}

///|
test "renders every declared payload variant for diagnosis (types.ts:409)" {
  // The three hand-written `Debug` impls — `EpochHeader`, `ToolResultData` and
  // the payload enum — must render every variant, because the raw `Json` they
  // carry has no `Debug` the port may reuse.
  for data in every_event_data() {
    assert_true(@debug.to_string(event(0, data)).length() > 0)
  }
  // An opaque payload renders as its JSON text rather than as an opaque box.
  let extension = @debug.to_string(
    event(0, @session.Extension("test/project", Json::string("payload"))),
  )
  assert_true(extension.contains("payload"))
  // A tool result carrying opaque meta renders it as JSON text.
  let with_meta = @debug.to_string(
    event(
      0,
      @session.ToolResult({
        turn: 1,
        step: 1,
        message: tool_result_message("m", "call", "result", false),
        error: None,
        meta: Some(Json::object({ "tags": Json::string("shown") })),
      }),
    ),
  )
  assert_true(with_meta.contains("shown"))
  // A header with tools and adapter defaults renders both.
  let rendered = @debug.to_string(
    event(
      0,
      @session.RequestHeader({
        header: header(
          config(),
          adapter_defaults={ reasoning_effort: false, max_tokens: true, },
          tools=[tool("a")],
        ),
        reason: @session.RequestHeaderReason::Change,
        starts_series: true,
      }),
    ),
  )
  assert_true(rendered.contains("adapter_defaults"))
  assert_true(rendered.contains("\"a\""))
}

///|
test "carries epoch-millisecond event timestamps beyond 32 bits (types.ts:480)" {
  // The gate's finding: a plausible `Date.now()` (~1.76e12) does not fit the
  // 32-bit `Int` this field was first ported as, while the doc comment still
  // claimed milliseconds. This states the shape outright; every fixture event
  // also defaults to `fixture_time`, so the whole suite pins it.
  let stamped = event(
    0,
    @session.UserMessage(user_message("m", "u")),
    time=1760000000000L,
  )
  assert_eq(stamped.time, 1760000000000L)
  // The value the old type could hold, for contrast.
  assert_true(stamped.time > 2147483647L)
  assert_eq(user_event(0).time, fixture_time)
  assert_true(fixture_time > 2147483647L)
}

///|
test "carries epoch-millisecond storage timestamps beyond 32 bits (types.ts:102)" {
  // `SessionHeader.createdAt` is documented as Unix epoch milliseconds too, so
  // it is in the same domain as the event timestamp.
  let header : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id("stamped"),
    created_at: 1760000000000L,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  assert_eq(header.created_at, 1760000000000L)
  let meta : @session.SessionMetaOptions = {
    cwd: None,
    parent_session: None,
    created_at: Some(1760000000000L),
    is_seeded: None,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  assert_eq(meta.created_at, Some(1760000000000L))
}

///|
test "keeps an epoch-millisecond timestamp on a committed event (types.ts:480)" {
  let events = [turn_start_event(0), user_event(1)]
  assert_eq(events[1].time, fixture_time)
  // The fold carries the event records through unchanged, so the widened
  // timestamp survives a replay.
  let result = folded(events)
  assert_eq(result.nodes, seqs([1]))
  assert_eq(events[result.nodes[0].value].time, fixture_time)
}
