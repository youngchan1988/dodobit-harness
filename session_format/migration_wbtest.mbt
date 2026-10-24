// Whitebox tests for the v3 -> v4 stage's source-preservation rules.
// Behavior cases mirror
// `packages/session/session-format-v3-to-v4/tests/migration.spec.ts` (220
// lines), reduced to the cases the stage itself decides.
//
// Deviation from the spec: TS's `transformRun` case has no counterpart (the
// port's chain carries no compact runs, see `chain.mbt`), and the seeded-chain
// reopen case belongs to the v4 codec stage (A10.3).

///|
/// The baseline unseeded v3 header.
fn migration_white_header() -> SessionFormatHeader {
  {
    version: 3,
    id: "identity",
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
/// One event at a chosen position.
fn migration_white_event(
  type_ : String,
  seq : Int,
  time : Int,
  data : Json,
) -> SessionFormatEvent {
  {
    type_,
    seq,
    time,
    data,
    ignorable: false,
    source_event_seqs: None,
    surface_op: None,
  }
}

///|
/// One retained log-only event.
fn migration_white_fact() -> SessionFormatEvent {
  migration_white_event(
    "feedback/record",
    0,
    2,
    Json::object({ "text": Json::string("retained") }),
  )
}

///|
/// One inherited end-seed marker.
fn migration_white_seed(seq : Int) -> SessionFormatEvent {
  migration_white_event(
    "session/end-seed",
    seq,
    3,
    Json::object({ "inherited": Json::boolean(true) }),
  )
}

///|
/// One active v3 delivery marker.
fn migration_white_delivery(
  version : Int?,
  session_id : String,
) -> SessionFormatEvent {
  let data : Map[String, Json] = {
    "sessionId": Json::string(session_id),
    "throughSeq": Json::number(0.0),
  }
  match version {
    Some(version) =>
      data["sessionFormatVersion"] = Json::number(version.to_double())
    None => ()
  }
  migration_white_event(
    "session-log-deepseek/delivery-accepted",
    1,
    3,
    Json::object(data),
  )
}

///|
/// Migrate one event list with no child evidence.
fn migration_white_run(
  header : SessionFormatHeader,
  events : Array[SessionFormatEvent],
  inherited_event_count : Int,
) -> Result[SessionFormatArtifact, SessionFormatError] {
  migrate_v3_artifact_to_v4({ header, inherited_event_count, events, }, [])
}

///|
/// Unwrap a migration result.
fn[T] migration_white_ok(result : Result[T, SessionFormatError]) -> T {
  match result {
    Ok(value) => value
    Err(error) => abort(error.message())
  }
}

///|
/// Require one refusal containing `needle`.
fn[T] migration_white_error(
  result : Result[T, SessionFormatError],
  needle : String,
) -> Unit {
  match result {
    Ok(_) => abort("expected a refusal containing " + needle)
    Err(error) => {
      let message = error.message()
      if !message.contains(needle) {
        abort("expected a refusal containing " + needle + ", got " + message)
      }
    }
  }
}

///|
test "rejects required V3 developer events while preserving ignorable events (migration.spec.ts:32)" {
  let rows : Array[SessionFormatEvent] = [
    migration_white_event(
      "turn/start",
      0,
      1,
      Json::object({ "turn": Json::number(1.0) }),
    ),
    migration_white_event(
      "step/start",
      1,
      2,
      Json::object({ "turn": Json::number(1.0), "step": Json::number(1.0) }),
    ),
    migration_white_event(
      "developer/message",
      2,
      3,
      Json::object({
        "turn": Json::number(1.0),
        "step": Json::number(1.0),
        "message": Json::object({
          "id": Json::string("developer"),
          "role": Json::string("developer"),
          "source": Json::object({ "kind": Json::string("tool-registry") }),
          "content": Json::array([]),
        }),
      }),
    ),
    migration_white_event(
      "step/end",
      3,
      4,
      Json::object({ "turn": Json::number(1.0), "step": Json::number(1.0) }),
    ),
    migration_white_event(
      "turn/end",
      4,
      5,
      Json::object({
        "turn": Json::number(1.0),
        "reason": Json::object({ "kind": Json::string("completed") }),
      }),
    ),
  ]
  migration_white_error(
    migration_white_run(migration_white_header(), rows, 0),
    "format v3 contains unknown event type \"developer/message\" at seq 2",
  )
  let ignorable : Array[SessionFormatEvent] = []
  for row in rows {
    if row.type_ == "developer/message" {
      ignorable.push({ ..row, ignorable: true, })
    } else {
      ignorable.push(row)
    }
  }
  let artifact = migration_white_ok(
    migration_white_run(migration_white_header(), ignorable, 0),
  )
  assert_eq(artifact.events[2].type_, "plugin:developer/message")
  assert_eq(artifact.events[2].data, rows[2].data)
  assert_eq(artifact.events[2].ignorable, true)
}

///|
test "rejects generic required V3 extensions (migration.spec.ts:47)" {
  let required = migration_white_event(
    "external/required",
    0,
    2,
    Json::object({ "text": Json::string("retained") }),
  )
  migration_white_error(
    migration_white_run(migration_white_header(), [required], 0),
    "format v3 contains unknown event type \"external/required\" at seq 0",
  )
  let artifact = migration_white_ok(
    migration_white_run(
      migration_white_header(),
      [{ ..required, ignorable: true, }],
      0,
    ),
  )
  assert_eq(artifact.events[0].type_, "plugin:external/required")
}

///|
test "changes only the header version and retains payloads and coordinates (migration.spec.ts:58)" {
  let fact = migration_white_fact()
  let marker = migration_white_delivery(Some(3), "identity")
  let artifact = migration_white_ok(
    migration_white_run(migration_white_header(), [fact, marker], 0),
  )
  assert_eq(artifact.header, { ..migration_white_header(), version: 4, })
  assert_eq(artifact.events, [fact, marker])
  assert_eq(artifact.inherited_event_count, 0)
  let empty = migration_white_ok(
    migration_white_run(migration_white_header(), [], 0),
  )
  assert_eq(empty.events, [])
  assert_eq(empty.inherited_event_count, 0)
}

///|
test "keeps interleaved stage state independent and derives an inherited cut unavailable before EOF (migration.spec.ts:70)" {
  let fact = migration_white_fact()
  let seed = migration_white_seed(1)
  let inherited_header = {
    ..migration_white_header(),
    is_seeded: true,
    parent_session: Some("ancestor"),
  }
  let inherited_migration = migration_white_ok(
    create_session_format_v3_to_v4([]),
  )
  let own_migration = migration_white_ok(create_session_format_v3_to_v4([]))
  let inherited = migration_white_ok(
    (inherited_migration.create_stage)({
      source_header: inherited_header,
      target_header: { ..inherited_header, version: 4, },
      source_inherited_event_count: None,
      source_kind: Decoded,
    }),
  )
  let own_stage = migration_white_ok(
    (own_migration.create_stage)({
      source_header: migration_white_header(),
      target_header: { ..migration_white_header(), version: 4, },
      source_inherited_event_count: Some(0),
      source_kind: Decoded,
    }),
  )
  assert_eq(inherited.header_inherited_event_count, None)
  assert_eq(own_stage.header_inherited_event_count, Some(0))
  let inherited_events : Array[SessionFormatEvent] = []
  let own_events : Array[SessionFormatEvent] = []
  let inherited_context : SessionFormatContext = {
    emit_event: fn(event) { inherited_events.push(event) },
  }
  let own_context : SessionFormatContext = {
    emit_event: fn(event) { own_events.push(event) },
  }
  migration_white_ok((inherited.transform_event)(fact, inherited_context))
  migration_white_ok((own_stage.transform_event)(fact, own_context))
  migration_white_ok((inherited.transform_event)(seed, inherited_context))
  assert_eq(migration_white_ok((own_stage.finish)(own_context)), 0)
  assert_eq(migration_white_ok((inherited.finish)(inherited_context)), 1)
  assert_eq(inherited_events, [fact, seed])
  assert_eq(own_events, [fact])
}

///|
test "rejects sparse sequences and inconsistent inheritance (migration.spec.ts:82)" {
  let fact = migration_white_fact()
  let seed = migration_white_seed(1)
  migration_white_error(
    migration_white_run(migration_white_header(), [{ ..fact, seq: 1, }], 0),
    "dense",
  )
  migration_white_error(
    migration_white_run(migration_white_header(), [fact, seed], 0),
    "unseeded",
  )
  migration_white_error(
    migration_white_run(
      { ..migration_white_header(), is_seeded: true, },
      [fact],
      0,
    ),
    "inherited event count",
  )
  migration_white_error(
    migration_white_run(
      { ..migration_white_header(), is_seeded: true, },
      [fact, seed],
      0,
    ),
    "disagrees",
  )
  migration_white_error(
    migration_white_run(
      { ..migration_white_header(), is_seeded: true, },
      [fact, migration_white_event("session/end-seed", 1, 3, Json::object({}))],
      0,
    ),
    "inherited event count",
  )
}

///|
test "refuses target-generation delivery while retaining other generations (migration.spec.ts:90)" {
  let fact = migration_white_fact()
  migration_white_error(
    migration_white_run(
      migration_white_header(),
      [fact, migration_white_delivery(Some(4), "identity")],
      0,
    ),
    "claims target format v4",
  )
  for version in [None, Some(0), Some(1), Some(2), Some(3), Some(5), Some(99)] {
    let marker = migration_white_delivery(version, "identity")
    let artifact = migration_white_ok(
      migration_white_run(migration_white_header(), [fact, marker], 0),
    )
    assert_eq(artifact.events[1], marker)
  }
}

///|
test "checks active V3 coordinates before the delivery becomes historical (migration.spec.ts:104)" {
  let fact = migration_white_fact()
  for through_seq in [-1.0, 1.0, 1.5] {
    let marker = migration_white_event(
      "session-log-deepseek/delivery-accepted",
      1,
      3,
      Json::object({
        "sessionId": Json::string("identity"),
        "throughSeq": Json::number(through_seq),
        "sessionFormatVersion": Json::number(3.0),
      }),
    )
    migration_white_error(
      migration_white_run(migration_white_header(), [fact, marker], 0),
      "throughSeq",
    )
  }
  let empty_id = migration_white_event(
    "session-log-deepseek/delivery-accepted",
    1,
    3,
    Json::object({
      "sessionId": Json::string(""),
      "throughSeq": Json::number(0.0),
      "sessionFormatVersion": Json::number(3.0),
    }),
  )
  migration_white_error(
    migration_white_run(migration_white_header(), [fact, empty_id], 0),
    "nonempty",
  )
  let historical = migration_white_event(
    "session-log-deepseek/delivery-accepted",
    1,
    3,
    Json::object({
      "sessionId": Json::string("ancestor"),
      "throughSeq": Json::number(500.0),
      "sessionFormatVersion": Json::number(2.0),
    }),
  )
  let artifact = migration_white_ok(
    migration_white_run(migration_white_header(), [fact, historical], 0),
  )
  assert_eq(artifact.events[1], historical)
}

///|
test "permits foreign active deliveries only inside a parent seed (migration.spec.ts:117)" {
  let fact = migration_white_fact()
  let foreign = migration_white_delivery(Some(3), "ancestor")
  migration_white_error(
    migration_white_run(migration_white_header(), [fact, foreign], 0),
    "wrong Session",
  )
  migration_white_error(
    migration_white_run(
      { ..migration_white_header(), parent_session: Some("ancestor"), },
      [fact, foreign],
      0,
    ),
    "wrong Session",
  )
  let seeded = {
    ..migration_white_header(),
    is_seeded: true,
    parent_session: Some("ancestor"),
  }
  let artifact = migration_white_ok(
    migration_white_run(seeded, [fact, foreign, migration_white_seed(2)], 2),
  )
  assert_eq(artifact.inherited_event_count, 2)
  migration_white_error(
    migration_white_run(
      { ..migration_white_header(), is_seeded: true, },
      [fact, foreign, migration_white_seed(2)],
      2,
    ),
    "wrong Session",
  )
  let trailing : Array[SessionFormatEvent] = [
    fact,
    migration_white_seed(1),
    { ..foreign, seq: 2, },
  ]
  migration_white_error(
    migration_white_run(seeded, trailing, 1),
    "wrong Session",
  )
}

///|
test "retains unknown ignorable values and refuses unknown required events (migration.spec.ts:127)" {
  let uninterpreted : SessionFormatEvent = {
    type_: "external/uninterpreted",
    seq: 0,
    time: -5,
    ignorable: true,
    data: Json::object({
      "nested": Json::object({ "seq": Json::number(40.0) }),
      "content": Json::array([Json::string("uninterpreted")]),
    }),
    source_event_seqs: Some([0]),
    surface_op: Some(Append),
  }
  let artifact = migration_white_ok(
    migration_white_run(migration_white_header(), [uninterpreted], 0),
  )
  assert_eq(artifact.events[0].type_, "plugin:external/uninterpreted")
  assert_eq(artifact.events[0].data, uninterpreted.data)
  assert_eq(artifact.events[0].time, -5)
  migration_white_error(
    migration_white_run(
      migration_white_header(),
      [{ ..uninterpreted, ignorable: false, }],
      0,
    ),
    "unknown event type",
  )
}
