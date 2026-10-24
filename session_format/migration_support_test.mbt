// Shared fixtures for the v3 -> v4 migration tests.
//
// The blackbox test files of this package form one test package, so the
// fixtures below are written once and used by `sources_test.mbt`,
// `tool_role_test.mbt`, `content_tags_test.mbt`, `catalog_test.mbt`, and
// `interrupted_turn_test.mbt`.

///|
/// An unseeded v3 header with no optional members.
let migration_unseeded : @session_format.SessionFormatHeader = {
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

///|
/// One v3 header differing from the baseline only in lineage.
fn migration_header(
  is_seeded : Bool,
  parent_session : String?,
) -> @session_format.SessionFormatHeader {
  { ..migration_unseeded, is_seeded, parent_session, }
}

///|
/// One logical event with no optional envelope members.
fn migration_event(
  type_ : String,
  seq : Int,
  time : Int,
  data : Json,
) -> @session_format.SessionFormatEvent {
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
/// One logical event whose seq is its index and whose time is `seq + 10`.
fn migration_rows(
  rows : Array[(String, Json)],
) -> Array[@session_format.SessionFormatEvent] {
  let events : Array[@session_format.SessionFormatEvent] = []
  for index, row in rows {
    events.push(migration_event(row.0, index, index + 10, row.1))
  }
  events
}

///|
/// One detached artifact.
fn migration_artifact(
  header : @session_format.SessionFormatHeader,
  events : Array[@session_format.SessionFormatEvent],
  inherited_event_count : Int,
) -> @session_format.SessionFormatArtifact {
  { header, inherited_event_count, events, }
}

///|
/// Build one stage over the supplied evidence.
fn migration_stage(
  header : @session_format.SessionFormatHeader,
  children : Array[Json],
) -> @session_format.SessionFormatStage {
  let migration = expect_ok(
    @session_format.create_session_format_v3_to_v4(children),
  )
  expect_ok(
    (migration.create_stage)({
      source_header: header,
      target_header: { ..header, version: 4, },
      source_inherited_event_count: if header.is_seeded {
        None
      } else {
        Some(0)
      },
      source_kind: @session_format.Decoded,
    }),
  )
}

///|
/// Feed events through one stage and settle it, returning the emitted events
/// and the target cut.
fn migration_feed(
  stage : @session_format.SessionFormatStage,
  events : Array[@session_format.SessionFormatEvent],
) -> Result[
  (Array[@session_format.SessionFormatEvent], Int),
  @session_format.SessionFormatError,
] {
  let output : Array[@session_format.SessionFormatEvent] = []
  let context : @session_format.SessionFormatContext = {
    emit_event: fn(event) { output.push(event) },
  }
  for event in events {
    match (stage.transform_event)(event, context) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
  }
  match (stage.finish)(context) {
    Ok(cut) => Ok((output, cut))
    Err(error) => Err(error)
  }
}

///|
/// The emitted events of a successful stage run.
fn fed_events(
  stage : @session_format.SessionFormatStage,
  events : Array[@session_format.SessionFormatEvent],
) -> Array[@session_format.SessionFormatEvent] {
  let (output, _) = expect_ok(migration_feed(stage, events))
  output
}

///|
/// The target cut of a successful stage run.
fn fed_cut(
  stage : @session_format.SessionFormatStage,
  events : Array[@session_format.SessionFormatEvent],
) -> Int {
  let (_, cut) = expect_ok(migration_feed(stage, events))
  cut
}

///|
/// Unwrap a successful result or abort with the refusal text.
fn[T] expect_ok(result : Result[T, @session_format.SessionFormatError]) -> T {
  match result {
    Ok(value) => value
    Err(error) => abort(error.message())
  }
}

///|
/// Require one refusal whose text contains `needle`.
fn[T] expect_error(
  result : Result[T, @session_format.SessionFormatError],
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
/// A detached copy of one record with `key` set to `value`.
fn with_entry(
  record : Map[String, Json],
  key : String,
  value : Json,
) -> Map[String, Json] {
  let copy = record.copy()
  copy[key] = value
  copy
}

///|
/// A record from member pairs.
fn map_of(entries : Array[(String, Json)]) -> Map[String, Json] {
  let record : Map[String, Json] = Map([])
  for entry in entries {
    record[entry.0] = entry.1
  }
  record
}

///|
/// A JSON record from member pairs.
fn json_of(entries : Array[(String, Json)]) -> Json {
  Json::object(map_of(entries))
}

///|
/// An identity message transform.
fn identity_message(
  message : Map[String, Json],
) -> Result[Map[String, Json], @session_format.SessionFormatError] {
  Ok(message)
}
