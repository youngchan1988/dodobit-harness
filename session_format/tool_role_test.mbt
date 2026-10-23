// Blackbox tests for the v3 wrapper tool/result lift. Behavior cases mirror
// the first nine cases of
// `packages/session/session-format-v3-to-v4/tests/tool-role.spec.ts`.

///|
/// A released v3 wrapper tool/result message.
fn wrapper_message(call_id : String) -> Map[String, Json] {
  {
    "id": Json::string("tool-result-" + call_id),
    "role": Json::string("user"),
    "source": Json::object({
      "kind": Json::string("tool"),
      "callId": Json::string(call_id),
    }),
    "content": Json::array([
      json_of([
        ("type", Json::string("tool-result")),
        ("toolCallId", Json::string(call_id)),
        ("isError", Json::boolean(false)),
        (
          "content",
          Json::array([
            json_of([
              ("type", Json::string("text")),
              ("text", Json::string("result")),
            ]),
          ]),
        ),
      ]),
    ]),
  }
}

///|
/// The wrapper row of one tool/result event.
fn wrapper_row(
  message : Map[String, Json],
) -> @session_format.SessionFormatEvent {
  migration_event(
    "tool/result",
    0,
    1,
    json_of([
      ("turn", Json::number(1.0)),
      ("step", Json::number(1.0)),
      ("message", Json::object(message)),
    ]),
  )
}

///|
/// The lifted message of one event.
fn lifted_message(
  event : @session_format.SessionFormatEvent,
) -> Map[String, Json] {
  let lifted = expect_ok(@session_format.lift_tool_result(event))
  match lifted.data {
    Object(data) =>
      match data.get("message") {
        Some(Object(message)) => message
        _ => abort("expected a lifted message object")
      }
    _ => abort("expected a tool/result payload")
  }
}

///|
test "lifts a released wrapper into the native tool-role message (tool-role.spec.ts:14)" {
  let message = lifted_message(wrapper_row(wrapper_message("call-1")))
  assert_eq(message.get("role"), Some(Json::string("tool")))
  assert_eq(message.get("id"), Some(Json::string("tool-result-call-1")))
  assert_eq(message.get("toolCallId"), Some(Json::string("call-1")))
  assert_eq(message.get("isError"), Some(Json::boolean(false)))
  assert_eq(
    message.get("content"),
    Some(
      Json::array([
        json_of([
          ("type", Json::string("text")),
          ("text", Json::string("result")),
        ]),
      ]),
    ),
  )
  assert_eq(
    message.get("source"),
    Some(
      Json::object({
        "kind": Json::string("tool"),
        "callId": Json::string("call-1"),
      }),
    ),
  )
  // The wrapper's own envelope members are dropped, not merged.
  assert_false(message.contains("type"))
}

///|
test "preserves outer fields without activating their target names (tool-role.spec.ts:20)" {
  let message = with_entry(
    with_entry(
      with_entry(
        wrapper_message("call-1"),
        "__proto__",
        Json::object({ "saved": Json::string("prototype") }),
      ),
      "constructor",
      Json::object({ "saved": Json::string("constructor") }),
    ),
    "extension",
    Json::object({ "saved": Json::boolean(true) }),
  )
  let target = lifted_message(wrapper_row(message))
  assert_eq(
    target.get("plugin:message:__proto__"),
    Some(Json::object({ "saved": Json::string("prototype") })),
  )
  assert_eq(
    target.get("plugin:message:constructor"),
    Some(Json::object({ "saved": Json::string("constructor") })),
  )
  assert_eq(
    target.get("plugin:message:extension"),
    Some(Json::object({ "saved": Json::boolean(true) })),
  )
  assert_false(target.contains("__proto__"))
}

///|
test "keeps outer tool call data separate from the interpreted result (tool-role.spec.ts:40)" {
  let message = with_entry(
    wrapper_message("call-1"),
    "toolCallId",
    Json::string("other-call"),
  )
  let target = lifted_message(wrapper_row(message))
  assert_eq(target.get("toolCallId"), Some(Json::string("call-1")))
  assert_eq(
    target.get("plugin:message:toolCallId"),
    Some(Json::string("other-call")),
  )
  let flagged = with_entry(
    wrapper_message("call-1"),
    "isError",
    Json::boolean(true),
  )
  let flagged_target = lifted_message(wrapper_row(flagged))
  assert_eq(flagged_target.get("isError"), Some(Json::boolean(false)))
  assert_eq(
    flagged_target.get("plugin:message:isError"),
    Some(Json::boolean(true)),
  )
}

///|
test "preserves an outer flag without adding an absent result flag (tool-role.spec.ts:54)" {
  let message = with_entry(
    wrapper_message("call-1"),
    "isError",
    Json::boolean(false),
  )
  // Drop the wrapper's own isError member.
  let content = match message.get("content") {
    Some(Array(blocks)) => blocks
    _ => abort("expected wrapper content")
  }
  let wrapper = match blocks_opt(content) {
    Some(wrapper) => wrapper
    None => abort("expected a wrapper block")
  }
  let reduced = with_entry(
    message,
    "content",
    Json::array([Json::object(wrapper_without_block_flag(wrapper))]),
  )
  let target = lifted_message(wrapper_row(reduced))
  assert_eq(target.get("plugin:message:isError"), Some(Json::boolean(false)))
  assert_false(target.contains("isError"))
  let _ = wrapper
}

///|
/// The single block of a content array.
fn blocks_opt(blocks : Array[Json]) -> Map[String, Json]? {
  if blocks.length() != 1 {
    return None
  }
  match blocks[0] {
    Object(block) => Some(block)
    _ => None
  }
}

///|
/// The wrapper block with its `isError` member removed.
fn wrapper_without_block_flag(wrapper : Map[String, Json]) -> Map[String, Json] {
  let copy = wrapper.copy()
  let _ = copy.remove("isError")
  copy
}

///|
test "preserves result-owned extension fields (tool-role.spec.ts:62)" {
  for field in ["extension", "__proto__", "constructor"] {
    let wrapper = with_entry(
      map_of([
        ("type", Json::string("tool-result")),
        ("toolCallId", Json::string("call-1")),
        ("content", Json::array([])),
      ]),
      field,
      Json::object({ "saved": Json::boolean(true) }),
    )
    let message = with_entry(
      wrapper_message("call-1"),
      "content",
      Json::array([Json::object(wrapper)]),
    )
    let target = lifted_message(wrapper_row(message))
    assert_eq(
      target.get("plugin:result:" + field),
      Some(Json::object({ "saved": Json::boolean(true) })),
    )
    assert_false(target.contains(field))
  }
}

///|
test "keeps repeated owner names and already-prefixed field names distinct (tool-role.spec.ts:75)" {
  let wrapper = with_entry(
    with_entry(
      map_of([
        ("type", Json::string("tool-result")),
        ("toolCallId", Json::string("call-1")),
        ("content", Json::array([])),
      ]),
      "note",
      Json::string("inner"),
    ),
    "plugin:message:note",
    Json::string("inner prefixed"),
  )
  let message = with_entry(
    with_entry(
      with_entry(wrapper_message("call-1"), "note", Json::string("outer")),
      "plugin:result:note",
      Json::string("outer prefixed"),
    ),
    "content",
    Json::array([Json::object(wrapper)]),
  )
  let target = lifted_message(wrapper_row(message))
  assert_eq(target.get("plugin:message:note"), Some(Json::string("outer")))
  assert_eq(
    target.get("plugin:message:plugin:result:note"),
    Some(Json::string("outer prefixed")),
  )
  assert_eq(target.get("plugin:result:note"), Some(Json::string("inner")))
  assert_eq(
    target.get("plugin:result:plugin:message:note"),
    Some(Json::string("inner prefixed")),
  )
}

///|
test "omits isError when a released wrapper did not persist the flag (tool-role.spec.ts:120)" {
  let message = wrapper_message("call-1")
  let content = match message.get("content") {
    Some(Array(blocks)) => blocks
    _ => abort("expected wrapper content")
  }
  let wrapper = match blocks_opt(content) {
    Some(wrapper) => wrapper
    None => abort("expected a wrapper block")
  }
  let reduced = with_entry(
    message,
    "content",
    Json::array([Json::object(wrapper_without_block_flag(wrapper))]),
  )
  let target = lifted_message(wrapper_row(reduced))
  assert_eq(target.get("role"), Some(Json::string("tool")))
  assert_false(target.contains("isError"))
}

///|
test "rejects a released wrapper with a non-boolean isError flag (tool-role.spec.ts:135)" {
  let message = wrapper_message("call-1")
  let content = match message.get("content") {
    Some(Array(blocks)) => blocks
    _ => abort("expected wrapper content")
  }
  let wrapper = match blocks_opt(content) {
    Some(wrapper) => wrapper
    None => abort("expected a wrapper block")
  }
  let invalid = with_entry(wrapper, "isError", Json::string("yes"))
  let row = wrapper_row(
    with_entry(message, "content", Json::array([Json::object(invalid)])),
  )
  expect_error(
    @session_format.lift_tool_result(row),
    "tool-result isError must be boolean",
  )
}

///|
test "passes non-tool rows through the wrapper conversion (tool-role.spec.ts:147)" {
  let row = migration_event(
    "user/message",
    0,
    1,
    json_of([
      ("id", Json::string("u")),
      ("role", Json::string("user")),
      ("source", Json::object({ "kind": Json::string("user") })),
      ("content", Json::array([])),
    ]),
  )
  assert_eq(expect_ok(@session_format.lift_tool_result(row)), row)
  let tool_call = migration_event(
    "tool/call",
    0,
    1,
    json_of([("callId", Json::string("call-1"))]),
  )
  assert_eq(expect_ok(@session_format.lift_tool_result(tool_call)), tool_call)
}

///|
test "preserves isError and repair identity across the lift (tool-role.spec.ts:152)" {
  let wrapper = map_of([
    ("type", Json::string("tool-result")),
    ("toolCallId", Json::string("call-1")),
    ("isError", Json::boolean(true)),
    (
      "content",
      Json::array([
        json_of([
          ("type", Json::string("text")),
          (
            "text",
            Json::string(
              "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed.",
            ),
          ),
        ]),
      ]),
    ),
  ])
  let message : Map[String, Json] = {
    "id": Json::string("interrupted-tool-result-call-1-0"),
    "role": Json::string("user"),
    "source": Json::object({
      "kind": Json::string("tool"),
      "callId": Json::string("call-1"),
    }),
    "content": Json::array([Json::object(wrapper)]),
  }
  let row = migration_event(
    "tool/result",
    0,
    1,
    json_of([
      ("turn", Json::number(1.0)),
      ("step", Json::number(1.0)),
      ("message", Json::object(message)),
      (
        "error",
        Json::object({
          "name": Json::string("ToolNotStartedError"),
          "code": Json::string("TOOL_NOT_STARTED"),
        }),
      ),
    ]),
  )
  let lifted = expect_ok(@session_format.lift_tool_result(row))
  match lifted.data {
    Object(data) => {
      match data.get("message") {
        Some(Object(target)) => {
          assert_eq(target.get("role"), Some(Json::string("tool")))
          assert_eq(target.get("toolCallId"), Some(Json::string("call-1")))
          assert_eq(target.get("isError"), Some(Json::boolean(true)))
          assert_eq(
            target.get("id"),
            Some(Json::string("interrupted-tool-result-call-1-0")),
          )
        }
        _ => abort("expected a lifted message object")
      }
      assert_eq(
        data.get("error"),
        Some(
          Json::object({
            "name": Json::string("ToolNotStartedError"),
            "code": Json::string("TOOL_NOT_STARTED"),
          }),
        ),
      )
    }
    _ => abort("expected a tool/result payload")
  }
}

///|
test "refuses nested released results without discarding their identity (tool-role.spec.ts:177)" {
  let nested = map_of([
    ("type", Json::string("tool-result")),
    ("toolCallId", Json::string("nested-call")),
    ("isError", Json::boolean(true)),
    (
      "content",
      Json::array([
        json_of([
          ("type", Json::string("text")),
          ("text", Json::string("hidden")),
        ]),
      ]),
    ),
  ])
  let wrapper = map_of([
    ("type", Json::string("tool-result")),
    ("toolCallId", Json::string("call-1")),
    ("isError", Json::boolean(false)),
    ("content", Json::array([Json::object(nested)])),
  ])
  let row = wrapper_row(
    with_entry(
      wrapper_message("call-1"),
      "content",
      Json::array([Json::object(wrapper)]),
    ),
  )
  expect_error(
    @session_format.lift_tool_result(row),
    "unsupported by this converter",
  )
}

///|
test "rejects a released wrapper with extra top-level content blocks (tool-role.spec.ts:203)" {
  let message = wrapper_message("call-1")
  let content = match message.get("content") {
    Some(Array(blocks)) => blocks
    _ => abort("expected wrapper content")
  }
  let blocks : Array[Json] = content.copy()
  blocks.push(
    json_of([("type", Json::string("text")), ("text", Json::string("extra"))]),
  )
  let row = wrapper_row(with_entry(message, "content", Json::array(blocks)))
  expect_error(
    @session_format.lift_tool_result(row),
    "exactly one tool-result wrapper",
  )
}

///|
test "returns a tool/result row whose payload cannot be read unchanged" {
  let scalar = migration_event("tool/result", 0, 1, Json::null())
  assert_eq(expect_ok(@session_format.lift_tool_result(scalar)), scalar)
  let missing_message = migration_event(
    "tool/result",
    0,
    1,
    json_of([("turn", Json::number(1.0))]),
  )
  assert_eq(
    expect_ok(@session_format.lift_tool_result(missing_message)),
    missing_message,
  )
  let system_role = wrapper_row(
    with_entry(wrapper_message("call-1"), "role", Json::string("system")),
  )
  assert_eq(
    expect_ok(@session_format.lift_tool_result(system_role)),
    system_role,
  )
}

///|
test "rejects a released wrapper whose result content is not an array" {
  let wrapper = map_of([
    ("type", Json::string("tool-result")),
    ("toolCallId", Json::string("call-1")),
    ("content", Json::string("nope")),
  ])
  let row = wrapper_row(
    with_entry(
      wrapper_message("call-1"),
      "content",
      Json::array([Json::object(wrapper)]),
    ),
  )
  expect_error(
    @session_format.lift_tool_result(row),
    "tool-result content must be an array",
  )
}
