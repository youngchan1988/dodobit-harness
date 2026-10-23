// Black-box end-to-end tests: released v3 rows → v4 artifact → typed
// `SessionEvent`s → a restored `Session`.
//
// Source: `packages/session/session-format-v3-to-v4/tests/canonical.spec.ts`
// (111 lines) and the corpus round-trip shape of `corpus.spec.ts`. The TS
// suite finishes at `restore.finish()`; this port continues through
// `event_from_json` and `Session::from_restore`, which is the stage's own
// acceptance criterion.

///|
/// The released v3 physical header of the fixture.
fn e2e_header() -> Json {
  Json::object({
    "type": Json::string("session"),
    "version": Json::number(3.0),
    "id": Json::string("e2e"),
    "createdAt": Json::number(1.0),
    "isSeeded": Json::boolean(false),
    "delegationDepth": Json::number(0.0),
  })
}

///|
/// One released v3 row.
fn e2e_row(type_name : String, seq : Int, data : Json) -> Json {
  Json::object({
    "type": Json::string(type_name),
    "seq": Json::number(seq.to_double()),
    "time": Json::number((seq + 1).to_double()),
    "data": data,
  })
}

///|
/// One released v3 row with a surface transition.
fn e2e_surface_row(
  type_name : String,
  seq : Int,
  data : Json,
  surface_op : Json,
) -> Json {
  match e2e_row(type_name, seq, data) {
    Object(fields) => {
      fields["surfaceOp"] = surface_op
      Json::object(fields)
    }
    _ => e2e_row(type_name, seq, data)
  }
}

///|
/// One released v3 user message.
fn e2e_user(seq : Int, id : String) -> Json {
  e2e_surface_row(
    "user/message",
    seq,
    Json::object({
      "id": Json::string(id),
      "role": Json::string("user"),
      "source": Json::object({ "kind": Json::string("user") }),
      "content": Json::array([
        Json::object({
          "type": Json::string("text"),
          "text": Json::string("hello"),
        }),
      ]),
    }),
    Json::string("append"),
  )
}

///|
/// One released v3 assistant message advertising one tool call.
fn e2e_assistant(seq : Int) -> Json {
  e2e_surface_row(
    "assistant/message",
    seq,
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
        "content": Json::array([
          Json::object({
            "type": Json::string("text"),
            "text": Json::string("calling"),
          }),
          Json::object({
            "type": Json::string("tool-call"),
            "id": Json::string("call-1"),
            "name": Json::string("bash"),
            "arguments": Json::string("{}"),
          }),
        ]),
      }),
    }),
    Json::string("append"),
  )
}

///|
/// One released v3 tool result, still in its wrapper representation.
fn e2e_result(seq : Int) -> Json {
  e2e_surface_row(
    "tool/result",
    seq,
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("tool-1"),
        "role": Json::string("user"),
        "source": Json::object({
          "kind": Json::string("tool"),
          "callId": Json::string("call-1"),
        }),
        "content": Json::array([
          Json::object({
            "type": Json::string("tool-result"),
            "toolCallId": Json::string("call-1"),
            "content": Json::array([
              Json::object({
                "type": Json::string("text"),
                "text": Json::string("ok"),
              }),
            ]),
          }),
        ]),
      }),
    }),
    Json::string("append"),
  )
}

///|
/// The released v3 fixture's rows.
fn e2e_rows() -> Array[Json] {
  [
    e2e_row("turn/start", 0, Json::object({ "turn": Json::number(1.0) })),
    e2e_row(
      "step/start",
      1,
      Json::object({ "turn": Json::number(1.0), "step": Json::number(1.0) }),
    ),
    e2e_row(
      "request/header",
      2,
      Json::object({
        "reason": Json::string("initial"),
        "header": Json::object({
          "config": Json::object({
            "provider": Json::string("mock"),
            "model": Json::string("mock"),
          }),
        }),
      }),
    ),
    e2e_user(3, "input"),
    e2e_assistant(4),
    e2e_row(
      "tool/call",
      5,
      Json::object({
        "turn": Json::number(1.0),
        "step": Json::number(1.0),
        "callId": Json::string("call-1"),
        "name": Json::string("bash"),
        "arguments": Json::string("{}"),
      }),
    ),
    e2e_result(6),
    e2e_row(
      "step/end",
      7,
      Json::object({ "turn": Json::number(1.0), "step": Json::number(1.0) }),
    ),
    e2e_row(
      "turn/end",
      8,
      Json::object({
        "turn": Json::number(1.0),
        "reason": Json::object({ "kind": Json::string("completed") }),
      }),
    ),
  ]
}

///|
/// The released v3 artifact of the fixture.
fn e2e_v3_artifact() -> SessionFormatArtifact {
  let known = [
    "turn/start", "step/start", "request/header", "user/message", "assistant/message",
    "tool/call", "tool/result", "step/end", "turn/end",
  ]
  match
    decode_artifact(e2e_header(), e2e_rows(), Strict, known_event_types=known) {
    Ok(artifact) => artifact
    Err(error) => abort("v3 fixture failed: " + error.message())
  }
}

///|
/// The v4 artifact the migration stage produces.
fn e2e_v4_artifact() -> SessionFormatArtifact {
  match migrate_v3_artifact_to_v4(e2e_v3_artifact(), []) {
    Ok(artifact) => artifact
    Err(error) => abort("migration failed: " + error.message())
  }
}

///|
test "migrates a v3 artifact into an admitted v4 artifact" {
  let artifact = e2e_v4_artifact()
  assert_eq(artifact.header.version, 4)
  assert_eq(artifact.events.length(), 9)
  // The wrapped tool result became a first-class tool-role message.
  let result = artifact.events[6]
  assert_eq(result.type_, "tool/result")
  match result.data {
    Object(fields) =>
      match fields.get("message") {
        Some(Object(message)) => {
          assert_eq(
            message.get("role").unwrap_or(Json::null()).stringify(),
            "\"tool\"",
          )
          assert_eq(
            message.get("toolCallId").unwrap_or(Json::null()).stringify(),
            "\"call-1\"",
          )
        }
        _ => abort("migrated tool result carries no message")
      }
    _ => abort("migrated tool result data must be an object")
  }
  assert_true(assert_released_v4_artifact(artifact) is Ok(_))
}

///|
test "v4 artifacts survive the row codec and relationship restore" {
  let artifact = e2e_v4_artifact()
  let restored = match
    restore_released_v4_artifact(artifact, v4_known_types()) {
    Ok(restored) => restored
    Err(error) => abort("v4 restore failed: " + error.message())
  }
  // Re-encoding and re-decoding every event is the canonical row round trip.
  let header_row = match
    encode_v4_header(restored.header, restored.inherited_event_count) {
    Ok(row) => row
    Err(_) => abort("header encode failed")
  }
  let decoder = match create_v4_decoder(header_row, Strict) {
    Ok(decoder) => decoder
    Err(error) => abort("decoder creation failed: " + error.message())
  }
  let reencoded : Array[SessionFormatEvent] = []
  for event in restored.events {
    let row = match encode_v4_event(event) {
      Ok(row) => row
      Err(error) => abort("event encode failed: " + error.message())
    }
    match decoder.decode_row(row) {
      Ok(Some(decoded)) => reencoded.push(decoded)
      Ok(None) => abort("event row was dropped")
      Err(error) => abort("event decode failed: " + error.message())
    }
  }
  assert_eq(reencoded.length(), restored.events.length())
  for index, event in restored.events {
    assert_eq(reencoded[index], event)
  }
}

///|
test "decodes a v4 artifact into a restored Session" {
  let artifact = e2e_v4_artifact()
  let events : Array[@session.SessionEvent] = []
  for event in artifact.events {
    let row = match encode_v4_event(event) {
      Ok(row) => row
      Err(error) => abort("event encode failed: " + error.message())
    }
    match @session.event_from_json(row) {
      Ok(decoded) => events.push(decoded)
      Err(error) => abort("event decode failed: " + error)
    }
  }
  let offset = match
    @session.session_log_offset(artifact.inherited_event_count) {
    Ok(offset) => offset
    Err(_) => abort("invalid inherited cut")
  }
  let session = @session.Session::from_restore(
    @session.session_id("e2e"),
    events,
    v4_session_header(artifact),
    offset,
    @session.Detached,
  ) catch {
    _ => abort("Session::from_restore rejected the v4 artifact")
  }
  let messages = session.derive_messages() catch {
    _ => abort("derive_messages rejected the restored surface")
  }
  assert_eq(messages.length(), 3)
  assert_eq(messages[0].role, @llm.User)
  assert_eq(messages[1].role, @llm.Assistant)
  assert_eq(messages[2].role, @llm.Tool)
}

///|
test "event rows round trip field for field" {
  let artifact = e2e_v4_artifact()
  for event in artifact.events {
    let event = match
      restore_released_v4_artifact(
        {
          header: artifact.header,
          inherited_event_count: artifact.inherited_event_count,
          events: [event],
        },
        [event.type_],
      ) {
      Ok(single) => single.events[0]
      Err(_) => event
    }
    let row = match encode_v4_event(event) {
      Ok(row) => row
      Err(error) => abort("event encode failed: " + error.message())
    }
    let session_event = match @session.event_from_json(row) {
      Ok(decoded) => decoded
      Err(error) => abort("event decode failed: " + error)
    }
    assert_eq(@session.event_to_json(session_event), row)
  }
}
