// Blackbox tests for released v3 admission and the protected system head.
// Behavior cases mirror
// `packages/session/session-format-v2-to-v3/tests/admission.spec.ts` (139
// lines) and the v3 structural/payload cases those specs assert.

///|
/// One logical v3 header.
fn admission_header() -> @session_format.SessionFormatHeader {
  {
    version: 3,
    id: "admission",
    created_at: 1,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: 0,
    agent_preset: None,
  }
}

///|
/// One log-only event.
fn log_event(
  type_name : String,
  seq : Int,
  data : Json,
) -> @session_format.SessionFormatEvent {
  {
    type_: type_name,
    seq,
    time: 1,
    data,
    ignorable: false,
    source_event_seqs: None,
    surface_op: None,
  }
}

///|
/// One surface event carrying an explicit marker.
fn surface_event(
  type_name : String,
  seq : Int,
  data : Json,
  surface_op : @session_format.SessionFormatSurfaceOp,
) -> @session_format.SessionFormatEvent {
  {
    type_: type_name,
    seq,
    time: 1,
    data,
    ignorable: false,
    source_event_seqs: None,
    surface_op: Some(surface_op),
  }
}

///|
/// A well-formed user message payload.
fn user_data() -> Json {
  Json::object({
    "id": Json::string("user"),
    "role": Json::string("user"),
    "content": Json::array([
      Json::object({
        "type": Json::string("text"),
        "text": Json::string("input"),
      }),
    ]),
    "source": Json::object({ "kind": Json::string("user") }),
  })
}

///|
/// A well-formed system message payload for one open step.
fn system_data(turn : Int, step : Int) -> Json {
  Json::object({
    "turn": Json::number(turn.to_double()),
    "step": Json::number(step.to_double()),
    "message": Json::object({
      "id": Json::string("system-" + turn.to_string() + "-" + step.to_string()),
      "role": Json::string("system"),
      "source": Json::object({
        "kind": Json::string("plugin"),
        "plugin": Json::string("context"),
      }),
      "content": Json::array([
        Json::object({
          "type": Json::string("text"),
          "text": Json::string("context"),
        }),
      ]),
    }),
  })
}

///|
/// A well-formed tool result payload.
fn tool_result_data(error_metadata : Bool, content_is_error : Bool) -> Json {
  let fields : Map[String, Json] = {
    "turn": Json::number(1.0),
    "step": Json::number(1.0),
    "message": Json::object({
      "id": Json::string("result"),
      "role": Json::string("user"),
      "source": Json::object({
        "kind": Json::string("tool"),
        "callId": Json::string("call"),
      }),
      "content": Json::array([
        Json::object({
          "type": Json::string("tool-result"),
          "toolCallId": Json::string("call"),
          "isError": Json::boolean(content_is_error),
          "content": Json::array([
            Json::object({
              "type": Json::string("text"),
              "text": Json::string("result"),
            }),
          ]),
        }),
      ]),
    }),
  }
  if error_metadata {
    fields["error"] = Json::object({
      "name": Json::string("ToolError"),
      "code": Json::string("TOOL_ERROR"),
    })
  }
  Json::object(fields)
}

///|
/// The diagnostic text of an event admission failure, or an empty string.
fn event_error(event : @session_format.SessionFormatEvent) -> String {
  match @session_format.assert_v3_event(event) {
    Ok(_) => ""
    Err(error) => error.message()
  }
}

///|
/// The diagnostic text of a payload failure, or an empty string.
fn payload_error(event : @session_format.SessionFormatEvent) -> String {
  match @session_format.assert_event_payload(event) {
    Ok(_) => ""
    Err(error) => error.message()
  }
}

///|
/// The diagnostic text of an artifact restore failure, or an empty string.
fn restore_error(artifact : @session_format.SessionFormatArtifact) -> String {
  match @session_format.restore_released_v3_artifact(artifact) {
    Ok(_) => ""
    Err(error) => error.message()
  }
}

///|
/// One artifact over dense events.
fn artifact_of(
  events : Array[@session_format.SessionFormatEvent],
) -> @session_format.SessionFormatArtifact {
  { header: admission_header(), inherited_event_count: 0, events, }
}

///|
/// The opening pair every relationship case needs.
fn opening() -> Array[@session_format.SessionFormatEvent] {
  [
    log_event("turn/start", 0, Json::object({ "turn": Json::number(1.0) })),
    log_event(
      "step/start",
      1,
      Json::object({ "turn": Json::number(1.0), "step": Json::number(1.0) }),
    ),
  ]
}

// ---------------------------------------------------------------------------
// Header

///|
test "checks the native metadata version before applying released header validation (admission.spec.ts:63)" {
  let version_two : @session_format.SessionFormatHeader = {
    version: 2,
    id: "admission",
    created_at: 1,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: 0,
    agent_preset: None,
  }
  match @session_format.assert_released_v3_header(version_two) {
    Ok(_) => abort("expected a format v3 header refusal")
    Err(error) => assert_true(error.message().contains("format v3 header"))
  }
  let relative : @session_format.SessionFormatHeader = {
    version: 3,
    id: "admission",
    created_at: 1,
    cwd: Some("relative"),
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: 0,
    agent_preset: None,
  }
  match @session_format.assert_released_v3_header(relative) {
    Ok(_) => abort("expected a relative cwd refusal")
    Err(error) => assert_true(error.message().contains("cwd must be absolute"))
  }
  let bad_origin : @session_format.SessionFormatHeader = {
    version: 3,
    id: "admission",
    created_at: 1,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: Some("user"),
    delegation_depth: 0,
    agent_preset: None,
  }
  match @session_format.assert_released_v3_header(bad_origin) {
    Ok(_) => abort("expected an origin refusal")
    Err(error) => assert_true(error.message().contains("origin must be"))
  }
}

// ---------------------------------------------------------------------------
// Envelope admission

///|
test "requires a surface marker and earlier replacement endpoints (payload.ts:333)" {
  let marker_less = log_event("user/message", 3, user_data())
  assert_true(event_error(marker_less).contains("requires a surfaceOp marker"))
  let too_late = surface_event(
    "user/message",
    3,
    user_data(),
    @session_format.Replace(start_seq=3, end_seq=3),
  )
  assert_true(event_error(too_late).contains("reference earlier events"))
  let ok = surface_event(
    "user/message",
    3,
    user_data(),
    @session_format.Replace(start_seq=1, end_seq=2),
  )
  assert_eq(event_error(ok), "")
}

///|
test "refuses assistant source-event references and malformed reference lists (payload.ts:365)" {
  let assistant = surface_event(
    "assistant/message",
    2,
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "stream": Json::array([]),
      "message": Json::object({
        "id": Json::string("assistant"),
        "role": Json::string("assistant"),
        "source": Json::object({
          "kind": Json::string("model"),
          "provider": Json::string("mock"),
          "model": Json::string("mock"),
        }),
        "content": Json::array([]),
      }),
    }),
    @session_format.Append,
  )
  let embedded : @session_format.SessionFormatEvent = {
    ..assistant,
    source_event_seqs: Some([0]),
  }
  assert_true(event_error(embedded).contains("embeds its stream"))
  let empty : @session_format.SessionFormatEvent = {
    ..surface_event("user/message", 3, user_data(), @session_format.Append),
    source_event_seqs: Some([]),
  }
  assert_true(event_error(empty).contains("must be a non-empty array"))
  let duplicate : @session_format.SessionFormatEvent = {
    ..surface_event("user/message", 3, user_data(), @session_format.Append),
    source_event_seqs: Some([1, 1]),
  }
  assert_true(event_error(duplicate).contains("unique earlier seqs"))
  let descending : @session_format.SessionFormatEvent = {
    ..surface_event("user/message", 3, user_data(), @session_format.Append),
    source_event_seqs: Some([2, 1]),
  }
  assert_true(event_error(descending).contains("strictly increasing"))
  let at_event : @session_format.SessionFormatEvent = {
    ..surface_event("user/message", 3, user_data(), @session_format.Append),
    source_event_seqs: Some([3]),
  }
  assert_true(event_error(at_event).contains("unique earlier seqs"))
}

///|
test "refuses obsolete required PTC tags and admits ignorable ones (validation.ts:97)" {
  let obsolete = log_event(
    "tool/code-dispatch",
    0,
    Json::object({ "rootCallId": Json::string("root") }),
  )
  match @session_format.assert_v3_event_admission(obsolete) {
    Ok(_) => abort("expected an unsupported refusal")
    Err(error) => assert_true(error.message().contains("unknown event type"))
  }
  let ignorable : @session_format.SessionFormatEvent = {
    ..obsolete,
    ignorable: true,
  }
  assert_true(
    match @session_format.assert_v3_event_admission(ignorable) {
      Ok(_) => true
      Err(_) => false
    },
  )
}

// ---------------------------------------------------------------------------
// Structural payloads

///|
test "rejects retired request-header system members (payload.ts:281)" {
  let row = Json::object({
    "type": Json::string("request/header"),
    "seq": Json::number(0.0),
    "time": Json::number(0.0),
    "data": Json::object({
      "reason": Json::string("initial"),
      "header": Json::object({
        "config": Json::object({}),
        "system": Json::string("retired"),
      }),
    }),
  })
  match @session_format.assert_v3_structural_row(row) {
    Ok(_) => abort("expected a retired system refusal")
    Err(error) => assert_true(error.message().contains("retired header.system"))
  }
}

///|
test "validates system message structure (payload.ts:301)" {
  let valid = surface_event(
    "system/message",
    2,
    system_data(1, 1),
    @session_format.Append,
  )
  assert_eq(event_error(valid), "")

  let zero_step = surface_event(
    "system/message",
    2,
    system_data(1, 0),
    @session_format.Append,
  )
  assert_true(event_error(zero_step).contains("must be positive"))

  let wrong_role = surface_event(
    "system/message",
    2,
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("system"),
        "role": Json::string("user"),
        "source": Json::object({
          "kind": Json::string("plugin"),
          "plugin": Json::string("context"),
        }),
        "content": Json::array([]),
      }),
    }),
    @session_format.Append,
  )
  assert_true(event_error(wrong_role).contains("system role"))

  let missing_plugin = surface_event(
    "system/message",
    2,
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("system"),
        "role": Json::string("system"),
        "source": Json::object({ "kind": Json::string("plugin") }),
        "content": Json::array([]),
      }),
    }),
    @session_format.Append,
  )
  assert_true(event_error(missing_plugin).contains("plugin source"))
}

///|
test "refuses empty optional request-header fields (payload.ts:377)" {
  let empty_tools = log_event(
    "request/header",
    0,
    Json::object({
      "reason": Json::string("initial"),
      "header": Json::object({
        "config": Json::object({}),
        "tools": Json::array([]),
      }),
    }),
  )
  assert_true(event_error(empty_tools).contains("must be omitted"))
  let empty_defaults = log_event(
    "request/header",
    0,
    Json::object({
      "reason": Json::string("initial"),
      "header": Json::object({
        "config": Json::object({}),
        "adapterDefaults": Json::object({}),
      }),
    }),
  )
  assert_true(event_error(empty_defaults).contains("must be omitted"))
}

///|
test "refuses error metadata on a non-error tool result (payload.ts:377)" {
  let inconsistent = surface_event(
    "tool/result",
    2,
    tool_result_data(true, false),
    @session_format.Append,
  )
  assert_true(event_error(inconsistent).contains("non-error tool result"))
  let consistent = surface_event(
    "tool/result",
    2,
    tool_result_data(true, true),
    @session_format.Append,
  )
  assert_eq(event_error(consistent), "")
}

// ---------------------------------------------------------------------------
// Content and source admission

///|
test "classifies message content blocks (payload.ts:191)" {
  let unknown = surface_event(
    "user/message",
    1,
    Json::object({
      "id": Json::string("user"),
      "role": Json::string("user"),
      "content": Json::array([
        Json::object({ "type": Json::string("future-block") }),
      ]),
      "source": Json::object({ "kind": Json::string("user") }),
    }),
    @session_format.Append,
  )
  assert_true(payload_error(unknown).contains("unclassified message content"))
  match @session_format.assert_event_payload(unknown) {
    Ok(_) => abort("expected an unsupported content kind")
    Err(error) =>
      match error {
        @session_format.Unsupported(_) => ()
        @session_format.Invalid(_) => abort("expected Unsupported")
      }
  }
  let nested = surface_event(
    "tool/result",
    1,
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("result"),
        "role": Json::string("user"),
        "source": Json::object({
          "kind": Json::string("tool"),
          "callId": Json::string("call"),
        }),
        "content": Json::array([
          Json::object({
            "type": Json::string("tool-result"),
            "toolCallId": Json::string("call"),
            "content": Json::array([
              Json::object({ "type": Json::string("future-block") }),
            ]),
          }),
        ]),
      }),
    }),
    @session_format.Append,
  )
  assert_true(payload_error(nested).contains("unclassified message content"))
}

///|
test "rejects malformed audited file metadata (admission.spec.ts:96)" {
  let attachments : Array[Json] = [
    Json::object({
      "attachmentId": Json::string(""),
      "name": Json::string("file"),
      "bytes": Json::number(1.0),
    }),
    Json::object({
      "attachmentId": Json::number(1.0),
      "name": Json::string("file"),
      "bytes": Json::number(1.0),
    }),
    Json::object({
      "attachmentId": Json::string("sha256:abc"),
      "name": Json::boolean(false),
      "bytes": Json::number(1.0),
    }),
  ]
  for attachment in attachments {
    let event = surface_event(
      "user/message",
      1,
      Json::object({
        "id": Json::string("user"),
        "role": Json::string("user"),
        "content": Json::array([
          Json::object({
            "type": Json::string("file"),
            "attachment": attachment,
          }),
        ]),
        "source": Json::object({ "kind": Json::string("user") }),
      }),
      @session_format.Append,
    )
    assert_true(payload_error(event).contains("file attachment"))
  }
  let valid = surface_event(
    "user/message",
    1,
    Json::object({
      "id": Json::string("user"),
      "role": Json::string("user"),
      "content": Json::array([
        Json::object({
          "type": Json::string("file"),
          "attachment": Json::object({
            "attachmentId": Json::string("sha256:abc"),
            "name": Json::string("file"),
            "bytes": Json::number(1.0),
          }),
        }),
      ]),
      "source": Json::object({ "kind": Json::string("user") }),
    }),
    @session_format.Append,
  )
  assert_eq(payload_error(valid), "")
}

///|
test "classifies message sources and the agent-message relay shape (payload.ts:126)" {
  let unknown_source = surface_event(
    "user/message",
    1,
    Json::object({
      "id": Json::string("user"),
      "role": Json::string("user"),
      "content": Json::array([]),
      "source": Json::object({ "kind": Json::string("custom-source") }),
    }),
    @session_format.Append,
  )
  assert_true(
    payload_error(unknown_source).contains("unclassified message source"),
  )
  let non_relay = surface_event(
    "user/message",
    1,
    Json::object({
      "id": Json::string("user"),
      "role": Json::string("user"),
      "content": Json::array([]),
      "source": Json::object({
        "kind": Json::string("agent-message"),
        "form": Json::string("direct"),
        "senderSessionId": Json::string("parent"),
      }),
    }),
    @session_format.Append,
  )
  assert_true(payload_error(non_relay).contains("requires relay form"))
  let relay = surface_event(
    "user/message",
    1,
    Json::object({
      "id": Json::string("user"),
      "role": Json::string("user"),
      "content": Json::array([]),
      "source": Json::object({
        "kind": Json::string("agent-message"),
        "form": Json::string("relay"),
        "senderSessionId": Json::string("parent"),
      }),
    }),
    @session_format.Append,
  )
  assert_eq(payload_error(relay), "")
}

// ---------------------------------------------------------------------------
// Protected system head

///|
test "refuses appending system context after history with no protected head (admission.spec.ts:84)" {
  let events = opening()
  events.push(
    surface_event("user/message", 2, user_data(), @session_format.Append),
  )
  events.push(
    surface_event(
      "system/message",
      3,
      system_data(1, 1),
      @session_format.Append,
    ),
  )
  assert_true(restore_error(artifact_of(events)).contains("protected first"))
}

///|
test "rejects ordinary replacements that consume the protected head (admission.spec.ts:88)" {
  let events = opening()
  events.push(
    surface_event(
      "system/message",
      2,
      system_data(1, 1),
      @session_format.Append,
    ),
  )
  events.push(
    surface_event(
      "user/message",
      3,
      user_data(),
      @session_format.Replace(start_seq=2, end_seq=2),
    ),
  )
  assert_true(restore_error(artifact_of(events)).contains("protected"))
}

///|
test "keeps the system head through exact replacement and refuses partial overlap (admission.spec.ts:84)" {
  let events = opening()
  events.push(
    surface_event(
      "system/message",
      2,
      system_data(1, 1),
      @session_format.Append,
    ),
  )
  events.push(
    surface_event(
      "system/message",
      3,
      system_data(1, 1),
      @session_format.Replace(start_seq=2, end_seq=2),
    ),
  )
  let artifact = artifact_of(events)
  match @session_format.restore_released_v3_artifact(artifact) {
    Ok(restored) => assert_eq(restored, artifact)
    Err(error) => abort(error.message())
  }
  events.push(
    surface_event(
      "system/message",
      4,
      system_data(1, 1),
      @session_format.Replace(start_seq=2, end_seq=3),
    ),
  )
  assert_true(
    restore_error(artifact_of(events)).contains(
      "replace exactly the current system head",
    ),
  )
}

///|
test "refuses system messages outside an open step (validation.ts:32)" {
  let events : Array[@session_format.SessionFormatEvent] = []
  events.push(
    log_event("turn/start", 0, Json::object({ "turn": Json::number(1.0) })),
  )
  events.push(
    surface_event(
      "system/message",
      1,
      system_data(1, 1),
      @session_format.Append,
    ),
  )
  assert_true(restore_error(artifact_of(events)).contains("open step"))
  let closed = opening()
  closed.push(
    log_event(
      "step/end",
      2,
      Json::object({ "turn": Json::number(1.0), "step": Json::number(1.0) }),
    ),
  )
  closed.push(
    surface_event(
      "system/message",
      3,
      system_data(1, 1),
      @session_format.Append,
    ),
  )
  assert_true(restore_error(artifact_of(closed)).contains("open step"))
}

///|
test "refuses compaction shadows over the protected head (validation.ts:32)" {
  let events = opening()
  events.push(
    surface_event(
      "system/message",
      2,
      system_data(1, 1),
      @session_format.Append,
    ),
  )
  events.push(
    log_event(
      "compaction/prune",
      3,
      Json::object({
        "shadowedRange": Json::object({
          "start": Json::number(2.0),
          "end": Json::number(2.0),
        }),
        "shadowedSeqs": Json::array([Json::number(2.0)]),
        "shadowedTokenCount": Json::number(10.0),
      }),
    ),
  )
  assert_true(
    restore_error(artifact_of(events)).contains(
      "compaction cannot shadow the protected system head",
    ),
  )
}
