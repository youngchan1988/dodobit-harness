// Blackbox tests for the seed deep copy and the remaining message-shape
// rejections.
//
// These are not separate spec cases: they are the port's answer to
// `structuredClone` on the seed path (`index.ts:195`, `:574`) and the
// rejections `assertMessageEventShape` / `assertCurrentLlmShape` produce for
// the arms the main suites do not reach (`index.ts:296-385`). The copy is
// exercised over a seed that touches every container a `SessionEvent` can
// reach, because a `match` arm that never ran is a copy that never happened.

///|
/// A request header carrying a route, adapter markers, and one tool schema —
/// the shape whose `tools` list and raw `Json` parameters the copy must detach.
fn rich_request_header() -> @session.EpochHeader {
  {
    config: {
      provider: "mock",
      model: "model",
      reasoning_effort: Some(@llm.reasoning_effort_id("high")),
      temperature: None,
      max_tokens: Some(4096),
      stop: None,
    },
    adapter_defaults: Some({ reasoning_effort: true, max_tokens: true, }),
    tools: Some([
      {
        name: "bash",
        description: "run a command",
        parameters: Json::object({ "type": Json::string("object") }),
      },
    ]),
  }
}

///|
/// An assistant stream carrying one record of every variant, including a
/// block-end chunk and a finish chunk with a replay envelope — the containers
/// a seed copy must detach.
fn rich_stream() -> Array[@llm.AssistantStreamRecord] {
  [
    @llm.Run(@llm.TextRun(1L, 0, [1L, 2L], ["a", "b"])),
    @llm.Run(@llm.ReasoningRun(2L, 1, [], ["r"])),
    @llm.Run(
      @llm.ToolCallRun(3L, 2, [], @llm.tool_call_id("c1"), Some("bash"), ["{"]),
    ),
    @llm.Chunk(4L, @llm.TextDelta(0, "x")),
    @llm.Chunk(5L, @llm.BlockEnd(0, @llm.Text({ text: "x", }))),
    @llm.Chunk(
      6L,
      @llm.Finish(@llm.Stop, Some({ response: "done", blocks: Some(["b1"]), })),
    ),
    @llm.Chunk(
      7L,
      @llm.Finish(@llm.Stop, Some({ response: "plain", blocks: None, })),
    ),
    @llm.Chunk(8L, @llm.Finish(@llm.Stop, None)),
  ]
}

///|
/// A seed graph touching every container a `SessionEvent` payload can reach.
fn rich_seed(
  stream : Array[@llm.AssistantStreamRecord],
) -> Array[@session.SessionEvent] {
  [
    event(0, @session.TurnStart({ turn: 1, })),
    event(
      1,
      @session.RequestHeader({
        header: rich_request_header(),
        reason: @session.Initial,
        starts_series: false,
      }),
    ),
    event(
      2,
      @session.RequestContextRecord({
        provider: "mock",
        model: "model",
        context_window: Some(200000),
        system_prompt_update: None,
      }),
    ),
    event(
      3,
      @session.AssistantMessage({
        turn: 1,
        step: 1,
        message: assistant_message("a1", "hello"),
        stream,
        usage: None,
        interrupted: false,
      }),
      op=@session.Append,
    ),
    event(
      4,
      @session.ToolCall({
        turn: 1,
        step: 1,
        call_id: @llm.tool_call_id("c1"),
        name: "bash",
        arguments: "{}",
      }),
    ),
    event(
      5,
      @session.ToolResult({
        turn: 1,
        step: 1,
        message: tool_result_message("t1", "c1", "ok", false),
        error: None,
        meta: Some(Json::object({ "duration_ms": Json::number(12.0) })),
      }),
      op=@session.Append,
    ),
    event(6, @session.TurnEnd({ turn: 1, reason: @session.Completed, })),
  ]
}

///|
test "snapshots a seed whose event graph touches every container (index.ts:195)" {
  let stream = rich_stream()
  let seed = rich_seed(stream)
  let session = seeded_session("rich-seed", seed)

  // The seed round-trips losslessly through the snapshot.
  assert_eq(take(session.snapshot_events(), seed.length()), seed)
  assert_eq(session.first_live_seq.value, seed.length())

  // Mutating the caller's containers after construction cannot reach the log.
  stream.pop() |> ignore
  match session.snapshot_events()[3].data {
    @session.AssistantMessage(data) => assert_eq(data.stream.length(), 8)
    _ => fail("expected the seeded assistant/message")
  }
}

///|
test "keeps the seeded route, tool schema, context, and tool meta readable (index.ts:242)" {
  let session = seeded_session("rich-reads", rich_seed(rich_stream()))

  let header = match session.request_header() {
    Some(header) => header
    None => fail("expected the seeded request header to fold")
  }
  assert_eq(header.config.provider, "mock")
  assert_eq(
    header.adapter_defaults,
    Some({ reasoning_effort: true, max_tokens: true, }),
  )
  assert_eq(tool_names(header.tools), Some(["bash"]))

  let context = match session.request_context() {
    Some(context) => context
    None => fail("expected the seeded request context")
  }
  assert_eq(context.provider, "mock")
  assert_eq(context.context_window, Some(200000))

  // The tool result's opaque metadata survives the copy.
  match session.snapshot_events()[5].data {
    @session.ToolResult(data) => assert_true(data.meta is Some(_))
    _ => fail("expected the seeded tool/result")
  }
}

///|
test "rejects a system/message whose source is not a plugin (index.ts:356)" {
  let message = @llm.create_message(
    id=@llm.message_id("m"),
    role=@llm.System,
    content=[text("x")],
    source=@llm.Model("mock", "model", None),
  )
  let seed = [
    event(
      0,
      @session.SystemMessage({ turn: 1, step: 1, message, }),
      op=@session.Append,
    ),
  ]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("system-model-source", seed)
    }),
    "seed system/message at index 0 message must have plugin source",
  )
}

///|
test "rejects an assistant/message whose source is not a model (index.ts:364)" {
  let message = @llm.create_message(
    id=@llm.message_id("m"),
    role=@llm.Assistant,
    content=[text("x")],
    source=@llm.Plugin("p", @llm.Undeclared),
  )
  let seed = [
    event(
      0,
      @session.AssistantMessage({
        turn: 1,
        step: 1,
        message,
        stream: [],
        usage: None,
        interrupted: false,
      }),
      op=@session.Append,
    ),
  ]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("assistant-plugin-source", seed)
    }),
    "seed assistant/message at index 0 message must have model source",
  )
}

///|
test "rejects a tool/result whose source carries an empty call id (index.ts:370)" {
  let message = @llm.create_user_message(
    id=@llm.message_id("m"),
    content=[
      @llm.ToolResult({
        tool_call_id: @llm.tool_call_id(""),
        content: [text("r")],
        is_error: false,
      }),
    ],
    source=@llm.Tool(@llm.tool_call_id("")),
  )
  let seed = [
    event(
      0,
      @session.ToolResult({
        turn: 1,
        step: 1,
        message,
        error: None,
        meta: None,
      }),
      op=@session.Append,
    ),
  ]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("tool-empty-call-id", seed)
    }),
    "seed tool/result at index 0 message must have tool source",
  )
}

///|
test "rejects a tool/result whose content is not exactly one tool-result block (index.ts:377)" {
  let message = @llm.create_user_message(
    id=@llm.message_id("m"),
    content=[text("first"), text("second")],
    source=@llm.Tool(@llm.tool_call_id("call")),
  )
  let seed = [
    event(
      0,
      @session.ToolResult({
        turn: 1,
        step: 1,
        message,
        error: None,
        meta: None,
      }),
      op=@session.Append,
    ),
  ]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("tool-two-blocks", seed)
    }),
    "seed tool/result at index 0 message must contain one tool-result block",
  )
}

///|
test "rejects an adapter default that claims an absent config field (index.ts:308)" {
  let header : @session.EpochHeader = {
    config: {
      provider: "mock",
      model: "model",
      reasoning_effort: None,
      temperature: None,
      max_tokens: None,
      stop: None,
    },
    adapter_defaults: Some({ reasoning_effort: false, max_tokens: true, }),
    tools: None,
  }
  let seed = [request_header_event(0, header, @session.Initial)]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("unfounded-max-tokens", seed)
    }),
    "seed request/header at index 0 has invalid adapterDefaults",
  )
}

///|
test "rejects a seed request header with an empty tool list (index.ts:236)" {
  let header : @session.EpochHeader = {
    config: {
      provider: "mock",
      model: "model",
      reasoning_effort: None,
      temperature: None,
      max_tokens: None,
      stop: None,
    },
    adapter_defaults: None,
    tools: Some([]),
  }
  let seed = [request_header_event(0, header, @session.Initial)]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("empty-tools", seed)
    }),
    "seed request/header at index 0 must omit empty tools",
  )
  // The same rejection reaches the adoption boundary.
  assert_eq(
    rejection(() => {
      let _ = @session.adopt_session_event(seed[0])
    }),
    "session event at seq 0 must omit empty tools",
  )
}

///|
test "rejects a surface replacement that cites a later event at adoption (index.ts:166)" {
  let replacement = event(
    0,
    @session.UserMessage(plugin_message("m", "summary", "compact")),
    op=@session.Replace(seq(0), seq(0)),
  )
  assert_true(
    rejection(() => {
      let _ = @session.adopt_session_event(replacement)
    }).contains("must reference earlier events"),
  )
}

///|
test "reads a host clock when no injected one is supplied (index.ts:150)" {
  // The default is the documented production path; only its domain is
  // assertable without pinning the wall clock.
  assert_true(@session.default_session_clock() > 0L)
  let session = @session.Session::create(@session.session_id("host-clock"))
  assert_true(session.header.created_at > 0L)
}
