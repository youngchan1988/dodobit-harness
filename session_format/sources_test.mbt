// Blackbox tests for the declared message traversal and the released plugin
// source conversion. Behavior cases mirror
// `packages/session/session-format-v3-to-v4/tests/sources.spec.ts` (102 lines).

///|
/// A v3 plugin source record.
fn plugin_source(plugin : String) -> Map[String, Json] {
  { "kind": Json::string("plugin"), "plugin": Json::string(plugin) }
}

///|
test "returns events whose data is not an object (sources.spec.ts:13)" {
  let row = migration_event("turn/start", 0, 1, Json::string("nope"))
  assert_eq(
    expect_ok(@session_format.map_event_messages(row, identity_message)),
    row,
  )
}

///|
test "transforms the user/message payload and preserves an unchanged event (sources.spec.ts:18)" {
  let message : Map[String, Json] = {
    "id": Json::string("u"),
    "role": Json::string("user"),
    "source": Json::object({ "kind": Json::string("user") }),
    "content": Json::array([]),
  }
  let row = migration_event("user/message", 0, 1, Json::object(message))
  assert_eq(
    expect_ok(@session_format.map_event_messages(row, identity_message)),
    row,
  )
  let renamed = expect_ok(
    @session_format.map_event_messages(row, fn(value) {
      Ok(with_entry(value, "id", Json::string("u2")))
    }),
  )
  assert_eq(
    renamed.data,
    Json::object(with_entry(message, "id", Json::string("u2"))),
  )
}

///|
test "transforms the message payload of system, assistant, and tool/result rows (sources.spec.ts:29)" {
  let message : Map[String, Json] = {
    "id": Json::string("s"),
    "role": Json::string("system"),
    "source": Json::object({ "kind": Json::string("system-prompt") }),
    "content": Json::array([]),
  }
  let data : Map[String, Json] = {
    "turn": Json::number(1.0),
    "step": Json::number(1.0),
    "message": Json::object(message),
  }
  let row = migration_event("system/message", 0, 1, Json::object(data))
  assert_eq(
    expect_ok(@session_format.map_event_messages(row, identity_message)),
    row,
  )
  let renamed = expect_ok(
    @session_format.map_event_messages(row, fn(value) {
      Ok(with_entry(value, "id", Json::string("s2")))
    }),
  )
  match renamed.data {
    Object(entries) =>
      assert_eq(
        entries.get("message"),
        Some(Json::object(with_entry(message, "id", Json::string("s2")))),
      )
    _ => abort("expected an object payload")
  }
}

///|
test "refuses a message payload that is not an object (sources.spec.ts:39)" {
  let row = migration_event(
    "system/message",
    0,
    1,
    Json::object({ "message": Json::string("nope") }),
  )
  expect_error(
    @session_format.map_event_messages(row, identity_message),
    "requires a message",
  )
}

///|
test "transforms message arrays on spliced and title-request rows (sources.spec.ts:43)" {
  let message : Map[String, Json] = {
    "id": Json::string("u"),
    "role": Json::string("user"),
    "source": Json::object({ "kind": Json::string("user") }),
    "content": Json::array([]),
  }
  let spliced = migration_event(
    "agent/inbox/spliced",
    0,
    1,
    Json::object({
      "target": Json::string("next-turn"),
      "start": Json::number(0.0),
      "inserted": Json::array([Json::object(message)]),
    }),
  )
  assert_eq(
    expect_ok(@session_format.map_event_messages(spliced, identity_message)),
    spliced,
  )
  let renamed = expect_ok(
    @session_format.map_event_messages(spliced, fn(value) {
      Ok(with_entry(value, "id", Json::string("u2")))
    }),
  )
  assert_eq(
    renamed.data,
    Json::object({
      "target": Json::string("next-turn"),
      "start": Json::number(0.0),
      "inserted": Json::array([
        Json::object(with_entry(message, "id", Json::string("u2"))),
      ]),
    }),
  )
  let title = migration_event(
    "session/title-llm-request",
    0,
    1,
    Json::object({ "messages": Json::array([Json::object(message)]) }),
  )
  assert_eq(
    expect_ok(@session_format.map_event_messages(title, identity_message)),
    title,
  )
  let converted = expect_ok(
    @session_format.map_event_messages(title, fn(value) {
      Ok(with_entry(value, "id", Json::string("u2")))
    }),
  )
  match converted.data {
    Object(entries) =>
      assert_eq(
        entries.get("messages"),
        Some(
          Json::array([
            Json::object(with_entry(message, "id", Json::string("u2"))),
          ]),
        ),
      )
    _ => abort("expected an object payload")
  }
}

///|
test "refuses a message array that is not an array and members that are not objects (sources.spec.ts:56)" {
  let not_array = migration_event(
    "agent/inbox/spliced",
    0,
    1,
    Json::object({ "inserted": Json::string("nope") }),
  )
  expect_error(
    @session_format.map_event_messages(not_array, identity_message),
    "requires message array",
  )
  let not_objects = migration_event(
    "agent/inbox/spliced",
    0,
    1,
    Json::object({ "inserted": Json::array([Json::string("nope")]) }),
  )
  expect_error(
    @session_format.map_event_messages(not_objects, identity_message),
    "requires message objects",
  )
}

///|
test "returns unrelated events unchanged (sources.spec.ts:62)" {
  let row = migration_event(
    "turn/start",
    0,
    1,
    Json::object({ "turn": Json::number(1.0) }),
  )
  assert_eq(
    expect_ok(@session_format.map_event_messages(row, identity_message)),
    row,
  )
}

///|
test "rewrites renamed and role-sensitive producers, dropping the plugin field (sources.spec.ts:69)" {
  let ptc = expect_ok(
    @session_format.rewrite_plugin_source(
      plugin_source("tools-ptc"),
      1,
      Some("user"),
    ),
  )
  assert_eq(ptc, { "kind": Json::string("ptc-mode") })
  let code_mode = expect_ok(
    @session_format.rewrite_plugin_source(
      plugin_source("tools-code-mode"),
      1,
      Some("user"),
    ),
  )
  assert_eq(code_mode, { "kind": Json::string("ptc-mode") })
  let system_prompt = expect_ok(
    @session_format.rewrite_plugin_source(
      plugin_source("@deepseek-ai/dsh-system-prompt"),
      1,
      Some("system"),
    ),
  )
  assert_eq(system_prompt, { "kind": Json::string("system-prompt") })
  let user_prompt = expect_ok(
    @session_format.rewrite_plugin_source(
      plugin_source("@deepseek-ai/dsh-system-prompt"),
      1,
      Some("user"),
    ),
  )
  assert_eq(user_prompt, { "kind": Json::string("runtime-context") })
  let external = expect_ok(
    @session_format.rewrite_plugin_source(
      with_entry(plugin_source("external"), "extra", Json::boolean(true)),
      1,
      Some("user"),
    ),
  )
  assert_eq(external, {
    "kind": Json::string("plugin:external"),
    "extra": Json::boolean(true),
  })
}

///|
test "refuses a plugin field that is not a string (sources.spec.ts:81)" {
  expect_error(
    @session_format.rewrite_plugin_source(
      { "kind": Json::string("plugin"), "plugin": Json::null() },
      3,
      Some("user"),
    ),
    "not canonical",
  )
  expect_error(
    @session_format.rewrite_plugin_source(
      { "kind": Json::string("plugin"), "plugin": Json::number(7.0) },
      3,
      Some("user"),
    ),
    "not canonical",
  )
}

///|
test "namespaces external plugin names while retaining released first-party producers (sources.spec.ts:86)" {
  for
    plugin in [
      "plugin", "user", "model", "tool", "system-prompt", "runtime-context", "compact-checkpoint",
      "ptc-mode", "compact-basic", "auto-review",
    ] {
    assert_eq(
      expect_ok(
        @session_format.rewrite_plugin_source(
          plugin_source(plugin),
          3,
          Some("user"),
        ),
      ),
      { "kind": Json::string("plugin:" + plugin) },
    )
  }
  let instructions = expect_ok(
    @session_format.rewrite_plugin_source(
      with_entry(
        with_entry(
          plugin_source("agent-instructions"),
          "form",
          Json::string("instructions"),
        ),
        "changes",
        Json::array([]),
      ),
      3,
      Some("user"),
    ),
  )
  assert_eq(instructions, {
    "kind": Json::string("agent-instructions"),
    "form": Json::string("instructions"),
    "changes": Json::array([]),
  })
  let jobs = expect_ok(
    @session_format.rewrite_plugin_source(
      plugin_source("tool-jobs"),
      3,
      Some("user"),
    ),
  )
  assert_eq(jobs, { "kind": Json::string("tool-jobs") })
  let prompt = expect_ok(
    @session_format.rewrite_plugin_source(
      plugin_source("@deepseek-ai/dsh-system-prompt"),
      3,
      Some("system"),
    ),
  )
  assert_eq(prompt, { "kind": Json::string("system-prompt") })
}

///|
test "prefixes the complete external plugin name (sources.spec.ts:98)" {
  for
    name in ["", "acme", "plugin:x", "source:x", "message", "x/y", "__proto__"] {
    assert_eq(
      expect_ok(
        @session_format.rewrite_plugin_source(
          plugin_source(name),
          1,
          Some("user"),
        ),
      ),
      { "kind": Json::string("plugin:" + name) },
    )
  }
}

///|
test "preserves direct source kinds and their metadata (sources.spec.ts:103)" {
  for
    kind in [
      "acme", "plugin:acme", "source:acme", "message", "x/y", "__proto__",
    ] {
    let source = with_entry(
      { "kind": Json::string(kind) },
      "payload",
      Json::object({
        "kind": Json::string("plugin"),
        "plugin": Json::string(kind),
      }),
    )
    assert_eq(
      expect_ok(
        @session_format.rewrite_v3_message_source(source, 1, Some("user")),
      ),
      source,
    )
  }
}

///|
test "preserves native V3 sources and converts plugin wrappers (sources.spec.ts:109)" {
  let tool : Map[String, Json] = {
    "kind": Json::string("tool"),
    "callId": Json::string("call"),
    "extra": Json::boolean(true),
  }
  assert_eq(
    expect_ok(@session_format.rewrite_v3_message_source(tool, 1, Some("user"))),
    tool,
  )
  assert_eq(
    expect_ok(
      @session_format.rewrite_v3_message_source(
        plugin_source("compact"),
        1,
        Some("user"),
      ),
    ),
    { "kind": Json::string("compact-checkpoint") },
  )
}

///|
test "rejects type-invalid source kinds (sources.spec.ts:113)" {
  for kind in [Json::null(), Json::number(0.0), Json::string("")] {
    expect_error(
      @session_format.rewrite_v3_message_source(
        { "kind": kind },
        1,
        Some("user"),
      ),
      "requires a nonempty kind",
    )
  }
}

///|
test "exposes the released v3 event vocabulary without sharing it (open-vocabulary.spec.ts:1)" {
  let types = @session_format.released_v3_event_types()
  assert_true(types.contains("turn/start"))
  assert_true(types.contains("session/end-seed"))
  // A type the released v3 reader never understood is absent by construction.
  assert_false(types.contains("developer/message"))
  assert_eq(types.length(), 58)
  types.push("future/event")
  assert_false(
    @session_format.released_v3_event_types().contains("future/event"),
  )
}

///|
test "rewrites a message source in place and leaves a sourceless message alone" {
  let message = map_of([
    ("id", Json::string("u")),
    ("role", Json::string("user")),
    (
      "source",
      Json::object({
        "kind": Json::string("plugin"),
        "plugin": Json::string("compact"),
      }),
    ),
    ("content", Json::array([])),
  ])
  let converted = expect_ok(
    @session_format.rewrite_v3_message_sources(message, 1),
  )
  assert_eq(
    converted.get("source"),
    Some(Json::object({ "kind": Json::string("compact-checkpoint") })),
  )
  assert_eq(converted.get("id"), Some(Json::string("u")))
  let sourceless = map_of([
    ("id", Json::string("u")),
    ("role", Json::string("user")),
  ])
  assert_eq(
    expect_ok(@session_format.rewrite_v3_message_sources(sourceless, 1)),
    sourceless,
  )
}
