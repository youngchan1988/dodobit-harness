// Experimental plugin records: an ignorable event family outside the modelled
// `SessionEventMap`.
// Behavior cases mirror
// `packages/core/session/tests/plugin-records.spec.ts`.
//
// Deviations declared once for this file:
// - `PluginRecordMap` is a declaration-merged TS map; the port has no merge
//   and stores `Json` payloads, so the spec's interface-typed request case
//   (and `plugin-records.type-test.ts`, a compile-time type test) collapses to
//   the same JSON snapshot every record takes.
// - `Object.isFrozen` has no counterpart: the payload is stored as a
//   `@util.snapshot_json_value` copy, and a caller-held `Json` is immutable by
//   construction, so the spec's mutation-after-append half is unrepresentable.
// - `Number.NaN` needs `moonbitlang/core/double`.

///|
/// Turn 1 open with one user message, so a record lands between
/// model-visible events. Source: `plugin-records.spec.ts:16` `openTurn`.
fn open_record_turn(
  session : @session.Session,
) -> Unit raise @session.SessionError {
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = appended(
    session,
    @session.UserMessage(user_message("m", "hello")),
    surface_op=@session.Append,
  )
}

///|
test "commits an ignorable record outside the model-visible surface (plugin-records.spec.ts:23)" {
  let session = detached_session("record")
  open_record_turn(session)
  let messages = session.derive_messages()
  let nodes = manager_nodes(session.surface())
  let data = Json::object({ "count": Json::number(1.0) })

  let record_seq = @session.append_plugin_record(
    session, "plugin:test/state", data,
  )

  assert_eq(record_seq, seq(2))
  let record = session.event_at(record_seq).unwrap()
  assert_eq(record.data, @session.Extension("plugin:test/state", data))
  assert_true(record.ignorable)
  assert_eq(session.derive_messages(), messages)
  assert_eq(manager_nodes(session.surface()), nodes)
}

///|
test "reads records back and leaves every other event unread (plugin-records.spec.ts:45)" {
  let session = detached_session("reader")
  open_record_turn(session)
  let payload = Json::array([Json::string("a"), Json::number(2.0)])
  let _ = @session.append_plugin_record(
    session, "plugin:test.bridge/entry_1", payload,
  )

  let read : Array[@session.PluginRecord?] = []
  for event in session.snapshot_events() {
    read.push(@session.plugin_record_of(event))
  }
  assert_eq(read.length(), 3)
  assert_true(read[0] is None)
  assert_true(read[1] is None)
  match read[2] {
    Some(record) => {
      assert_eq(record.record_type, "plugin:test.bridge/entry_1")
      assert_eq(record.seq, seq(2))
      assert_eq(record.data, payload)
    }
    None => fail("expected the plugin record")
  }
}

///|
test "snapshots a JSON request payload outside derived history (plugin-records.spec.ts:58)" {
  let session = detached_session("typed-request")
  let request = Json::object({
    "config": Json::object({
      "provider": Json::string("fixture"),
      "model": Json::string("fixture"),
    }),
    "messages": Json::array([
      Json::object({
        "role": Json::string("user"),
        "content": Json::array([
          Json::object({
            "type": Json::string("text"),
            "text": Json::string("Translate this fragment."),
          }),
        ]),
      }),
    ]),
  })
  let record_seq = @session.append_plugin_record(
    session, "plugin:test/request", request,
  )
  let event = session.event_at(record_seq).unwrap()
  assert_eq(event.data, @session.Extension("plugin:test/request", request))
  assert_eq(session.derive_messages(), [])
}

///|
test "does not read a known event, even one marked ignorable (plugin-records.spec.ts:81)" {
  let events = [
    event(0, @session.TurnStart({ turn: 1, })),
    { ..event(1, @session.TurnStart({ turn: 2, })), ignorable: true, },
  ]
  assert_eq(events.map(@session.plugin_record_of), [None, None])
}

///|
test "rejects record types outside the grammar without changing the log (plugin-records.spec.ts:93)" {
  let rejected = [
    "plugin:", "plugin:Test/state", "plugin:/state", "plugin:test/", "plugin:test//state",
    "plugin:-test", "plugin:test state", "turn/start",
  ]
  for type_name in rejected {
    let session = detached_session("grammar-\{type_name}")
    let message = rejection(() => {
      let _ = @session.append_plugin_record(
        session,
        type_name,
        Json::object({}),
      )
    })
    assert_eq(
      message,
      "plugin record type \"\{type_name}\" must be \"plugin:\" followed by lowercase slash-separated segments",
    )
    assert_eq(session.seq().value, 0)
  }
}

///|
test "rejects data that is not losslessly JSON-serializable (plugin-records.spec.ts:110)" {
  let session = detached_session("lossy")
  let message = rejection(() => {
    let _ = @session.append_plugin_record(
      session,
      "plugin:test/number",
      Json::number(@double.not_a_number),
    )
  })
  assert_eq(
    message, "plugin record \"plugin:test/number\" carries non-JSON-serializable data",
  )
  assert_eq(session.seq().value, 0)
}

///|
test "publishes a record to session/event observers and contains a reentrant record (plugin-records.spec.ts:118)" {
  let probe = store_with_warnings()
  let store = probe.0
  let warnings = probe.1
  let session = create_session(store, "observed-record")
  let heard : Array[@session.SessionEvent] = []
  store.on_event((observed, _event) => {
    let _ = @session.append_plugin_record(
      observed,
      "plugin:test/echo",
      Json::object({}),
    )
  })
  store.on_event((_observed, event) => heard.push(event))

  let _ = @session.append_plugin_record(
    session,
    "plugin:test/state",
    Json::object({ "count": Json::number(1.0) }),
  )

  assert_eq(heard.map(fn(event) { event.event_type() }), ["plugin:test/state"])
  assert_eq(session.seq().value, 1)
  assert_eq(warnings, [
    "session \"observed-record\": session/event listener threw: session append cannot reenter while another append is being published",
  ])
}

///|
test "carries records through a snapshot restore, a storage reopen, and a fork (plugin-records.spec.ts:137)" {
  let session = detached_session("source")
  open_record_turn(session)
  let payload = Json::object({ "count": Json::number(1.0) })
  let _ = @session.append_plugin_record(session, "plugin:test/state", payload)
  let events = session.snapshot_events()

  let restored = @session.Session::create(
    @session.session_id("restored"),
    seed=events,
    clock=test_clock(),
  )
  let reopened = @session.Session::from_restore(
    @session.session_id("source"),
    events,
    session.header,
    offset(0),
    @session.SharedFrozen,
    clock=test_clock(),
  )
  let child = @session.Session::create(
    @session.session_id("child"),
    seed=@session.build_fork_seed(events, seq(2)),
    clock=test_clock(),
  )
  for copy in [restored, reopened, child] {
    match @session.plugin_record_of(copy.snapshot_events()[2]) {
      Some(record) => {
        assert_eq(record.record_type, "plugin:test/state")
        assert_eq(record.seq, seq(2))
        assert_eq(record.data, payload)
      }
      None => fail("expected the carried plugin record")
    }
    assert_eq(copy.derive_messages(), session.derive_messages())
  }
}
