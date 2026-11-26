// Black-box tests for the v4 event row codec.
//
// Every modelled `@session.SessionEventData` variant round trips through
// `event_to_json` and `event_from_json`; the envelope's surface metadata is
// preserved; and an unknown required type is refused while an ignorable one
// survives as `@session.Extension`.

///|
/// One valid session coordinate.
fn ej_seq(value : Int) -> @session.SessionSeq {
  match session_seq(value) {
    Ok(seq) => seq
    Err(_) => abort("invalid test coordinate")
  }
}

///|
/// One event with no surface metadata.
fn ej_event(
  seq : Int,
  data : @session.SessionEventData,
) -> @session.SessionEvent {
  {
    seq: ej_seq(seq),
    time: (1000 + seq).to_int64(),
    data,
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  }
}

///|
/// A text message with the given identity, role, and source.
fn ej_message(
  id : String,
  role : @llm.Role,
  source : @llm.MessageSource,
  content : Array[@llm.ContentBlock],
) -> @llm.Message {
  {
    id: @llm.message_id(id),
    role,
    content,
    source,
    tool_call_id: None,
    is_error: None,
  }
}

///|
/// Round-trip one event through the row codec.
fn ej_round_trip(event : @session.SessionEvent) -> @session.SessionEvent {
  let row = event_to_json(event)
  match event_from_json(row) {
    Ok(decoded) => decoded
    Err(error) => abort("event row was refused: " + error)
  }
}

///|
/// The rejection text of one row.
fn ej_rejection(row : Json) -> String {
  match event_from_json(row) {
    Ok(_) => "accepted"
    Err(error) => error
  }
}

///|
test "round-trips turn and step lifecycle events" {
  for
    data in [
      @session.TurnStart({ turn: 1, }),
      @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
      @session.TurnEnd({ turn: 1, reason: @session.Blocked, }),
      @session.TurnEnd({ turn: 1, reason: @session.MaxTokens, }),
      @session.TurnEnd({ turn: 1, reason: @session.Interrupted, }),
      @session.TurnEnd({ turn: 1, reason: @session.Forked, }),
      @session.TurnEnd({ turn: 1, reason: @session.Aborted(@session.Legacy), }),
      @session.TurnEnd({
        turn: 1,
        reason: @session.Aborted(@session.Cause(@session.User)),
      }),
      @session.TurnEnd({
        turn: 1,
        reason: @session.Aborted(@session.Cause(@session.Parent)),
      }),
      @session.TurnEnd({
        turn: 1,
        reason: @session.Aborted(@session.Cause(@session.Disposed)),
      }),
      @session.TurnEnd({
        turn: 1,
        reason: @session.Aborted(@session.Cause(@session.Hook("stop"))),
      }),
      @session.TurnEnd({
        turn: 1,
        reason: @session.Error({
          message: "boom",
          code: "E",
          status: Some(500),
          provider_retry_after_ms: Some(10),
          request_id: Some("request-1"),
          offload_images: Some(2),
        }),
      }),
      @session.StepStart({ turn: 1, step: 1, }),
      @session.StepEnd({ turn: 1, step: 1, }),
    ] {
    assert_eq(ej_round_trip(ej_event(0, data)).data, data)
  }
}

///|
test "round-trips user, system, and developer messages" {
  let blocks : Array[@llm.ContentBlock] = [
    @llm.Text({ text: "hello", }),
    @llm.Reasoning({ text: "thinking", }),
    @llm.Image({
      attachment: {
        attachment_id: "image-1",
        media_type: @llm.Png,
        bytes: 10,
        width: 2,
        height: 3,
        name: Some("a.png"),
        original_dimensions: Some({ width: 4, height: 6, }),
      },
      offloaded: true,
    }),
    @llm.File({
      attachment: { attachment_id: "file-1", name: "a.txt", bytes: 3, },
    }),
    @llm.ToolCall({
      id: @llm.tool_call_id("call-1"),
      name: "read",
      arguments: "{}",
    }),
  ]
  let user = ej_message(
    "input",
    @llm.User,
    @llm.Named("runtime-context", @llm.Notice("notice")),
    blocks,
  )
  assert_eq(
    ej_round_trip(ej_event(0, @session.UserMessage(user))).data,
    @session.UserMessage(user),
  )
  let system = ej_message(
    "system",
    System,
    @llm.SystemPrompt(@llm.system_prompt_source()),
    [@llm.Text({ text: "prompt", })],
  )
  assert_eq(
    ej_round_trip(
      ej_event(
        0,
        @session.SystemMessage({ turn: 1, step: 1, message: system, }),
      ),
    ).data,
    @session.SystemMessage({ turn: 1, step: 1, message: system, }),
  )
  let developer = ej_message(
    "developer",
    Developer,
    @llm.Named(
      "runtime-context",
      @llm.Snapshot([{ name: "section", text: "body", }]),
    ),
    [@llm.ToolAddition("bash")],
  )
  assert_eq(
    ej_round_trip(
      ej_event(
        0,
        @session.DeveloperMessage({
          turn: 1,
          step: 1,
          message: developer,
          header_seq: Some(ej_seq(0)),
        }),
      ),
    ).data,
    @session.DeveloperMessage({
      turn: 1,
      step: 1,
      message: developer,
      header_seq: Some(ej_seq(0)),
    }),
  )
}

///|
test "round-trips assistant messages with compact streams and usage" {
  let message = ej_message(
    "assistant",
    Assistant,
    @llm.Model("mock", "mock", Some("{\"id\":1}")),
    [
      @llm.Text({ text: "calling", }),
      @llm.ToolCall({
        id: @llm.tool_call_id("call-1"),
        name: "read",
        arguments: "{}",
      }),
    ],
  )
  let failure : @llm.LlmFailure = {
    message: "boom",
    code: "E",
    status: None,
    provider_retry_after_ms: None,
    request_id: None,
    offload_images: None,
  }
  let stream : Array[@llm.AssistantStreamRecord] = [
    Run(TextRun(1000, 0, [1, 2], ["a", "b"])),
    Run(
      ToolCallRun(1010, 1, [1], @llm.tool_call_id("call-1"), Some("read"), [
        "{}",
      ]),
    ),
    Chunk(1020, BlockStart(1, ToolCallT)),
    Chunk(
      1021,
      BlockEnd(
        1,
        @llm.ToolCall({
          id: @llm.tool_call_id("call-1"),
          name: "read",
          arguments: "{}",
        }),
      ),
    ),
    Chunk(
      1022,
      Usage({
        input_tokens: 1,
        output_tokens: 2,
        total_tokens: Some(3),
        cache_read_tokens: Some(4),
        cache_write_tokens: Some(5),
        reasoning_tokens: Some(6),
      }),
    ),
    Chunk(
      1023,
      Finish(
        @llm.Aborted(failure),
        Some({ response: "{\"id\":1}", blocks: Some(["{\"a\":1}"]), }),
      ),
    ),
    Chunk(1024, ReasoningDelta(2, "r")),
    Chunk(1025, TextDelta(2, "t")),
    Chunk(
      1026,
      ToolCallDelta(3, @llm.tool_call_id("call-2"), Some("read"), "{}"),
    ),
  ]
  let data = @session.AssistantMessage({
    turn: 1,
    step: 1,
    message,
    stream,
    usage: Some({
      input_tokens: 1,
      output_tokens: 1,
      total_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
      reasoning_tokens: None,
    }),
    interrupted: true,
  })
  let decoded = ej_round_trip(ej_event(0, data))
  assert_eq(decoded.data, data)
  assert_eq(
    ej_round_trip(
      ej_event(0, @session.AssistantAttempt({ turn: 1, step: 1, stream, })),
    ).data,
    @session.AssistantAttempt({ turn: 1, step: 1, stream, }),
  )
}

///|
test "round-trips tool calls and results" {
  let call = @session.ToolCall({
    turn: 1,
    step: 1,
    call_id: @llm.tool_call_id("call-1"),
    name: "read",
    arguments: "{\"path\":\"a\"}",
  })
  assert_eq(ej_round_trip(ej_event(0, call)).data, call)
  let message : @llm.Message = {
    id: @llm.message_id("result"),
    role: Tool,
    content: [@llm.Text({ text: "done", })],
    source: @llm.Tool(@llm.tool_call_id("call-1")),
    tool_call_id: Some(@llm.tool_call_id("call-1")),
    is_error: Some(true),
  }
  let data = @session.ToolResult({
    turn: 1,
    step: 1,
    message,
    error: Some({
      name: "ToolNotStartedError",
      code: "TOOL_NOT_STARTED",
      reason: Some("interrupted"),
    }),
    meta: Some(Json::object({ "diff": Json::string("+1") })),
  })
  assert_eq(ej_round_trip(ej_event(0, data)).data, data)
}

///|
test "round-trips request metadata" {
  let header : @session.EpochHeader = {
    config: {
      provider: "mock",
      model: "mock",
      reasoning_effort: Some(@llm.reasoning_effort_id("high")),
      temperature: Some(0.5),
      max_tokens: Some(1024),
      stop: Some(["END"]),
    },
    adapter_defaults: Some({ reasoning_effort: true, max_tokens: false, }),
    tools: Some([
      {
        defer_loading: true,
        name: "bash",
        description: "run",
        parameters: Json::object({ "type": Json::string("object") }),
      },
    ]),
  }
  for
    reason in [
      @session.Initial,
      @session.Resume,
      @session.Change,
      @session.Series,
    ] {
    let data = @session.RequestHeader({ header, reason, starts_series: true, })
    assert_eq(ej_round_trip(ej_event(0, data)).data, data)
  }
  let context : @session.RequestContext = {
    provider: "mock",
    model: "mock",
    context_window: Some(8192),
    system_prompt_update: Some(@llm.InHistory),
  }
  assert_eq(
    ej_round_trip(ej_event(0, @session.RequestContextRecord(context))).data,
    @session.RequestContextRecord(context),
  )
}

///|
test "round-trips seed and inbox events" {
  assert_eq(
    ej_round_trip(ej_event(0, @session.SessionEndSeed({ inherited: true, }))).data,
    @session.SessionEndSeed({ inherited: true, }),
  )
  assert_eq(
    ej_round_trip(ej_event(0, @session.SessionEndSeed({ inherited: false, }))).data,
    @session.SessionEndSeed({ inherited: false, }),
  )
  let spliced = @session.AgentInboxSpliced({
    target: @session.NextStep,
    start: 2,
    removed_count: Some(1),
    inserted: [
      ej_message("queued", @llm.User, @llm.User, [@llm.Text({ text: "q", })]),
    ],
    canceled: true,
  })
  assert_eq(ej_round_trip(ej_event(0, spliced)).data, spliced)
  let empty = @session.AgentInboxSpliced({
    target: @session.NextTurn,
    start: 0,
    removed_count: None,
    inserted: [],
    canceled: false,
  })
  assert_eq(ej_round_trip(ej_event(0, empty)).data, empty)
}

///|
test "round-trips extensions and their ignorable marker" {
  let data = @session.Extension(
    "session/title",
    Json::object({ "title": Json::string("Example") }),
  )
  let event = { ..ej_event(0, data), ignorable: true, }
  let decoded = ej_round_trip(event)
  assert_eq(decoded.data, data)
  assert_true(decoded.ignorable)
}

///|
test "round-trips surface replacements and source ranges" {
  let data = @session.UserMessage(
    ej_message("input", @llm.User, @llm.User, [@llm.Text({ text: "x", })]),
  )
  let event = {
    ..ej_event(5, data),
    surface_op: Some(Replace(ej_seq(2), ej_seq(4))),
    source_event_seqs: Some([ej_seq(1), ej_seq(2), ej_seq(3), ej_seq(4)]),
  }
  let row = event_to_json(event)
  // Consecutive runs are stored as one `[start, end]` pair.
  match row {
    Object(fields) =>
      assert_eq(
        fields.get("sourceEventSeqs").unwrap_or(Json::null()).stringify(),
        "[[1,4]]",
      )
    _ => abort("row must be an object")
  }
  let decoded = ej_round_trip(event)
  assert_eq(decoded.surface_op, Some(Replace(ej_seq(2), ej_seq(4))))
  assert_eq(
    decoded.source_event_seqs,
    Some([ej_seq(1), ej_seq(2), ej_seq(3), ej_seq(4)]),
  )
}

///|
test "refuses unknown required types and admits ignorable ones" {
  let unknown = Json::object({
    "type": Json::string("campaign/unknown"),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
    "data": Json::object({}),
  })
  assert_true(ej_rejection(unknown).contains("unknown required event type"))
  let ignorable = match unknown {
    Object(fields) => {
      fields["ignorable"] = Json::boolean(true)
      Json::object(fields)
    }
    _ => unknown
  }
  match event_from_json(ignorable) {
    Ok(event) => {
      assert_eq(
        event.data,
        @session.Extension("campaign/unknown", Json::object({})),
      )
      assert_true(event.ignorable)
    }
    Err(error) => abort("ignorable event was refused: " + error)
  }
}

///|
test "admits known but unmodelled vocabulary as extensions" {
  let row = Json::object({
    "type": Json::string("session/title"),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
    "data": Json::object({ "title": Json::string("Example") }),
  })
  match event_from_json(row) {
    Ok(event) =>
      assert_eq(
        event.data,
        @session.Extension(
          "session/title",
          Json::object({ "title": Json::string("Example") }),
        ),
      )
    Err(error) => abort("known vocabulary was refused: " + error)
  }
}

///|
test "refuses malformed envelopes" {
  for
    row in [
      Json::null(),
      Json::object({
        "type": Json::string("turn/start"),
        "seq": Json::number(-1.0),
        "time": Json::number(1.0),
        "data": Json::object({ "turn": Json::number(1.0) }),
      }),
      Json::object({
        "type": Json::string("user/message"),
        "seq": Json::number(1.0),
        "time": Json::number(1.0),
        // No surfaceOp on a surface-eligible type.
        "data": Json::object({}),
      }),
      Json::object({
        "type": Json::string("turn/start"),
        "seq": Json::number(0.0),
        "time": Json::number(1.0),
        "data": Json::object({ "turn": Json::number(1.0) }),
        "ignorable": Json::boolean(false),
      }),
    ] {
    assert_true(ej_rejection(row) != "accepted")
  }
}
