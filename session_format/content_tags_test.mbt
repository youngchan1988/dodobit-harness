// Blackbox tests for v3 content-tag conversion and opaque event identities.
// Behavior cases mirror
// `packages/session/session-format-v3-to-v4/tests/content.spec.ts` (208 lines).

///|
/// One image block.
fn content_image() -> Json {
  json_of([
    ("type", Json::string("image")),
    (
      "attachment",
      Json::object({
        "attachmentId": Json::string("image"),
        "mediaType": Json::string("image/png"),
        "bytes": Json::number(1.0),
        "width": Json::number(1.0),
        "height": Json::number(1.0),
      }),
    ),
  ])
}

///|
/// An unknown block wrapping a retired result, which must stay opaque.
fn content_wrapper() -> Json {
  json_of([
    ("type", Json::string("future")),
    (
      "content",
      Json::array([
        json_of([
          ("type", Json::string("tool-result")),
          ("toolCallId", Json::string("opaque")),
          ("content", Json::array([content_image()])),
        ]),
      ]),
    ),
  ])
}

///|
/// The converted image of `content_wrapper`.
fn content_converted() -> Json {
  json_of([
    ("type", Json::string("plugin:future")),
    (
      "content",
      Json::array([
        json_of([
          ("type", Json::string("tool-result")),
          ("toolCallId", Json::string("opaque")),
          ("content", Json::array([content_image()])),
        ]),
      ]),
    ),
  ])
}

///|
/// A user message carrying `content_wrapper`.
fn content_user() -> Json {
  json_of([
    ("id", Json::string("user")),
    ("role", Json::string("user")),
    ("source", Json::object({ "kind": Json::string("user") })),
    ("content", Json::array([content_wrapper()])),
  ])
}

///|
/// A user message with no content blocks.
fn content_empty_user() -> Json {
  json_of([
    ("id", Json::string("user")),
    ("role", Json::string("user")),
    ("source", Json::object({ "kind": Json::string("user") })),
    ("content", Json::array([])),
  ])
}

///|
/// Convert one event through a fresh stage and return the settled event.
fn content_migrate(
  row : @session_format.SessionFormatEvent,
) -> @session_format.SessionFormatEvent {
  let stage = migration_stage(migration_header(false, None), [])
  let events = fed_events(stage, [row])
  if events.length() != 1 {
    abort("expected exactly one settled event")
  }
  events[0]
}

///|
test "preserves own extension keys without changing opaque values (content.spec.ts:24)" {
  let old = map_of([
    ("type", Json::string("vendor")),
    ("metadata", Json::object({ "tag": Json::string("old") })),
    ("__proto__", Json::object({ "saved": Json::boolean(true) })),
    ("constructor", Json::object({ "saved": Json::boolean(false) })),
  ])
  let image = content_image()
  let actual = expect_ok(
    @session_format.migrate_v3_content(
      Some(Json::array([Json::object(old), image])),
      "sample",
    ),
  )
  assert_eq(
    actual[0],
    Json::object(with_entry(old, "type", Json::string("plugin:vendor"))),
  )
  assert_eq(actual[1], image)
  assert_eq(old.get("type"), Some(Json::string("vendor")))
}

///|
test "keeps the unknown V3 tag opaque (content.spec.ts:34)" {
  for
    tag in [
      "message", "extension", "tool-addition", "tool-removal", "", "future", "plugin:future",
    ] {
    let block = map_of([
      ("type", Json::string(tag)),
      ("content", Json::array([content_wrapper()])),
      ("message", Json::object({ "role": Json::string("tool") })),
      ("data", content_wrapper()),
    ])
    let actual = expect_ok(
      @session_format.migrate_v3_content(
        Some(Json::array([Json::object(block)])),
        "sample",
      ),
    )
    assert_eq(
      actual[0],
      Json::object(with_entry(block, "type", Json::string("plugin:" + tag))),
    )
  }
}

///|
test "shares unchanged leaves and ignores JSON outside declared content slots (content.spec.ts:39)" {
  let text = json_of([
    ("type", Json::string("text")),
    ("text", Json::string("saved")),
  ])
  let call = json_of([
    ("type", Json::string("tool-call")),
    ("id", Json::string("call")),
    ("name", Json::string("echo")),
    ("arguments", Json::string("{}")),
  ])
  let image = content_image()
  let content = Json::array([text, call, image])
  let actual = expect_ok(
    @session_format.migrate_v3_content(Some(content), "sample"),
  )
  assert_eq(Json::array(actual), content)
  let row = migration_event(
    "user/message",
    0,
    1,
    json_of([
      ("id", Json::string("user")),
      ("role", Json::string("user")),
      ("source", Json::object({ "kind": Json::string("user") })),
      ("content", content),
      ("replayState", content_wrapper()),
      ("schema", json_of([("examples", Json::array([content_wrapper()]))])),
    ]),
  )
  assert_eq(expect_ok(@session_format.migrate_v3_event_content(row)), row)
  let unknown = migration_event(
    "future",
    0,
    1,
    json_of([("content", Json::array([content_wrapper()]))]),
  )
  assert_eq(
    expect_ok(@session_format.migrate_v3_event_content(unknown)),
    unknown,
  )
  let scalar = migration_event("future", 0, 1, Json::null())
  assert_eq(expect_ok(@session_format.migrate_v3_event_content(scalar)), scalar)
}

///|
test "converts declared content without changing envelope coordinates (content.spec.ts:48)" {
  let converted = content_converted()
  let user = content_user()
  let converted_user = with_entry_map(user, "content", Json::array([converted]))
  let cases : Array[(String, Json, Json)] = [
    ("user/message", user, converted_user),
    (
      "system/message",
      json_of([("message", user)]),
      json_of([("message", converted_user)]),
    ),
    (
      "assistant/message",
      json_of([("message", user)]),
      json_of([("message", converted_user)]),
    ),
    (
      "agent/inbox/spliced",
      json_of([("inserted", Json::array([user]))]),
      json_of([("inserted", Json::array([converted_user]))]),
    ),
    (
      "session/title-llm-request",
      json_of([("messages", Json::array([user]))]),
      json_of([("messages", Json::array([converted_user]))]),
    ),
    (
      "compaction/summary",
      json_of([
        ("summary", Json::array([content_wrapper()])),
        ("rawOutput", Json::array([content_wrapper()])),
      ]),
      json_of([
        ("summary", Json::array([converted])),
        ("rawOutput", Json::array([converted])),
      ]),
    ),
    (
      "compaction/summary",
      json_of([("summary", Json::array([]))]),
      json_of([("summary", Json::array([]))]),
    ),
    (
      "tool/ptc-dispatch",
      json_of([("content", Json::array([content_wrapper()]))]),
      json_of([("content", Json::array([converted]))]),
    ),
    (
      "team/message/queued",
      json_of([("message", user)]),
      json_of([("message", converted_user)]),
    ),
    (
      "team/message/queued",
      json_of([
        (
          "message",
          json_of([
            ("id", Json::string("user")),
            ("role", Json::string("user")),
            ("source", Json::object({ "kind": Json::string("user") })),
            ("content", Json::array([])),
          ]),
        ),
      ]),
      json_of([
        (
          "message",
          json_of([
            ("id", Json::string("user")),
            ("role", Json::string("user")),
            ("source", Json::object({ "kind": Json::string("user") })),
            ("content", Json::array([])),
          ]),
        ),
      ]),
    ),
    (
      "team/message/queued",
      json_of([("message", Json::null())]),
      json_of([("message", Json::null())]),
    ),
  ]
  for index, entry in cases {
    let row : @session_format.SessionFormatEvent = {
      type_: entry.0,
      seq: 3,
      time: 1,
      data: entry.1,
      ignorable: false,
      source_event_seqs: Some([0, 2]),
      surface_op: Some(@session_format.Replace(start_seq=0, end_seq=2)),
    }
    let expected = { ..row, data: entry.2, }
    assert_eq(
      expect_ok(@session_format.migrate_v3_event_content(row)),
      expected,
    )
    let _ = index
  }
}

///|
/// A copy of one message record with `key` set to `value`.
fn with_entry_map(message : Json, key : String, value : Json) -> Json {
  match message {
    Object(record) => Json::object(with_entry(record, key, value))
    _ => message
  }
}

///|
test "converts raw assistant stream start and end blocks (content.spec.ts:75)" {
  for type_ in ["assistant/message", "assistant/attempt"] {
    let chunk = fn(value : Json) {
      json_of([
        ("type", Json::string("chunk")),
        ("chunk", value),
        ("time", Json::number(7.0)),
      ])
    }
    let wrapper = content_wrapper()
    let stream = [
      chunk(
        json_of([
          ("type", Json::string("block-start")),
          ("index", Json::number(0.0)),
          ("blockType", Json::string("future")),
          ("extensionName", Json::string("old")),
          ("metadata", Json::object({ "old": Json::boolean(true) })),
          ("custom", wrapper),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-end")),
          ("index", Json::number(0.0)),
          ("block", wrapper),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-start")),
          ("index", Json::number(1.0)),
          ("blockType", Json::string("message")),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-end")),
          ("index", Json::number(1.0)),
          (
            "block",
            json_of([
              ("type", Json::string("message")),
              ("content", Json::array([wrapper])),
            ]),
          ),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-start")),
          ("index", Json::number(2.0)),
          ("blockType", Json::string("text")),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-start")),
          ("index", Json::number(3.0)),
          ("blockType", Json::string("text")),
          ("metadata", Json::object({ "original": Json::boolean(true) })),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-end")),
          ("index", Json::number(2.0)),
          (
            "block",
            json_of([
              ("type", Json::string("text")),
              ("text", Json::string("after")),
            ]),
          ),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("text-delta")),
          ("index", Json::number(2.0)),
          ("text", Json::string("after")),
        ]),
      ),
      chunk(Json::null()),
      Json::null(),
      json_of([("type", Json::string("annotation")), ("data", wrapper)]),
    ]
    let data = json_of([
      ("message", content_empty_user()),
      ("stream", Json::array(stream)),
    ])
    let actual = expect_ok(
      @session_format.migrate_v3_event_content(
        migration_event(type_, 0, 1, data),
      ),
    )
    let expected_stream = [
      chunk(
        json_of([
          ("type", Json::string("block-start")),
          ("index", Json::number(0.0)),
          ("blockType", Json::string("plugin:future")),
          ("extensionName", Json::string("old")),
          ("metadata", Json::object({ "old": Json::boolean(true) })),
          ("custom", wrapper),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-end")),
          ("index", Json::number(0.0)),
          ("block", content_converted()),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-start")),
          ("index", Json::number(1.0)),
          ("blockType", Json::string("plugin:message")),
        ]),
      ),
      chunk(
        json_of([
          ("type", Json::string("block-end")),
          ("index", Json::number(1.0)),
          (
            "block",
            json_of([
              ("type", Json::string("plugin:message")),
              ("content", Json::array([wrapper])),
            ]),
          ),
        ]),
      ),
      stream[4],
      stream[5],
      stream[6],
      stream[7],
      stream[8],
      stream[9],
      stream[10],
    ]
    assert_eq(
      actual.data,
      json_of([
        ("message", content_empty_user()),
        ("stream", Json::array(expected_stream)),
      ]),
    )
    let unchanged = migration_event(
      type_,
      0,
      1,
      json_of([
        ("message", content_empty_user()),
        ("stream", Json::array([stream[6], stream[7]])),
      ]),
    )
    assert_eq(
      expect_ok(@session_format.migrate_v3_event_content(unchanged)),
      unchanged,
    )
  }
}

///|
test "preserves V3 request-tool metadata keys and values (content.spec.ts:105)" {
  let parameters = json_of([
    ("type", Json::string("object")),
    ("properties", Json::object({})),
    ("examples", Json::array([content_wrapper()])),
    ("deferLoading", Json::boolean(true)),
  ])
  let tool = map_of([
    ("name", Json::string("echo")),
    ("description", Json::string("Echo")),
    ("parameters", parameters),
    ("vendor", Json::object({ "saved": Json::boolean(true) })),
    ("plugin:vendor", Json::object({ "saved": Json::boolean(false) })),
    ("plugin:deferLoading", Json::boolean(false)),
  ])
  let row = migration_event(
    "request/header",
    0,
    1,
    json_of([
      ("reason", Json::string("initial")),
      (
        "header",
        json_of([
          (
            "config",
            json_of([
              ("provider", Json::string("mock")),
              ("model", Json::string("mock")),
            ]),
          ),
          ("tools", Json::array([Json::object(tool)])),
        ]),
      ),
    ]),
  )
  assert_eq(content_migrate(row), row)
}

///|
test "refuses an unsupported V3 top-level deferLoading value (content.spec.ts:119)" {
  for
    value in [
      Json::boolean(true),
      Json::boolean(false),
      Json::null(),
      Json::string("custom"),
    ] {
    let tool = json_of([
      ("name", Json::string("echo")),
      ("description", Json::string("Echo")),
      ("parameters", Json::object({})),
      ("deferLoading", value),
    ])
    let first = json_of([
      ("name", Json::string("first")),
      ("description", Json::string("First")),
      ("parameters", Json::object({})),
    ])
    let row = migration_event(
      "request/header",
      0,
      1,
      json_of([
        ("reason", Json::string("initial")),
        (
          "header",
          json_of([
            (
              "config",
              json_of([
                ("provider", Json::string("mock")),
                ("model", Json::string("mock")),
              ]),
            ),
            ("tools", Json::array([first, tool])),
          ]),
        ),
      ]),
    )
    expect_error(@session_format.migrate_v3_event_content(row), "tools[1]")
    expect_error(@session_format.migrate_v3_event_content(row), "deferLoading")
  }
}

///|
test "preserves stream-start extra keys while converting its unknown block type (content.spec.ts:131)" {
  let start = map_of([
    ("type", Json::string("block-start")),
    ("index", Json::number(7.0)),
    ("blockType", Json::string("plugin:text")),
    ("deferLoading", Json::boolean(true)),
    ("plugin:deferLoading", Json::boolean(false)),
    ("metadata", Json::object({ "saved": Json::number(1.0) })),
    ("plugin:metadata", Json::object({ "saved": Json::number(2.0) })),
  ])
  let event = migration_event(
    "assistant/attempt",
    0,
    1,
    json_of([
      (
        "stream",
        Json::array([
          json_of([
            ("type", Json::string("chunk")),
            ("chunk", Json::object(start)),
          ]),
        ]),
      ),
    ]),
  )
  let converted = expect_ok(@session_format.migrate_v3_event_content(event))
  assert_eq(
    converted.data,
    json_of([
      (
        "stream",
        Json::array([
          json_of([
            ("type", Json::string("chunk")),
            (
              "chunk",
              Json::object(
                with_entry(
                  start,
                  "blockType",
                  Json::string("plugin:plugin:text"),
                ),
              ),
            ),
          ]),
        ]),
      ),
    ]),
  )
}

///|
test "leaves malformed request tools decoder-owned (content.spec.ts:152)" {
  let malformed = [
    Json::null(),
    Json::object({}),
    json_of([("tools", Json::null())]),
    json_of([
      (
        "tools",
        Json::array([
          json_of([
            ("name", Json::string("echo")),
            ("description", Json::string("Echo")),
            ("parameters", Json::object({})),
          ]),
          Json::null(),
        ]),
      ),
    ]),
  ]
  for header in malformed {
    let row = migration_event(
      "request/header",
      0,
      1,
      json_of([("header", header)]),
    )
    assert_eq(expect_ok(@session_format.migrate_v3_event_content(row)), row)
  }
}

///|
test "leaves missing message sources for native admission to reject (content.spec.ts:159)" {
  let row = migration_event(
    "user/message",
    0,
    1,
    json_of([
      ("id", Json::string("missing-source")),
      ("role", Json::string("user")),
      ("content", Json::array([])),
    ]),
  )
  assert_eq(content_migrate(row), row)
}

///|
test "rejects non-array content at the durable conversion boundary (content.spec.ts:169)" {
  expect_error(
    @session_format.migrate_v3_content(Some(Json::object({})), "sample"),
    "content must be an array",
  )
  let message_with_scalar_content = migration_event(
    "user/message",
    0,
    1,
    json_of([
      ("id", Json::string("u")),
      ("role", Json::string("user")),
      ("source", Json::object({ "kind": Json::string("user") })),
      ("content", Json::string("nope")),
    ]),
  )
  expect_error(
    @session_format.migrate_v3_event_content(message_with_scalar_content),
    "content must be an array",
  )
  expect_error(
    @session_format.migrate_v3_content(None, "sample"),
    "content must be an array",
  )
}

///|
test "rejects type-invalid content blocks (content.spec.ts:174)" {
  for
    block in [
      Json::null(),
      Json::object({}),
      json_of([("type", Json::number(4.0))]),
    ] {
    expect_error(
      @session_format.migrate_v3_content(Some(Json::array([block])), "sample"),
      "string type tags",
    )
  }
}

///|
test "rejects a stream start without a string blockType (content.spec.ts:179)" {
  let row = migration_event(
    "assistant/attempt",
    0,
    1,
    json_of([
      (
        "stream",
        Json::array([
          json_of([
            ("type", Json::string("chunk")),
            (
              "chunk",
              json_of([
                ("type", Json::string("block-start")),
                ("index", Json::number(0.0)),
              ]),
            ),
          ]),
        ]),
      ),
    ]),
  )
  expect_error(
    @session_format.migrate_v3_event_content(row),
    "blockType must be a string",
  )
}

///|
test "namespaces unknown ignorable event identities while retaining their payload (content.spec.ts:190)" {
  for type_ in ["developer/message", "plugin:developer/message", "future"] {
    let row : @session_format.SessionFormatEvent = {
      type_,
      seq: 0,
      time: 1,
      data: json_of([
        ("message", content_user()),
        ("content", Json::array([content_wrapper()])),
      ]),
      ignorable: true,
      source_event_seqs: Some([0]),
      surface_op: Some(@session_format.Append),
    }
    let converted = content_migrate(row)
    assert_eq(converted, { ..row, type_: "plugin:" + type_, })
    assert_eq(converted.data, row.data)
  }
}

///|
test "leaves incomplete delivery payloads for generation validation (content.spec.ts:198)" {
  for
    data in [
      Json::null(),
      Json::object({}),
      json_of([("sessionFormatVersion", Json::string("4"))]),
    ] {
    let row = migration_event(
      "session-log-deepseek/delivery-accepted", 0, 1, data,
    )
    assert_eq(@session_format.namespace_v3_opaque_event(row), row)
  }
}

///|
test "leaves required unknown event identities for the stage to reject (content.spec.ts:204)" {
  let unknown = migration_event("future", 0, 1, Json::object({}))
  assert_eq(@session_format.namespace_v3_opaque_event(unknown), unknown)
  let known = migration_event(
    "turn/start",
    0,
    1,
    json_of([("turn", Json::number(1.0))]),
  )
  assert_eq(@session_format.namespace_v3_opaque_event(known), known)
}
