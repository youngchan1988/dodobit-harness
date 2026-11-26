// Black-box tests for native v4 admission.
//
// Behavior cases mirror
// `packages/session/session-format-v3-to-v4/tests/validation.spec.ts` (188
// lines) and the payload rules of `{developer,retired-syntax,system-message,
// fork-result,tool-role,message-sources}.ts`. The TS suite asserts the thrown
// message; the port asserts the `Result` message.

///|
/// Whether a header passes the native v4 rule.
fn v4_header_accepted(header : SessionFormatHeader) -> Bool {
  match assert_released_v4_header(header) {
    Ok(_) => true
    Err(_) => false
  }
}

///|
/// The rejection text of one header.
fn v4_header_error(header : SessionFormatHeader) -> String {
  match assert_released_v4_header(header) {
    Ok(_) => "accepted"
    Err(error) => error.message()
  }
}

///|
/// A physical v4 header with one override applied.
fn v4_physical_header(overrides : Map[String, Json]) -> Json {
  let fields : Map[String, Json] = {
    "type": Json::string("session"),
    "version": Json::number(4.0),
    "id": Json::string("v4-session"),
    "createdAt": Json::number(1.0),
    "isSeeded": Json::boolean(false),
    "delegationDepth": Json::number(0.0),
  }
  for key, value in overrides {
    fields[key] = value
  }
  Json::object(fields)
}

///|
/// The rejection text of one physical header.
fn v4_physical_header_error(overrides : Map[String, Json]) -> String {
  match decode_v4_header(v4_physical_header(overrides)) {
    Ok(_) => "accepted"
    Err(error) => error.message()
  }
}

///|
test "v4 header accepts the minimal and complete images" {
  for
    header in [
      v4_header(false, None),
      {
        ..v4_header(false, None),
        cwd: Some("/work"),
        parent_session: Some("parent"),
        origin: Some("subagent"),
        agent_preset: Some("headless"),
        is_seeded: true,
      },
    ] {
    assert_true(v4_header_accepted(header))
  }
}

///|
test "v4 header refuses malformed fields" {
  assert_true(
    v4_header_error({ ..v4_header(false, None), version: 3, }).contains(
      "expected format v4 header",
    ),
  )
  assert_true(
    v4_header_error({ ..v4_header(false, None), created_at: -1, }).contains(
      "createdAt",
    ),
  )
  assert_true(
    v4_header_error({ ..v4_header(false, None), delegation_depth: -1, }).contains(
      "delegationDepth",
    ),
  )
  assert_true(
    v4_header_error({ ..v4_header(false, None), cwd: Some("work"), }).contains(
      "cwd must be absolute",
    ),
  )
  assert_true(
    v4_header_error({ ..v4_header(false, None), origin: Some("other"), }).contains(
      "origin must be \"subagent\"",
    ),
  )
}

///|
test "v4 physical header refuses wrong versions, missing members, and unexpected members" {
  assert_true(
    v4_physical_header_error({ "version": Json::number(3.0) }).contains(
      "v4 physical header",
    ),
  )
  assert_true(
    v4_physical_header_error({ "id": Json::number(3.0) }).contains(
      "id must be a string",
    ),
  )
  assert_true(
    v4_physical_header_error({ "isSeeded": Json::string("no") }).contains(
      "isSeeded must be boolean",
    ),
  )
  assert_true(
    v4_physical_header_error({ "parentSession": Json::number(1.0) }).contains(
      "parentSession must be a string",
    ),
  )
  assert_true(
    v4_physical_header_error({ "extra": Json::boolean(true) }).contains(
      "unexpected field extra",
    ),
  )
}

///|
test "v4 restore accepts a canonical tool exchange and every prefix" {
  let rows = v4_concat(
    v4_concat(v4_begin(), [v4_input("user"), v4_assistant()]),
    v4_concat([v4_tool_call(), v4_result()], v4_end()),
  )
  assert_true(v4_accepts(rows, false, None))
  let mut length = 0
  while length < rows.length() {
    let prefix : Array[Json] = []
    while prefix.length() < length {
      prefix.push(rows[prefix.length()])
    }
    assert_true(v4_accepts(prefix, false, None))
    length = length + 1
  }
}

///|
test "v4 restore refuses invalid inherited cuts and markers" {
  let marker = v4_row(
    "session/end-seed",
    Json::object({ "inherited": Json::boolean(true) }),
  )
  let artifact = match v4_artifact([marker], true, Some("parent")) {
    Ok(artifact) => artifact
    Err(error) => abort("fixture failed: " + error)
  }
  let bloated = { ..artifact, inherited_event_count: 20, }
  assert_true(
    match restore_released_v4_artifact(bloated, v4_known_types()) {
      Ok(_) => false
      Err(error) => error.message().contains("exceeds its events")
    },
  )
  let unseeded = {
    ..artifact,
    header: v4_header(false, None),
    inherited_event_count: 1,
  }
  assert_true(
    match restore_released_v4_artifact(unseeded, v4_known_types()) {
      Ok(_) => false
      Err(error) =>
        error
        .message()
        .contains("unseeded format v4 Session has inherited events")
    },
  )
  assert_true(
    v4_rejects([marker], false, None).contains(
      "unseeded Session contains an inherited end-seed marker",
    ),
  )
}

///|
test "v4 restore refuses sparse rows and unknown required types" {
  let sparse : Array[Json] = [
    Json::object({
      "type": Json::string("turn/start"),
      "seq": Json::number(1.0),
      "time": Json::number(1.0),
      "data": Json::object({ "turn": Json::number(1.0) }),
    }),
  ]
  let artifact : SessionFormatArtifact = {
    header: v4_header(false, None),
    inherited_event_count: 0,
    events: [
      {
        type_: "turn/start",
        seq: 1,
        time: 1,
        data: Json::object({ "turn": Json::number(1.0) }),
        ignorable: false,
        surface_op: None,
        source_event_seqs: None,
      },
    ],
  }
  let _ = sparse
  assert_true(
    match restore_released_v4_artifact(artifact, v4_known_types()) {
      Ok(_) => false
      Err(error) => error.message().contains("is not dense")
    },
  )
  assert_true(
    v4_rejects(
      [v4_row("campaign/unknown", Json::object({ "x": Json::number(1.0) }))],
      false,
      None,
    ).contains("unknown event type"),
  )
}

///|
test "v4 restore admits unknown ignorable events and keeps their payload" {
  let opaque_event = Json::object({
    "type": Json::string("campaign/unknown"),
    "ignorable": Json::boolean(true),
    "data": Json::object({ "x": Json::number(1.0) }),
  })
  let artifact = match v4_artifact([opaque_event], false, None) {
    Ok(artifact) => artifact
    Err(error) => abort("fixture failed: " + error)
  }
  match restore_released_v4_artifact(artifact, ["campaign/unknown"]) {
    Ok(restored) => {
      assert_eq(restored.events.length(), 1)
      assert_eq(restored.events[0].data.stringify(), "{\"x\":1}")
    }
    Err(error) => abort("ignorable event was refused: " + error.message())
  }
}

///|
test "v4 restore rejects duplicate catalog children and keeps valid facts" {
  let fact = Json::object({
    "version": Json::number(1.0),
    "childId": Json::string("unreadable"),
    "childCreatedAt": Json::number(2.0),
    "mode": Json::string("unknown"),
  })
  let known = v4_add_type(v4_known_types(), "subagent/catalog")
  let artifact = match
    v4_artifact([v4_row("subagent/catalog", fact)], false, None) {
    Ok(artifact) => artifact
    Err(error) => abort("fixture failed: " + error)
  }
  assert_true(
    match restore_released_v4_artifact(artifact, known) {
      Ok(_) => true
      Err(_) => false
    },
  )
  let duplicate = match
    v4_artifact(
      [v4_row("subagent/catalog", fact), v4_row("subagent/catalog", fact)],
      false,
      None,
    ) {
    Ok(artifact) => artifact
    Err(error) => abort("fixture failed: " + error)
  }
  assert_true(
    match restore_released_v4_artifact(duplicate, known) {
      Ok(_) => false
      Err(error) => error.message().contains("duplicate catalog child")
    },
  )
}

///|
/// A native version-3 catalog payload, with the caller's overrides applied.
/// Source: `codec.spec.ts:172` the `{ ...catalog.data, ...descriptor }` shape.
fn native_catalog_fact(overrides : Map[String, Json]) -> Json {
  let fields : Map[String, Json] = {
    "version": Json::number(3.0),
    "childId": Json::string("child"),
    "childCreatedAt": Json::number(2.0),
    "mode": Json::string("continuable"),
    "label": Json::string("Named"),
    "name": Json::string("reviewer"),
  }
  for key, value in overrides {
    fields[key] = value
  }
  Json::object(fields)
}

///|
/// Restore one `subagent/catalog` row through the native v4 reader, returning
/// the accepted event count or the rejection text.
fn v4_catalog_outcome(rows : Array[Json]) -> Result[Int, String] {
  let known = v4_add_type(v4_known_types(), "subagent/catalog")
  let artifact = match v4_artifact(rows, false, None) {
    Ok(artifact) => artifact
    Err(error) => abort("fixture failed: " + error)
  }
  match @session_format.restore_released_v4_artifact(artifact, known) {
    Ok(restored) => Ok(restored.events.length())
    Err(error) => Err(error.message())
  }
}

///|
/// The rejection text of one catalog payload, or `"accepted"`.
fn v4_catalog_error(data : Json) -> String {
  match v4_catalog_outcome([v4_row("subagent/catalog", data)]) {
    Ok(_) => "accepted"
    Err(message) => message
  }
}

///|
test "v4 restore admits a native named catalog fact (codec.spec.ts:203)" {
  let descriptors : Array[Map[String, Json]] = [
    {},
    { "mode": Json::string("external") },
  ]
  for overrides in descriptors {
    match
      v4_catalog_outcome([
        v4_row("subagent/catalog", native_catalog_fact(overrides)),
      ]) {
      Ok(count) => assert_eq(count, 1)
      Err(message) => abort("named catalog fact was refused: " + message)
    }
  }
  // An external child may omit the label entirely.
  let external = native_catalog_fact({ "mode": Json::string("external") })
  match external {
    Object(fields) => {
      let _ = fields.remove("label")
      match
        v4_catalog_outcome([v4_row("subagent/catalog", Json::object(fields))]) {
        Ok(count) => assert_eq(count, 1)
        Err(message) =>
          abort("label-free external fact was refused: " + message)
      }
    }
    _ => abort("expected an object payload")
  }
}

///|
test "v4 restore rejects invalid names in native catalog v3 (codec.spec.ts:172)" {
  let names : Array[Json] = [
    Json::string(""),
    Json::string("Reviewer"),
    Json::string("a/b"),
    Json::string("1reviewer"),
    Json::string("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
    Json::string("lead"),
  ]
  for name in names {
    for mode in ["continuable", "external"] {
      let message = v4_catalog_error(
        native_catalog_fact({ "mode": Json::string(mode), "name": name }),
      )
      assert_eq(
        message, "subagent/catalog requires a supported versioned catalog fact",
      )
    }
  }
}

///|
test "v4 restore rejects an invalid native named catalog fact (codec.spec.ts:216)" {
  let descriptors : Array[Map[String, Json]] = [
    { "label": Json::null() },
    { "name": Json::null() },
    { "mode": Json::string("external"), "label": Json::number(1.0) },
    { "mode": Json::string("one-shot") },
    { "mode": Json::string("unknown") },
    { "childId": Json::number(1.0) },
  ]
  for overrides in descriptors {
    assert_eq(
      v4_catalog_error(native_catalog_fact(overrides)),
      "subagent/catalog requires a supported versioned catalog fact",
    )
  }
  // A missing name is not a version-3 fact either.
  let without_name = native_catalog_fact({})
  match without_name {
    Object(fields) => {
      let _ = fields.remove("name")
      assert_eq(
        v4_catalog_error(Json::object(fields)),
        "subagent/catalog requires a supported versioned catalog fact",
      )
    }
    _ => abort("expected an object payload")
  }
}

///|
test "v4 restore rejects a repeated sibling name in own catalog facts (codec.spec.ts:184)" {
  let named = fn(child_id : String, name : String) -> Json {
    v4_row(
      "subagent/catalog",
      native_catalog_fact({
        "childId": Json::string(child_id),
        "name": Json::string(name),
      }),
    )
  }
  match
    v4_catalog_outcome([named("first", "reviewer"), named("second", "checker")]) {
    Ok(count) => assert_eq(count, 2)
    Err(message) => abort("distinct sibling names were refused: " + message)
  }
  match
    v4_catalog_outcome([named("first", "reviewer"), named("second", "reviewer")]) {
    Ok(_) => fail("expected the repeated sibling name to be refused")
    Err(message) =>
      assert_true(message.contains("duplicate catalog child name reviewer"))
  }
}

///|
test "v4 restore refuses an unknown required type but admits the catalog vocabulary" {
  // `restore` only interprets the types its caller declares known.
  let artifact = match
    v4_artifact(
      [v4_row("feedback/record", Json::object({ "text": Json::string("x") }))],
      false,
      None,
    ) {
    Ok(artifact) => artifact
    Err(error) => abort("fixture failed: " + error)
  }
  assert_true(
    match restore_released_v4_artifact(artifact, []) {
      Ok(_) => false
      Err(error) => error.message().contains("unknown event type")
    },
  )
  assert_true(
    match restore_released_v4_artifact(artifact, ["feedback/record"]) {
      Ok(_) => true
      Err(_) => false
    },
  )
}

// ---------------------------------------------------------------------------
// Developer messages

///|
test "developer messages require positive coordinates and a developer role" {
  let base = Json::object({
    "turn": Json::number(1.0),
    "step": Json::number(1.0),
    "message": Json::object({
      "id": Json::string("developer"),
      "role": Json::string("developer"),
      "source": Json::object({ "kind": Json::string("runtime-context") }),
      "content": Json::array([]),
    }),
  })
  let event : SessionFormatEvent = {
    type_: "developer/message",
    seq: 0,
    time: 1,
    data: base,
    ignorable: false,
    surface_op: Some(@session_format.Append),
    source_event_seqs: None,
  }
  assert_true(assert_v4_developer_data(event) is Ok(_))
  let zero = {
    ..event,
    data: Json::object({
      "turn": Json::number(0.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("developer"),
        "role": Json::string("developer"),
        "source": Json::object({ "kind": Json::string("runtime-context") }),
        "content": Json::array([]),
      }),
    }),
  }
  assert_true(
    match assert_v4_developer_data(zero) {
      Ok(_) => false
      Err(error) => error.message().contains("turn must be positive")
    },
  )
  let wrong_role = {
    ..event,
    data: Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("developer"),
        "role": Json::string("user"),
        "source": Json::object({ "kind": Json::string("runtime-context") }),
        "content": Json::array([]),
      }),
    }),
  }
  assert_true(
    match assert_v4_developer_data(wrong_role) {
      Ok(_) => false
      Err(_) => true
    },
  )
}

///|
test "developer tool additions require a header and refuse inline definitions" {
  let addition = Json::object({
    "type": Json::string("tool-addition"),
    "toolName": Json::string("bash"),
  })
  let data_with_header = Json::object({
    "turn": Json::number(1.0),
    "step": Json::number(1.0),
    "headerSeq": Json::number(0.0),
    "message": Json::object({
      "id": Json::string("developer"),
      "role": Json::string("developer"),
      "source": Json::object({ "kind": Json::string("runtime-context") }),
      "content": Json::array([addition]),
    }),
  })
  let event : SessionFormatEvent = {
    type_: "developer/message",
    seq: 3,
    time: 1,
    data: data_with_header,
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  }
  assert_true(assert_v4_developer_data(event) is Ok(_))
  let without_header = {
    ..event,
    data: Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("developer"),
        "role": Json::string("developer"),
        "source": Json::object({ "kind": Json::string("runtime-context") }),
        "content": Json::array([addition]),
      }),
    }),
  }
  assert_true(
    match assert_v4_developer_data(without_header) {
      Ok(_) => false
      Err(_) => true
    },
  )
  let inline = Json::object({
    "type": Json::string("tool-addition"),
    "toolName": Json::string("bash"),
    "tool": Json::object({}),
  })
  let inline_event = {
    ..event,
    data: Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "headerSeq": Json::number(0.0),
      "message": Json::object({
        "id": Json::string("developer"),
        "role": Json::string("developer"),
        "source": Json::object({ "kind": Json::string("runtime-context") }),
        "content": Json::array([inline]),
      }),
    }),
  }
  assert_true(
    match assert_v4_developer_data(inline_event) {
      Ok(_) => false
      Err(error) => error.message().contains("omit inline tool definitions")
    },
  )
}

///|
test "ordinary messages refuse the developer role and deferred tools must be true" {
  let user = v4_row(
    "user/message",
    Json::object({
      "id": Json::string("input"),
      "role": Json::string("developer"),
      "source": Json::object({ "kind": Json::string("user") }),
      "content": Json::array([]),
    }),
  )
  assert_true(
    match assert_v4_row_admission(user) {
      Ok(_) => false
      Err(error) => error.message().contains("must occur together")
    },
  )
  let header = v4_row(
    "request/header",
    Json::object({
      "reason": Json::string("initial"),
      "header": Json::object({
        "config": Json::object({}),
        "tools": Json::array([
          Json::object({
            "name": Json::string("bash"),
            "description": Json::string(""),
            "parameters": Json::object({}),
            "deferLoading": Json::boolean(false),
          }),
        ]),
      }),
    }),
  )
  assert_true(
    match assert_v4_row_admission(header) {
      Ok(_) => false
      Err(error) => error.message().contains("deferLoading must be true")
    },
  )
}

// ---------------------------------------------------------------------------
// Retired syntax and system messages

///|
test "retired syntax refuses wrapper blocks, header.system, and retired tags" {
  let wrapped = v4_row(
    "user/message",
    Json::object({
      "id": Json::string("input"),
      "role": Json::string("user"),
      "source": Json::object({ "kind": Json::string("user") }),
      "content": Json::array([
        Json::object({ "type": Json::string("tool-result") }),
      ]),
    }),
  )
  assert_true(
    match assert_v4_row_admission(wrapped) {
      Ok(_) => false
      Err(error) => error.message().contains("released tool-result wrapper")
    },
  )
  let retired_header = v4_row(
    "request/header",
    Json::object({
      "reason": Json::string("initial"),
      "header": Json::object({
        "config": Json::object({}),
        "system": Json::string("prompt"),
      }),
    }),
  )
  assert_true(
    match assert_v4_row_admission(retired_header) {
      Ok(_) => false
      Err(error) => error.message().contains("retired header.system")
    },
  )
  let retired_tag = v4_row("tool/code-dispatch-start", Json::object({}))
  assert_true(
    match assert_v4_row_admission(retired_tag) {
      Ok(_) => false
      Err(error) => error.message().contains("retired event type")
    },
  )
}

///|
test "system messages require positive coordinates, a system role, and typed blocks" {
  let system = v4_row(
    "system/message",
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("system"),
        "role": Json::string("system"),
        "source": Json::object({ "kind": Json::string("system-prompt") }),
        "content": Json::array([
          Json::object({
            "type": Json::string("text"),
            "text": Json::string("x"),
          }),
        ]),
      }),
    }),
  )
  assert_true(assert_v4_row_admission(system) is Ok(_))
  let wrong_role = v4_row(
    "system/message",
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("system"),
        "role": Json::string("user"),
        "source": Json::object({ "kind": Json::string("system-prompt") }),
        "content": Json::array([]),
      }),
    }),
  )
  assert_true(
    match assert_v4_row_admission(wrong_role) {
      Ok(_) => false
      Err(error) => error.message().contains("system role")
    },
  )
  let wrapper = v4_row(
    "system/message",
    Json::object({
      "turn": Json::number(1.0),
      "step": Json::number(1.0),
      "message": Json::object({
        "id": Json::string("system"),
        "role": Json::string("system"),
        "source": Json::object({ "kind": Json::string("system-prompt") }),
        "content": Json::array([
          Json::object({ "type": Json::string("tool-result") }),
        ]),
      }),
    }),
  )
  assert_true(
    match assert_v4_row_admission(wrapper) {
      Ok(_) => false
      Err(error) => error.message().contains("retired tool-result wrappers")
    },
  )
}

// ---------------------------------------------------------------------------
// Tool-role and fork results

///|
test "tool results require a first-class tool-role message" {
  let wrapper = v4_row(
    "tool/result",
    Json::object({ "message": Json::object({ "role": Json::string("user") }) }),
  )
  assert_true(
    match assert_v4_row_admission(wrapper) {
      Ok(_) => false
      Err(error) => error.message().contains("first-class message")
    },
  )
  let valid = v4_result()
  assert_true(assert_v4_row_admission(valid) is Ok(_))
  let error_without_flag = v4_surface_row(
    "tool/result",
    Json::object({
      "message": Json::object({
        "id": Json::string("result"),
        "role": Json::string("tool"),
        "source": Json::object({
          "kind": Json::string("tool"),
          "callId": Json::string("call"),
        }),
        "toolCallId": Json::string("call"),
        "content": Json::array([]),
      }),
      "error": Json::object({
        "name": Json::string("ToolNotStartedError"),
        "code": Json::string("TOOL_NOT_STARTED"),
      }),
    }),
    Json::string("append"),
  )
  assert_true(
    match assert_v4_row_admission(error_without_flag) {
      Ok(_) => false
      Err(error) => error.message().contains("non-error tool result")
    },
  )
}

///|
test "fork not-started results require prefix, sequence, and tool identity" {
  let base = Json::object({
    "type": Json::string("tool/result"),
    "seq": Json::number(4.0),
    "time": Json::number(5.0),
    "surfaceOp": Json::string("append"),
    "data": Json::object({
      "message": Json::object({
        "id": Json::string("forked-tool-result-call-4"),
        "role": Json::string("tool"),
        "source": Json::object({
          "kind": Json::string("tool"),
          "callId": Json::string("call"),
        }),
        "toolCallId": Json::string("call"),
        "isError": Json::boolean(true),
        "content": Json::array([
          Json::object({
            "type": Json::string("text"),
            "text": Json::string("fork interrupted"),
          }),
        ]),
      }),
      "error": Json::object({
        "name": Json::string("ToolNotStartedError"),
        "code": Json::string("TOOL_NOT_STARTED"),
      }),
    }),
  })
  assert_true(assert_v4_fork_result(base) is Ok(_))
  let wrong_sequence = match base {
    Object(fields) => {
      let data = match fields.get("data") {
        Some(Object(data)) => data
        _ => Map([])
      }
      let message = match data.get("message") {
        Some(Object(message)) => message
        _ => Map([])
      }
      message["id"] = Json::string("forked-tool-result-other-4")
      data["message"] = Json::object(message)
      fields["data"] = Json::object(data)
      Json::object(fields)
    }
    _ => base
  }
  assert_true(
    match assert_v4_fork_result(wrong_sequence) {
      Ok(_) => false
      Err(_) => true
    },
  )
}

// ---------------------------------------------------------------------------
// Message sources and delivery markers

///|
test "message sources refuse the retired plugin wrapper" {
  let event : SessionFormatEvent = {
    type_: "user/message",
    seq: 0,
    time: 1,
    data: Json::object({
      "id": Json::string("input"),
      "role": Json::string("user"),
      "source": Json::object({
        "kind": Json::string("plugin"),
        "plugin": Json::string("x"),
      }),
      "content": Json::array([]),
    }),
    ignorable: false,
    surface_op: Some(@session_format.Append),
    source_event_seqs: None,
  }
  assert_true(
    match assert_v4_message_sources(event) {
      Ok(_) => false
      Err(error) => error.message().contains("producer-owned source")
    },
  )
}

///|
test "delivery markers validate only the active generation" {
  fn marker(version : Json, session_id : String) -> SessionFormatEvent {
    {
      type_: "session-log-deepseek/delivery-accepted",
      seq: 2,
      time: 3,
      data: Json::object({
        "sessionId": Json::string(session_id),
        "throughSeq": Json::number(0.0),
        "sessionFormatVersion": version,
      }),
      ignorable: false,
      surface_op: None,
      source_event_seqs: None,
    }
  }
  // A predecessor generation is retained without activating its watermark.
  assert_true(
    match validate_delivery_accepted(marker(Json::number(3.0), "foreign"), 4) {
      Ok(None) => true
      _ => false
    },
  )
  assert_true(
    match
      validate_delivery_accepted(
        marker(Json::number(4.0), "native-relations"),
        4,
      ) {
      Ok(Some(id)) => id == "native-relations"
      _ => false
    },
  )
  assert_true(
    match validate_delivery_accepted(marker(Json::number(4.0), ""), 4) {
      Ok(_) => false
      Err(error) => error.message().contains("nonempty")
    },
  )
}
