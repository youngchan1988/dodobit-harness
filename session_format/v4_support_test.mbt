// Shared fixtures for the v4 admission, codec, and relationship tests.
//
// The TS suite drives every case through one `reopen` helper: build logical
// rows, encode and decode them through the current codec, finish the artifact,
// then adopt it as a `Session`. The helpers below do the same three steps the
// port's layering splits them into: `v4_artifact` (codec), `v4_restore`
// (admission), and `v4_session` (Session adoption and message derivation).

///|
/// One logical row before seq/time assignment.
fn v4_row(type_name : String, data : Json) -> Json {
  Json::object({ "type": Json::string(type_name), "data": data })
}

///|
/// A logical row with a surface transition.
fn v4_surface_row(type_name : String, data : Json, surface_op : Json) -> Json {
  match v4_row(type_name, data) {
    Object(fields) => {
      fields["surfaceOp"] = surface_op
      Json::object(fields)
    }
    _ => v4_row(type_name, data)
  }
}

///|
/// The minimal v4 logical header.
fn v4_header(seeded : Bool, parent : String?) -> SessionFormatHeader {
  {
    version: 4,
    id: "native-relations",
    created_at: 1,
    cwd: None,
    parent_session: parent,
    is_seeded: seeded,
    origin: None,
    delegation_depth: 0,
    agent_preset: None,
  }
}

///|
/// The physical header image of `v4_header`.
fn v4_header_json(seeded : Bool, parent : String?) -> Json {
  let header = v4_header(seeded, parent)
  let fields : Map[String, Json] = {
    "type": Json::string("session"),
    "version": Json::number(4.0),
    "id": Json::string(header.id),
    "createdAt": Json::number(header.created_at.to_double()),
    "isSeeded": Json::boolean(header.is_seeded),
    "delegationDepth": Json::number(header.delegation_depth.to_double()),
  }
  match header.parent_session {
    Some(parent) => fields["parentSession"] = Json::string(parent)
    None => ()
  }
  Json::object(fields)
}

///|
/// Assign dense `seq`/`time` coordinates to logical rows.
fn v4_numbered(rows : Array[Json]) -> Array[Json] {
  let numbered : Array[Json] = []
  for index, row in rows {
    match row {
      Object(fields) => {
        fields["seq"] = Json::number(index.to_double())
        fields["time"] = Json::number((index + 1).to_double())
        numbered.push(Json::object(fields))
      }
      _ => numbered.push(row)
    }
  }
  numbered
}

///|
/// Encode and decode one artifact through the native v4 codec.
fn v4_artifact(
  rows : Array[Json],
  seeded : Bool,
  parent : String?,
) -> Result[SessionFormatArtifact, String] {
  let decoder = match
    create_v4_decoder(v4_header_json(seeded, parent), Strict) {
    Ok(decoder) => decoder
    Err(error) => return Err(error.message())
  }
  let events : Array[SessionFormatEvent] = []
  for row in v4_numbered(rows) {
    match decoder.decode_row(row) {
      Ok(Some(event)) => events.push(event)
      Ok(None) => ()
      Err(error) => return Err(error.message())
    }
  }
  match decoder.finish() {
    Ok(cut) =>
      Ok({ header: decoder.header(), inherited_event_count: cut, events, })
    Err(error) => Err(error.message())
  }
}

///|
/// Validate one decoded artifact with the native v4 relationship engine.
fn v4_restore(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String],
) -> Result[SessionFormatArtifact, String] {
  match restore_released_v4_artifact(artifact, known_event_types) {
    Ok(artifact) => Ok(artifact)
    Err(error) => Err(error.message())
  }
}

///|
/// The event vocabulary the relationship fixtures use.
fn v4_known_types() -> Array[String] {
  [
    "turn/start", "step/start", "assistant/message", "tool/call", "tool/result",
    "step/end", "turn/end", "user/message", "session/end-seed", "request/header",
    "request/context", "developer/message", "system/message", "assistant/attempt",
    "llm/retry", "llm/retry-started", "session/title", "session/title-llm-request",
    "command/run", "command/done", "compaction/start", "compaction/summary", "compaction/end",
    "compaction/prune", "tool/ptc-dispatch", "tool/ptc-dispatch-start", "subagent/catalog",
    "feedback/record",
  ]
}

///|
/// The header a `Session` adopts from one artifact.
fn v4_session_header(
  artifact : SessionFormatArtifact,
) -> @session.SessionHeader {
  let header = artifact.header
  {
    version: 4,
    id: @session.session_id(header.id),
    created_at: header.created_at.to_int64(),
    cwd: header.cwd,
    parent_session: match header.parent_session {
      Some(parent) => Some(@session.session_id(parent))
      None => None
    },
    is_seeded: header.is_seeded,
    origin: match header.origin {
      Some(_) => Some(@session.Subagent)
      None => None
    },
    delegation_depth: Some(header.delegation_depth),
    agent_preset: header.agent_preset,
  }
}

///|
/// Decode every artifact event into a `SessionEvent` and adopt the result.
fn v4_session(
  artifact : SessionFormatArtifact,
) -> Result[@session.Session, String] {
  let events : Array[@session.SessionEvent] = []
  for event in artifact.events {
    let row = match encode_v4_event(event) {
      Ok(row) => row
      Err(error) => return Err(error.message())
    }
    match @session.event_from_json(row) {
      Ok(event) => events.push(event)
      Err(error) => return Err(error)
    }
  }
  let offset = match
    @session.session_log_offset(artifact.inherited_event_count) {
    Ok(offset) => offset
    Err(error) => return Err(error)
  }
  let session = @session.Session::from_restore(
    @session.session_id(artifact.header.id),
    events,
    v4_session_header(artifact),
    offset,
    @session.Detached,
  ) catch {
    _ => return Err("session adoption rejected the restored artifact")
  }
  Ok(session)
}

///|
/// Decode, validate, and adopt one row list, returning the derived messages.
fn v4_reopen(
  rows : Array[Json],
  seeded : Bool,
  parent : String?,
) -> Result[Array[@llm.Message], String] {
  let artifact = match v4_artifact(rows, seeded, parent) {
    Ok(artifact) => artifact
    Err(error) => return Err(error)
  }
  let artifact = match v4_restore(artifact, v4_known_types()) {
    Ok(artifact) => artifact
    Err(error) => return Err(error)
  }
  let session = match v4_session(artifact) {
    Ok(session) => session
    Err(error) => return Err(error)
  }
  let messages = session.derive_messages() catch {
    _ => return Err("derived messages were rejected")
  }
  Ok(messages)
}

///|
/// Run one fixture and report success without inspecting the messages.
fn v4_accepts(rows : Array[Json], seeded : Bool, parent : String?) -> Bool {
  match v4_reopen(rows, seeded, parent) {
    Ok(_) => true
    Err(_) => false
  }
}

///|
/// Run one fixture and return the rejection text.
fn v4_rejects(rows : Array[Json], seeded : Bool, parent : String?) -> String {
  match v4_reopen(rows, seeded, parent) {
    Ok(_) => "accepted"
    Err(error) => error
  }
}

// ---------------------------------------------------------------------------
// Message and payload fixtures

///|
/// One user-role message with the given producer kind.
fn v4_user(kind : String) -> Json {
  Json::object({
    "id": Json::string("input"),
    "role": Json::string("user"),
    "source": Json::object({ "kind": Json::string(kind) }),
    "content": Json::array([
      Json::object({
        "type": Json::string("text"),
        "text": Json::string("input"),
      }),
    ]),
  })
}

///|
/// One appended user message.
fn v4_input(kind : String) -> Json {
  v4_surface_row("user/message", v4_user(kind), Json::string("append"))
}

///|
/// The turn/step coordinates every fixture uses.
fn v4_step() -> Map[String, Json] {
  { "turn": Json::number(1.0), "step": Json::number(1.0) }
}

///|
/// One advertised tool-call block.
fn v4_call_block() -> Json {
  Json::object({
    "type": Json::string("tool-call"),
    "id": Json::string("call"),
    "name": Json::string("read"),
    "arguments": Json::string("{}"),
  })
}

///|
/// One appended assistant message advertising the fixture tool call.
fn v4_assistant(content? : Array[Json]) -> Json {
  let content = match content {
    Some(content) => content
    None => [v4_call_block()]
  }
  let fields = v4_step()
  fields["stream"] = Json::array([])
  fields["message"] = Json::object({
    "id": Json::string("assistant"),
    "role": Json::string("assistant"),
    "source": Json::object({
      "kind": Json::string("model"),
      "provider": Json::string("mock"),
      "model": Json::string("mock"),
    }),
    "content": Json::array(content),
  })
  v4_surface_row(
    "assistant/message",
    Json::object(fields),
    Json::string("append"),
  )
}

///|
/// One appended tool result for the fixture call.
fn v4_result(id? : String, extra? : Json) -> Json {
  let id = match id {
    Some(id) => id
    None => "call"
  }
  let message : Map[String, Json] = {
    "id": Json::string("result"),
    "role": Json::string("tool"),
    "source": Json::object({
      "kind": Json::string("tool"),
      "callId": Json::string(id),
    }),
    "toolCallId": Json::string(id),
    "content": Json::array([
      Json::object({
        "type": Json::string("text"),
        "text": Json::string("done"),
      }),
    ]),
  }
  match extra {
    Some(Object(extra)) =>
      for key, value in extra {
        message[key] = value
      }
    _ => ()
  }
  let fields = v4_step()
  fields["message"] = Json::object(message)
  v4_surface_row("tool/result", Json::object(fields), Json::string("append"))
}

///|
/// One turn opening with its step.
fn v4_begin() -> Array[Json] {
  [
    v4_row("turn/start", Json::object({ "turn": Json::number(1.0) })),
    v4_row("step/start", Json::object(v4_step())),
  ]
}

///|
/// One turn closing with its step.
fn v4_end() -> Array[Json] {
  [
    v4_row("step/end", Json::object(v4_step())),
    v4_row(
      "turn/end",
      Json::object({
        "turn": Json::number(1.0),
        "reason": Json::object({ "kind": Json::string("completed") }),
      }),
    ),
  ]
}

///|
/// One tool call for the advertised fixture call.
fn v4_tool_call() -> Json {
  let fields = v4_step()
  fields["callId"] = Json::string("call")
  fields["name"] = Json::string("read")
  fields["arguments"] = Json::string("{}")
  v4_row("tool/call", Json::object(fields))
}

///|
/// One request header naming the fixture provider.
fn v4_request() -> Json {
  v4_row(
    "request/header",
    Json::object({
      "reason": Json::string("initial"),
      "header": Json::object({
        "config": Json::object({
          "provider": Json::string("mock"),
          "model": Json::string("mock"),
        }),
      }),
    }),
  )
}

///|
/// Append to an array without mutating the source.
fn v4_concat(left : Array[Json], right : Array[Json]) -> Array[Json] {
  let joined : Array[Json] = []
  for value in left {
    joined.push(value)
  }
  for value in right {
    joined.push(value)
  }
  joined
}

///|
/// Whether two JSON objects are equal after merging `changes` into the
/// `index`-th row's data.
fn v4_change(
  rows : Array[Json],
  index : Int,
  changes : Map[String, Json],
) -> Array[Json] {
  let changed : Array[Json] = []
  for position, row in rows {
    if position != index {
      changed.push(row)
      continue
    }
    match row {
      Object(fields) => {
        let data = match fields.get("data") {
          Some(Object(data)) => {
            let merged : Map[String, Json] = Map([])
            for key, value in data {
              merged[key] = value
            }
            for key, value in changes {
              merged[key] = value
            }
            merged
          }
          _ => changes
        }
        fields["data"] = Json::object(data)
        changed.push(Json::object(fields))
      }
      _ => changed.push(row)
    }
  }
  changed
}

///|
/// One event vocabulary plus one more type.
fn v4_add_type(types : Array[String], extra : String) -> Array[String] {
  let extended : Array[String] = []
  for type_name in types {
    extended.push(type_name)
  }
  extended.push(extra)
  extended
}
