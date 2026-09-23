// Blackbox tests for canonical event envelopes and event-local surface
// metadata — the `surface` / `header` part of
// `packages/core/session/tests/canonical-envelopes.spec.ts`.
//
// The spec drives five entry paths (append / seed / restore / adopt / snapshot)
// against one table of payloads. Two of those paths — `adoptSessionEvent` and
// `snapshotSessionEvent` — belong to `index.ts`, a later stage, and `Session`
// seeding belongs to the same file; what the port can exercise at this stage is
// the payload validation itself, which is what the table is built from.
//
// Unrepresentable rejections (declared in `surface.mbt`'s header) are not
// asserted here: `data must be an object`, `header must be an object`, and
// `must omit header.system`, plus the `invalidOps` key-shape table, all
// describe payloads a typed `SessionEventData` / `SurfaceOp` cannot hold.

///|
/// The spec's `toolData(isError)`.
fn tool_data(is_error : Bool) -> @session.ToolResultData {
  {
    turn: 1,
    step: 1,
    message: tool_result_message("m", "tool", "", is_error),
    error: None,
    meta: None,
  }
}

///|
/// The spec's `failure` fixture.
fn failure() -> @session.ToolErrorInfo {
  { name: "ToolError", code: "FAILED", reason: None, }
}

///|
/// One log-only event payload by its type name. Types the port models get their
/// typed variant; the rest — the spec's `session/title` and
/// `tool/ptc-dispatch`, declared by other packages — arrive as extensions.
fn log_only_data(type_name : String) -> @session.SessionEventData {
  match type_name {
    "turn/start" => @session.TurnStart({ turn: 1, })
    "assistant/attempt" =>
      @session.AssistantAttempt({ turn: 1, step: 1, stream: [], })
    "request/context" =>
      @session.RequestContextRecord({
        provider: "provider",
        model: "model",
        context_window: None,
        system_prompt_update: None,
      })
    _ =>
      @session.Extension(type_name, Json::object({ "turn": Json::number(1.0) }))
  }
}

///|
test "rejects an empty optional request field with a located error (canonical-envelopes.spec.ts:64)" {
  let subject = "session event at seq 0"
  let empty_tools = request_header_event(
    0,
    { ..header(config()), tools: Some([]), },
    @session.RequestHeaderReason::Initial,
  )
  let message = data_rejection(empty_tools, subject)
  assert_true(message.contains("must omit empty tools"))
  assert_true(message.contains("seq 0"))

  let empty_defaults = request_header_event(
    0,
    {
      ..header(config()),
      adapter_defaults: Some({ reasoning_effort: false, max_tokens: false, }),
    },
    @session.RequestHeaderReason::Initial,
  )
  let message = data_rejection(empty_defaults, subject)
  assert_true(message.contains("must omit empty adapterDefaults"))
  assert_true(message.contains("seq 0"))
}

///|
test "rejects failure metadata on a result the block reports as successful (canonical-envelopes.spec.ts:74)" {
  let subject = "session event at seq 0"
  let contradictory = event(
    0,
    @session.ToolResult({ ..tool_data(false), error: Some(failure()), }),
  )
  let message = data_rejection(contradictory, subject)
  assert_true(
    message.contains("error requires message content[0].isError === true"),
  )
  assert_true(message.contains("seq 0"))
}

///|
test "rejects failure metadata on a malformed or missing result message (canonical-envelopes.spec.ts:75)" {
  let subject = "session event at seq 0"
  // A result whose message carries no tool-result block at all: the failure
  // identity has nothing that could report it.
  let message_without_block = event(
    0,
    @session.ToolResult({
      turn: 1,
      step: 1,
      message: user_message("m", "not a result"),
      error: Some(failure()),
      meta: None,
    }),
  )
  assert_true(
    data_rejection(message_without_block, subject).contains("error requires"),
  )
}

///|
test "accepts absent optional fields, nonempty fields, and optional failure identity (canonical-envelopes.spec.ts:96)" {
  let subject = "session event at seq 0"
  let accepted : Array[@session.SessionEvent] = [
    request_header_event(
      0,
      { ..header(config()), tools: Some([tool("tool")]), },
      @session.RequestHeaderReason::Initial,
    ),
    request_header_event(
      0,
      {
        ..header(config()),
        adapter_defaults: Some({ reasoning_effort: false, max_tokens: true, }),
      },
      @session.RequestHeaderReason::Initial,
    ),
    event(0, @session.ToolResult(tool_data(false))),
    event(0, @session.ToolResult(tool_data(true))),
    event(
      0,
      @session.ToolResult({ ..tool_data(true), error: Some(failure()), }),
    ),
  ]
  // A log-only event has nothing to validate and is accepted.
  accepted.push(turn_start_event(0))
  for accepted in accepted {
    match @session.validate_session_event_data(accepted, subject) {
      Ok(_) => ()
      Err(error) =>
        fail("expected an accepted envelope, got \{error.message()}")
    }
  }
}

///|
test "rejects failure metadata on a result whose message carries no block (canonical-envelopes.spec.ts:75)" {
  let subject = "session event at seq 0"
  let empty_message = event(
    0,
    @session.ToolResult({
      turn: 1,
      step: 1,
      message: @llm.create_user_message(
        id=@llm.message_id("m"),
        content=[],
        source=@llm.MessageSource::User,
      ),
      error: Some(failure()),
      meta: None,
    }),
  )
  assert_true(data_rejection(empty_message, subject).contains("error requires"))
}

///|
test "requires markers and forbids non-surface and assistant source-event references (canonical-envelopes.spec.ts:255)" {
  // A surface-eligible type with no marker at all.
  assert_true(
    fold_rejection([markerless_user_event()]).contains(
      "requires a surfaceOp marker",
    ),
  )
  // A log-only type carrying either kind of surface metadata.
  let boundary_with_op : @session.SessionEvent = {
    ..turn_start_event(0),
    surface_op: Some(@session.Append),
  }
  assert_true(
    fold_rejection([boundary_with_op]).contains("not surface-eligible"),
  )
  let boundary_with_sources : @session.SessionEvent = {
    ..turn_start_event(0),
    source_event_seqs: Some([seq(0)]),
  }
  assert_true(
    fold_rejection([boundary_with_sources]).contains("not surface-eligible"),
  )
  // An assistant message embeds its provider stream instead.
  let assistant = assistant_event(0, "", source_event_seqs=[0])
  assert_true(
    fold_rejection([assistant]).contains("cannot carry sourceEventSeqs"),
  )
}

///|
test "retains opaque ignorable metadata without deriving messages (canonical-envelopes.spec.ts:272)" {
  let types = [
    "extension/event", "tool/code-dispatch", "tool/code-dispatch-start",
  ]
  for type_name in types {
    // Unknown to this build AND marked ignorable: the opaque surface metadata is
    // retained rather than rejected, and the event changes nothing.
    let retained : @session.SessionEvent = {
      seq: seq(0),
      time: 1,
      data: @session.Extension(
        type_name,
        Json::object({
          "nested": Json::object({ "retained": Json::string("yes") }),
        }),
      ),
      ignorable: true,
      surface_op: Some(@session.Append),
      source_event_seqs: Some([seq(0)]),
    }
    let result = folded([retained])
    assert_eq(result.nodes, seqs([]))
    let none : Array[@llm.Message] = []
    assert_eq(fold_messages([retained], result), none)
    // The metadata itself survives on the record.
    assert_true(retained.surface_op is Some(@session.Append))
    assert_true(retained.source_event_seqs is Some(_))
  }
}

///|
test "rejects known log-only metadata even when ignorable (canonical-envelopes.spec.ts:287)" {
  let types = [
    "turn/start", "assistant/attempt", "request/context", "session/title", "tool/ptc-dispatch",
  ]
  for type_name in types {
    let with_op = event(
      0,
      log_only_data(type_name),
      op=@session.Append,
      ignorable=true,
    )
    assert_true(
      fold_rejection([with_op]).contains(
        "not surface-eligible and cannot carry surfaceOp",
      ),
    )
    let with_sources = event(
      0,
      log_only_data(type_name),
      source_event_seqs=[0],
      ignorable=true,
    )
    assert_true(
      fold_rejection([with_sources]).contains(
        "not surface-eligible and cannot carry sourceEventSeqs",
      ),
    )
  }
}

///|
test "requires system placement and preserves system data on head replacements (canonical-envelopes.spec.ts:296)" {
  let events = [
    system_event(0, "head"),
    system_event(1, "next", op=replace(0, 0), source_event_seqs=[0]),
  ]
  let result = folded(events)
  assert_eq(result.nodes, seqs([1]))
  let messages = fold_messages(events, result)
  assert_eq(messages.length(), 1)
  assert_eq(messages[0].role, @llm.Role::System)
  assert_eq(messages[0].content, [text("next")])
  // A head replacement still needs its marker like any other surface event.
  let markerless : @session.SessionEvent = {
    ..system_event(0, "head"),
    surface_op: None,
  }
  assert_true(
    fold_rejection([markerless]).contains("requires a surfaceOp marker"),
  )
}

///|
test "rejects current or future replacement endpoints (canonical-envelopes.spec.ts:310)" {
  // The start endpoint names the event itself.
  let self_endpoint = user_event(1, op=replace(1, 0), source_event_seqs=[1, 0])
  assert_true(
    metadata_rejection(self_endpoint).contains("must reference earlier events"),
  )
  // The end endpoint names a future event.
  let future_endpoint = user_event(1, op=replace(2, 0), source_event_seqs=[2, 0])
  assert_true(
    metadata_rejection(future_endpoint).contains(
      "must reference earlier events",
    ),
  )
}

///|
test "validates only local metadata, not referenced history or endpoint order (canonical-envelopes.spec.ts:316)" {
  // A start endpoint after the end endpoint is locally fine: order is a
  // property of the surface, which this validator does not see.
  let event = user_event(12, op=replace(11, 4), source_event_seqs=[11, 4])
  match @session.validate_surface_metadata(event) {
    Ok(op) => assert_eq(op, Some(replace(11, 4)))
    Err(error) =>
      fail("expected the local metadata to validate, got \{error.message()}")
  }
  // A fold over a contiguous log still rejects a reversed range, because the
  // order check needs the surface this validator does not see.
  let events = [
    user_event(0),
    user_event(1),
    replacement_event(2, "x", op=replace(1, 0), source_event_seqs=[1, 0]),
  ]
  assert_true(fold_rejection(events).contains("is after end seq 0"))
}
