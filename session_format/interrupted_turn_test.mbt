// Blackbox tests for interrupted-turn repair and reference renumbering.
// Behavior cases mirror
// `packages/session/session-format-v3-to-v4/tests/interrupted-turn.spec.ts`
// (160 lines).
//
// Deviation from the spec: the TS cases run the migration through a full
// restore, so a restart that the stage leaves alone is still refused by the v4
// lifecycle validator ("turn/start does not open the expected turn",
// "unresolved", an unsettled compaction). That validator is stage A10.3's
// `relationships` module. This file therefore pins the decision the migration
// itself owns — which restarts get a `turn/end` inserted — and the cut and
// reference results that follow from it.

///|
/// One user message.
fn interrupt_user(id : String) -> Json {
  json_of([
    ("id", Json::string(id)),
    ("role", Json::string("user")),
    ("source", Json::object({ "kind": Json::string("user") })),
    (
      "content",
      Json::array([
        json_of([("type", Json::string("text")), ("text", Json::string(id))]),
      ]),
    ),
  ])
}

///|
/// The turn/start row of one turn.
fn interrupt_start(turn : Int) -> (String, Json) {
  ("turn/start", json_of([("turn", Json::number(turn.to_double()))]))
}

///|
/// The turn/end row of one completed turn.
fn interrupt_end(turn : Int) -> (String, Json) {
  (
    "turn/end",
    json_of([
      ("turn", Json::number(turn.to_double())),
      ("reason", json_of([("kind", Json::string("completed"))])),
    ]),
  )
}

///|
/// The next-turn splice row.
fn interrupt_splice() -> (String, Json) {
  (
    "agent/inbox/spliced",
    json_of([
      ("target", Json::string("next-turn")),
      ("inserted", Json::array([interrupt_user("next")])),
    ]),
  )
}

///|
/// The shared prefix: turn 1 opens and closes its step, then splices a
/// next-turn message.
fn interrupt_prefix() -> Array[(String, Json)] {
  [
    interrupt_start(1),
    (
      "step/start",
      json_of([("turn", Json::number(1.0)), ("step", Json::number(1.0))]),
    ),
    (
      "step/end",
      json_of([("turn", Json::number(1.0)), ("step", Json::number(1.0))]),
    ),
    interrupt_splice(),
  ]
}

///|
/// The inserted `turn/end` payload of an interruption.
fn interruption(turn : Int) -> Json {
  json_of([
    ("turn", Json::number(turn.to_double())),
    ("reason", json_of([("kind", Json::string("interrupted"))])),
  ])
}

///|
/// The prefix without its next-turn splice: the turn is still open.
fn interrupt_open_prefix() -> Array[(String, Json)] {
  [
    interrupt_start(1),
    (
      "step/start",
      json_of([("turn", Json::number(1.0)), ("step", Json::number(1.0))]),
    ),
    (
      "step/end",
      json_of([("turn", Json::number(1.0)), ("step", Json::number(1.0))]),
    ),
  ]
}

///|
/// The prefix with its first step still open.
fn interrupt_step_open_prefix() -> Array[(String, Json)] {
  [
    interrupt_start(1),
    (
      "step/start",
      json_of([("turn", Json::number(1.0)), ("step", Json::number(1.0))]),
    ),
  ]
}

///|
/// One row list with `tail` appended.
fn append_rows(
  head : Array[(String, Json)],
  tail : Array[(String, Json)],
) -> Array[(String, Json)] {
  let rows : Array[(String, Json)] = head.copy()
  for row in tail {
    rows.push(row)
  }
  rows
}

///|
/// The seq of every event of the settled output.
fn event_seqs(events : Array[@session_format.SessionFormatEvent]) -> Array[Int] {
  let seqs : Array[Int] = []
  for event in events {
    seqs.push(event.seq)
  }
  seqs
}

///|
test "closes an interrupted turn at the next-turn restart and renumbers the tail (interrupted-turn.spec.ts:24)" {
  let source = migration_rows(
    append_rows(interrupt_prefix(), [interrupt_start(2), interrupt_end(2)]),
  )
  let events = fed_events(
    migration_stage(migration_header(false, None), []),
    source,
  )
  assert_eq(events.length(), 7)
  assert_eq(events[4].type_, "turn/end")
  assert_eq(events[4].seq, 4)
  assert_eq(events[4].time, source[4].time)
  assert_eq(events[4].data, interruption(1))
  assert_eq(events[5].type_, "turn/start")
  assert_eq(events[5].seq, 5)
  assert_eq(events[5].data, source[4].data)
  assert_eq(events[6].seq, 6)
  assert_eq(events[6].data, source[5].data)
  assert_eq(event_seqs(events), [0, 1, 2, 3, 4, 5, 6])
}

///|
test "retains open tails and balanced turns, repairing each evidenced restart (interrupted-turn.spec.ts:37)" {
  let tail = migration_rows(interrupt_prefix())
  assert_eq(
    fed_events(migration_stage(migration_header(false, None), []), tail),
    tail,
  )
  let balanced = migration_rows(
    append_rows(interrupt_prefix(), [
      interrupt_end(1),
      interrupt_start(2),
      interrupt_end(2),
    ]),
  )
  assert_eq(
    fed_events(migration_stage(migration_header(false, None), []), balanced),
    balanced,
  )
  let twice = fed_events(
    migration_stage(migration_header(false, None), []),
    migration_rows(
      append_rows(interrupt_prefix(), [
        interrupt_start(2),
        interrupt_splice(),
        interrupt_start(3),
        interrupt_end(3),
      ]),
    ),
  )
  let endings = twice.filter(fn(event) { event.type_ == "turn/end" })
  assert_eq(endings.length(), 3)
  assert_eq(endings[0].data, interruption(1))
  assert_eq(endings[1].data, interruption(2))
  assert_eq(
    endings[2].data,
    json_of([
      ("turn", Json::number(3.0)),
      ("reason", json_of([("kind", Json::string("completed"))])),
    ]),
  )
  assert_eq(event_seqs(twice), [0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
}

///|
test "inserts no turn/end without independent restart evidence (interrupted-turn.spec.ts:48)" {
  let cases : Array[(String, Array[(String, Json)])] = [
    ("repeated turn", append_rows(interrupt_prefix(), [interrupt_start(1)])),
    ("skipped turn", append_rows(interrupt_prefix(), [interrupt_start(3)])),
    (
      "empty splice",
      append_rows(interrupt_open_prefix(), [
        (
          "agent/inbox/spliced",
          json_of([
            ("target", Json::string("next-turn")),
            ("inserted", Json::array([])),
          ]),
        ),
        interrupt_start(2),
      ]),
    ),
    (
      "step splice",
      append_rows(interrupt_open_prefix(), [
        (
          "agent/inbox/spliced",
          json_of([
            ("target", Json::string("next-step")),
            ("inserted", Json::array([interrupt_user("next")])),
          ]),
        ),
        interrupt_start(2),
      ]),
    ),
    (
      "nonadjacent splice",
      append_rows(interrupt_prefix(), [
        ("feedback/record", Json::object({})),
        interrupt_start(2),
      ]),
    ),
    (
      "open step",
      append_rows(interrupt_step_open_prefix(), [
        interrupt_splice(),
        interrupt_start(2),
      ]),
    ),
  ]
  for entry in cases {
    let source = migration_rows(entry.1)
    let stage = migration_stage(migration_header(false, None), [])
    let fed = migration_feed(stage, source)
    let events = match fed {
      Ok((output, _)) => output
      Err(error) => abort(entry.0 + ": " + error.message())
    }
    let interruptions = events.filter(fn(event) {
      event.type_ == "turn/end" && event.data == interruption(1)
    })
    if interruptions.length() > 0 {
      abort("expected no interruption for " + entry.0)
    }
  }
  // A restart after an unsettled compaction is still repaired here; the v4
  // lifecycle validator, not this stage, is what refuses the resulting
  // Session (`interrupted-turn.spec.ts:57`).
  let unsettled = fed_events(
    migration_stage(migration_header(false, None), []),
    migration_rows([
      interrupt_start(1),
      (
        "compaction/start",
        json_of([
          ("compactionId", Json::string("c")),
          ("turn", Json::number(1.0)),
        ]),
      ),
      interrupt_splice(),
      interrupt_start(2),
    ]),
  )
  let interruptions = unsettled.filter(fn(event) {
    event.type_ == "turn/end" && event.data == interruption(1)
  })
  assert_eq(interruptions.length(), 1)
}

///|
test "remaps both sides of a restart through compaction, replacement, commands, and titles (interrupted-turn.spec.ts:62)" {
  let title_message = with_entry_map(
    interrupt_user("captured seq 4"),
    "source",
    Json::object({ "kind": Json::string("dsh-session-title-llm") }),
  )
  let source : Array[@session_format.SessionFormatEvent] = [
    migration_event("turn/start", 0, 10, json_of([("turn", Json::number(1.0))])),
    {
      ..migration_event("user/message", 1, 11, interrupt_user("before")),
      surface_op: Some(@session_format.Append),
    },
    migration_event(
      "agent/inbox/spliced",
      2,
      12,
      json_of([
        ("target", Json::string("next-turn")),
        ("inserted", Json::array([interrupt_user("next")])),
      ]),
    ),
    migration_event("turn/start", 3, 13, json_of([("turn", Json::number(2.0))])),
    {
      ..migration_event("user/message", 4, 14, interrupt_user("after")),
      surface_op: Some(@session_format.Append),
    },
    migration_event(
      "compaction/start",
      5,
      15,
      json_of([("compactionId", Json::string("c")), ("turn", Json::number(2.0))]),
    ),
    migration_event(
      "compaction/summary",
      6,
      16,
      json_of([
        ("compactionId", Json::string("c")),
        (
          "summary",
          Json::array([
            json_of([
              ("type", Json::string("text")),
              ("text", Json::string("summary")),
            ]),
          ]),
        ),
        (
          "shadowedRange",
          json_of([("start", Json::number(1.0)), ("end", Json::number(4.0))]),
        ),
        ("shadowedSeqs", Json::array([Json::number(1.0), Json::number(4.0)])),
        ("shadowedTokenCount", Json::number(1.0)),
        ("provider", Json::string("mock")),
        ("model", Json::string("mock")),
      ]),
    ),
    {
      ..migration_event(
        "user/message",
        7,
        17,
        with_entry_map(
          interrupt_user("checkpoint"),
          "source",
          json_of([
            ("kind", Json::string("plugin")),
            ("plugin", Json::string("compact")),
            ("compactionId", Json::string("c")),
          ]),
        ),
      ),
      surface_op: Some(@session_format.Replace(start_seq=1, end_seq=4)),
      source_event_seqs: Some([1, 4, 5, 6]),
    },
    migration_event(
      "compaction/end",
      8,
      18,
      json_of([("compactionId", Json::string("c")), ("turn", Json::number(2.0))]),
    ),
    migration_event(
      "command/run",
      9,
      19,
      json_of([
        ("commandId", Json::string("cmd")),
        ("name", Json::string("test")),
        ("source", Json::object({ "kind": Json::string("user") })),
      ]),
    ),
    migration_event(
      "command/done",
      10,
      20,
      json_of([
        ("commandId", Json::string("cmd")),
        ("kind", Json::string("success")),
        ("sourceEventSeq", Json::number(7.0)),
      ]),
    ),
    migration_event(
      "session/title",
      11,
      21,
      json_of([
        ("title", Json::string("title")),
        ("source", Json::object({ "kind": Json::string("generated") })),
        ("messageSeqs", Json::array([Json::number(1.0), Json::number(4.0)])),
      ]),
    ),
    migration_event(
      "session/title-llm-request",
      12,
      22,
      json_of([
        ("messageSeqs", Json::array([Json::number(1.0), Json::number(4.0)])),
        ("messages", Json::array([title_message])),
      ]),
    ),
    migration_event(
      "session-log-deepseek/delivery-accepted",
      13,
      23,
      json_of([
        ("sessionId", Json::string("identity")),
        ("sessionFormatVersion", Json::number(3.0)),
        ("throughSeq", Json::number(12.0)),
      ]),
    ),
    {
      ..migration_event(
        "user/message",
        14,
        24,
        with_entry_map(
          interrupt_user("capture"),
          "source",
          json_of([
            ("kind", Json::string("plugin")),
            ("plugin", Json::string("session-reference")),
            ("sessionId", Json::string("other")),
            ("seq", Json::number(4.0)),
            ("sessionFormatVersion", Json::number(3.0)),
          ]),
        ),
      ),
      surface_op: Some(@session_format.Append),
    },
    {
      ..migration_event(
        "external/uninterpreted",
        15,
        25,
        json_of([("seq", Json::number(4.0))]),
      ),
      ignorable: true,
      source_event_seqs: Some([4]),
      surface_op: Some(@session_format.Append),
    },
    migration_event(
      "turn/end",
      16,
      26,
      json_of([
        ("turn", Json::number(2.0)),
        ("reason", json_of([("kind", Json::string("completed"))])),
      ]),
    ),
  ]
  let events = fed_events(
    migration_stage(migration_header(false, None), []),
    source,
  )
  assert_eq(events.length(), 18)
  match events[7].data {
    Object(data) => {
      assert_eq(
        data.get("shadowedRange"),
        Some(
          json_of([("start", Json::number(1.0)), ("end", Json::number(5.0))]),
        ),
      )
      assert_eq(
        data.get("shadowedSeqs"),
        Some(Json::array([Json::number(1.0), Json::number(5.0)])),
      )
    }
    _ => abort("expected a compaction summary payload")
  }
  assert_eq(events[8].source_event_seqs, Some([1, 5, 6, 7]))
  assert_eq(
    events[8].surface_op,
    Some(@session_format.Replace(start_seq=1, end_seq=5)),
  )
  match events[8].data {
    Object(data) =>
      assert_eq(
        data.get("source"),
        Some(
          Json::object({
            "kind": Json::string("compact-checkpoint"),
            "compactionId": Json::string("c"),
          }),
        ),
      )
    _ => abort("expected a checkpoint payload")
  }
  match events[11].data {
    Object(data) =>
      assert_eq(data.get("sourceEventSeq"), Some(Json::number(8.0)))
    _ => abort("expected a command payload")
  }
  match events[12].data {
    Object(data) =>
      assert_eq(
        data.get("messageSeqs"),
        Some(Json::array([Json::number(1.0), Json::number(5.0)])),
      )
    _ => abort("expected a title payload")
  }
  match events[13].data {
    Object(data) => {
      assert_eq(
        data.get("messageSeqs"),
        Some(Json::array([Json::number(1.0), Json::number(5.0)])),
      )
      assert_eq(data.get("messages"), Some(Json::array([title_message])))
    }
    _ => abort("expected a title request payload")
  }
  assert_eq(events[14].data, source[13].data)
  match events[15].data {
    Object(data) =>
      assert_eq(
        data.get("source"),
        Some(
          Json::object({
            "kind": Json::string("session-reference"),
            "sessionId": Json::string("other"),
            "seq": Json::number(4.0),
            "sessionFormatVersion": Json::number(3.0),
          }),
        ),
      )
    _ => abort("expected a captured message payload")
  }
  assert_eq(events[16].type_, "plugin:external/uninterpreted")
  assert_eq(events[16].seq, 16)
  assert_eq(events[16].data, source[15].data)
  assert_eq(events[16].source_event_seqs, Some([4]))
}

///|
test "remaps image offload targets while retaining occurrence indexes (interrupted-turn.spec.ts:112)" {
  let image = content_image()
  let source = migration_rows(
    append_rows(interrupt_prefix(), [
      interrupt_start(2),
      (
        "user/message",
        with_entry_map(
          interrupt_user("picture"),
          "content",
          Json::array([image]),
        ),
      ),
      (
        "image/offload",
        json_of([
          (
            "targets",
            Json::array([
              json_of([
                ("seq", Json::number(5.0)),
                ("imageIndexes", Json::array([Json::number(0.0)])),
              ]),
            ]),
          ),
        ]),
      ),
      interrupt_end(2),
    ]),
  )
  let events = fed_events(
    migration_stage(migration_header(false, None), []),
    source,
  )
  assert_eq(
    events[7].data,
    json_of([
      (
        "targets",
        Json::array([
          json_of([
            ("seq", Json::number(6.0)),
            ("imageIndexes", Json::array([Json::number(0.0)])),
          ]),
        ]),
      ),
    ]),
  )
}

///|
test "remaps the final inherited cut and validates delivery ownership in source coordinates (interrupted-turn.spec.ts:127)" {
  let seeded = migration_header(true, Some("parent"))
  let marker = (
    "session/end-seed",
    json_of([("inherited", Json::boolean(true))]),
  )
  let foreign = (
    "session-log-deepseek/delivery-accepted",
    json_of([
      ("sessionId", Json::string("parent")),
      ("throughSeq", Json::number(4.0)),
      ("sessionFormatVersion", Json::number(3.0)),
    ]),
  )
  let first = migration_rows(
    append_rows(interrupt_prefix(), [
      interrupt_start(2),
      foreign,
      interrupt_end(2),
      marker,
    ]),
  )
  assert_eq(fed_cut(migration_stage(seeded, []), first), 8)
  let second = migration_rows(
    append_rows(interrupt_prefix(), [
      interrupt_start(2),
      marker,
      foreign,
      marker,
    ]),
  )
  assert_eq(fed_cut(migration_stage(seeded, []), second), 8)
  let third = migration_rows(
    append_rows(interrupt_prefix(), [
      interrupt_end(1),
      marker,
      interrupt_start(2),
      interrupt_splice(),
      interrupt_start(3),
    ]),
  )
  assert_eq(fed_cut(migration_stage(seeded, []), third), 5)
  let fourth = migration_rows(
    append_rows(interrupt_prefix(), [interrupt_start(2), marker, foreign]),
  )
  expect_error(
    migration_feed(migration_stage(seeded, []), fourth),
    "wrong Session",
  )
}

///|
test "remaps prune ranges and optional command references (interrupted-turn.spec.ts:143)" {
  let prune = @session_format.remap_v3_references(
    migration_event(
      "compaction/prune",
      2,
      1,
      json_of([
        (
          "shadowedRange",
          json_of([("start", Json::number(0.0)), ("end", Json::number(1.0))]),
        ),
        ("shadowedSeqs", Json::array([Json::number(0.0), Json::number(1.0)])),
      ]),
    ),
    3,
    [0, 2],
  )
  assert_eq(
    expect_ok(prune).data,
    json_of([
      (
        "shadowedRange",
        json_of([("start", Json::number(0.0)), ("end", Json::number(2.0))]),
      ),
      ("shadowedSeqs", Json::array([Json::number(0.0), Json::number(2.0)])),
    ]),
  )
  let command = expect_ok(
    @session_format.remap_v3_references(
      migration_event(
        "command/done",
        1,
        1,
        json_of([
          ("commandId", Json::string("c")),
          ("kind", Json::string("error")),
        ]),
      ),
      2,
      [0],
    ),
  )
  assert_eq(
    command.data,
    json_of([("commandId", Json::string("c")), ("kind", Json::string("error"))]),
  )
  let uninterpreted = expect_ok(
    @session_format.remap_v3_references(
      migration_event("feedback/record", 1, 1, Json::null()),
      2,
      [0],
    ),
  )
  assert_eq(uninterpreted.data, Json::null())
}

///|
test "refuses malformed source references after insertion (interrupted-turn.spec.ts:152)" {
  let cases : Array[(String, Json)] = [
    ("command/done", Json::null()),
    ("command/done", json_of([("sourceEventSeq", Json::number(2.0))])),
    ("command/done", json_of([("sourceEventSeq", Json::number(-1.0))])),
    ("session/title", json_of([("messageSeqs", Json::null())])),
    ("image/offload", json_of([("targets", Json::null())])),
    ("image/offload", json_of([("targets", Json::array([Json::null()]))])),
  ]
  for entry in cases {
    let event = migration_event(entry.0, 2, 1, entry.1)
    match @session_format.remap_v3_references(event, 3, [0, 2]) {
      Ok(_) => abort("expected a refusal for " + entry.0)
      Err(error) => {
        let message = error.message()
        if message.length() == 0 {
          abort("expected a diagnostic")
        }
      }
    }
  }
}
