// Whitebox tests for the v3 physical row codec.
// Behavior cases mirror
// `packages/session/session-format-v1-to-v2/tests/codec.spec.ts` (294 lines),
// re-expressed over the v3 framing this package reads.

///|
/// The minimal physical header image.
fn minimal_header() -> Json {
  Json::object({
    "type": Json::string("session"),
    "version": Json::number(3.0),
    "id": Json::string("codec"),
    "createdAt": Json::number(1.0),
    "isSeeded": Json::boolean(false),
    "delegationDepth": Json::number(0.0),
  })
}

///|
/// A header image with every optional member.
fn full_header() -> Json {
  Json::object({
    "type": Json::string("session"),
    "version": Json::number(3.0),
    "id": Json::string("codec"),
    "createdAt": Json::number(1.0),
    "cwd": Json::string("/work"),
    "parentSession": Json::string("parent"),
    "isSeeded": Json::boolean(false),
    "origin": Json::string("subagent"),
    "delegationDepth": Json::number(0.0),
    "agentPreset": Json::string("default"),
  })
}

///|
/// The minimal header image with a seeded lineage.
fn seeded_header() -> Json {
  Json::object({
    "type": Json::string("session"),
    "version": Json::number(3.0),
    "id": Json::string("seeded"),
    "createdAt": Json::number(1.0),
    "isSeeded": Json::boolean(true),
    "delegationDepth": Json::number(0.0),
  })
}

///|
/// One ordinary log-only row.
fn feedback(seq : Int) -> Json {
  Json::object({
    "type": Json::string("feedback/record"),
    "seq": Json::number(seq.to_double()),
    "time": Json::number((seq + 1).to_double()),
    "data": Json::object({ "text": Json::string("feedback-" + seq.to_string()) }),
  })
}

///|
/// One surface row with optional stored source-event references.
fn user_message(seq : Int, source_event_seqs : Json?) -> Json {
  let fields : Map[String, Json] = {
    "type": Json::string("user/message"),
    "seq": Json::number(seq.to_double()),
    "time": Json::number((seq + 1).to_double()),
    "data": Json::object({
      "id": Json::string("user-" + seq.to_string()),
      "role": Json::string("user"),
      "content": Json::array([
        Json::object({
          "type": Json::string("text"),
          "text": Json::string("text"),
        }),
      ]),
      "source": Json::object({ "kind": Json::string("user") }),
    }),
    "surfaceOp": Json::string("append"),
  }
  match source_event_seqs {
    Some(value) => fields["sourceEventSeqs"] = value
    None => ()
  }
  Json::object(fields)
}

///|
/// One `turn/end` row.
fn turn_end(seq : Int) -> Json {
  Json::object({
    "type": Json::string("turn/end"),
    "seq": Json::number(seq.to_double()),
    "time": Json::number(1.0),
    "data": Json::object({
      "turn": Json::number(1.0),
      "reason": Json::object({ "kind": Json::string("completed") }),
    }),
  })
}

///|
/// One `session/end-seed` row.
fn seed_marker(seq : Int, data : Json) -> Json {
  Json::object({
    "type": Json::string("session/end-seed"),
    "seq": Json::number(seq.to_double()),
    "time": Json::number((seq + 1).to_double()),
    "data": data,
  })
}

///|
/// The diagnostic text of a header failure, or an empty string.
fn header_error(value : Json) -> String {
  match decode_header(value) {
    Ok(_) => ""
    Err(error) => error.message()
  }
}

///|
/// Decode one artifact or fail the test with its diagnostic.
fn decoded(
  header : Json,
  rows : Array[Json],
  recovery : SessionFormatRecovery,
) -> SessionFormatArtifact {
  match decode_artifact(header, rows, recovery) {
    Ok(artifact) => artifact
    Err(error) => abort(error.message())
  }
}

///|
/// The diagnostic text of a decode failure, or an empty string.
fn decode_error(
  header : Json,
  rows : Array[Json],
  recovery : SessionFormatRecovery,
) -> String {
  match decode_artifact(header, rows, recovery) {
    Ok(_) => ""
    Err(error) => error.message()
  }
}

///|
/// A copy of one physical header with one member replaced.
fn header_with(key : String, value : Json) -> Json {
  let entries = match minimal_header() {
    Object(entries) => entries
    _ => abort("expected object")
  }
  entries[key] = value
  Json::object(entries)
}

// ---------------------------------------------------------------------------
// Headers

///|
test "round-trips the minimal and complete optional header images (codec.spec.ts:99)" {
  match decode_header(minimal_header()) {
    Ok(header) => {
      assert_eq(header, {
        version: 3,
        id: "codec",
        created_at: 1,
        cwd: None,
        parent_session: None,
        is_seeded: false,
        origin: None,
        delegation_depth: 0,
        agent_preset: None,
      })
      match encode_header(header, 0) {
        Ok(value) => assert_eq(value, minimal_header())
        Err(error) => abort(error.message())
      }
    }
    Err(error) => abort(error.message())
  }
  match decode_header(full_header()) {
    Ok(header) => {
      assert_eq(header.cwd, Some("/work"))
      assert_eq(header.parent_session, Some("parent"))
      assert_eq(header.origin, Some("subagent"))
      assert_eq(header.agent_preset, Some("default"))
      match encode_header(header, 0) {
        Ok(value) => assert_eq(value, full_header())
        Err(error) => abort(error.message())
      }
    }
    Err(error) => abort(error.message())
  }
  match decode_header(minimal_header()) {
    Ok(header) =>
      match encode_header(header, 1) {
        Ok(_) => abort("expected unseeded inherited events to be refused")
        Err(error) =>
          assert_true(error.message().contains("unseeded format v3 Session"))
      }
    Err(error) => abort(error.message())
  }
}

///|
test "refuses malformed physical headers (codec.spec.ts:124)" {
  assert_true(header_error(Json::null()).contains("must be an object"))
  assert_true(header_error(Json::array([])).contains("must be an object"))
  assert_true(
    header_error(Json::string("session")).contains("must be an object"),
  )
  let without_id = match minimal_header() {
    Object(entries) => {
      let _ = entries.remove("id")
      Json::object(entries)
    }
    _ => abort("expected object")
  }
  assert_true(header_error(without_id).contains("lacks id"))
  assert_true(
    header_error(header_with("seedLength", Json::number(0.0))).contains(
      "unexpected field seedLength",
    ),
  )
  assert_true(
    header_error(header_with("type", Json::string("other"))).contains(
      "expected format v3",
    ),
  )
  assert_true(
    header_error(header_with("version", Json::number(2.0))).contains(
      "expected format v3",
    ),
  )
  assert_true(
    header_error(header_with("id", Json::number(1.0))).contains(
      "id must be a string",
    ),
  )
  assert_true(
    header_error(header_with("createdAt", Json::number(-1.0))).contains(
      "createdAt",
    ),
  )
  assert_true(
    header_error(header_with("delegationDepth", Json::number(-1.0))).contains(
      "delegationDepth",
    ),
  )
  assert_true(
    header_error(header_with("isSeeded", Json::number(0.0))).contains(
      "isSeeded must be boolean",
    ),
  )
  assert_true(
    header_error(header_with("cwd", Json::number(1.0))).contains(
      "cwd must be a string",
    ),
  )
  assert_true(
    header_error(header_with("cwd", Json::string("relative"))).contains(
      "cwd must be absolute",
    ),
  )
  assert_true(
    header_error(header_with("parentSession", Json::number(1.0))).contains(
      "parentSession must be a string",
    ),
  )
  assert_true(
    header_error(header_with("agentPreset", Json::number(1.0))).contains(
      "agentPreset must be a string",
    ),
  )
  assert_true(
    header_error(header_with("origin", Json::string("user"))).contains(
      "origin must be \"subagent\"",
    ),
  )
}

// ---------------------------------------------------------------------------
// Rows

///|
test "stores one event per row and compacts source-event references exactly (codec.spec.ts:157)" {
  let rows = [
    feedback(0),
    user_message(1, Some(Json::array([Json::number(0.0)]))),
    user_message(2, Some(Json::array([Json::number(0.0), Json::number(1.0)]))),
    user_message(
      3,
      Some(
        Json::array([Json::number(0.0), Json::number(1.0), Json::number(2.0)]),
      ),
    ),
  ]
  let artifact = decoded(minimal_header(), rows, Strict)
  assert_eq(artifact.events.length(), 4)
  assert_eq(artifact.events[1].source_event_seqs, Some([0]))
  assert_eq(artifact.events[2].source_event_seqs, Some([0, 1]))
  assert_eq(artifact.events[3].source_event_seqs, Some([0, 1, 2]))
  match encode_event(artifact.events[3]) {
    Ok(row) => {
      let stored = match row {
        Object(entries) => entries.get("sourceEventSeqs")
        _ => None
      }
      assert_eq(
        stored,
        Some(Json::array([Json::array([Json::number(0.0), Json::number(2.0)])])),
      )
    }
    Err(error) => abort(error.message())
  }
}

///|
test "keeps non-monotonic source-event references scalar-only (codec.spec.ts:176)" {
  assert_eq(
    encode_seq_ranges_json([4, 5, 1, 2, 3]),
    Json::array([
      Json::number(4.0),
      Json::number(5.0),
      Json::number(1.0),
      Json::number(2.0),
      Json::number(3.0),
    ]),
  )
  assert_eq(
    encode_seq_ranges_json([0, 1, 2]),
    Json::array([Json::array([Json::number(0.0), Json::number(2.0)])]),
  )
  assert_eq(
    encode_seq_ranges_json([0, 1]),
    Json::array([Json::number(0.0), Json::number(1.0)]),
  )
}

///|
test "expands mixed stored ranges and preserves unrelated rows (codec.spec.ts:199)" {
  let rows = [
    feedback(0),
    feedback(1),
    feedback(2),
    feedback(3),
    feedback(4),
    user_message(
      5,
      Some(
        Json::array([
          Json::array([Json::number(0.0), Json::number(2.0)]),
          Json::number(4.0),
        ]),
      ),
    ),
  ]
  let artifact = decoded(minimal_header(), rows, Strict)
  assert_eq(artifact.events[5].source_event_seqs, Some([0, 1, 2, 4]))
  // The released writer only emits ascending runs, and the v3 reader refuses
  // a decoded list that is not strictly increasing (see `v3_admission.mbt`).
  let descending = [
    feedback(0),
    feedback(1),
    user_message(2, Some(Json::array([Json::number(1.0), Json::number(0.0)]))),
  ]
  assert_true(
    decode_error(minimal_header(), descending, Strict).contains(
      "strictly increasing",
    ),
  )
}

///|
test "refuses malformed stored source-event ranges (codec.spec.ts:213)" {
  let cases : Array[(Json, String)] = [
    (Json::string("bad"), "must be an array"),
    (Json::array([Json::number(-1.0)]), "sourceEventSeqs member"),
    (
      Json::array([Json::array([Json::number(0.0)])]),
      "must be a [start, end] pair",
    ),
    (
      Json::array([Json::array([Json::number(-1.0), Json::number(0.0)])]),
      "range start",
    ),
    (
      Json::array([Json::array([Json::number(0.0), Json::number(-1.0)])]),
      "range end",
    ),
    (
      Json::array([Json::array([Json::number(2.0), Json::number(1.0)])]),
      "range exceeds",
    ),
    (
      Json::array([Json::array([Json::number(0.0), Json::number(4.0)])]),
      "range exceeds",
    ),
    (
      Json::array([
        Json::number(0.0),
        Json::number(1.0),
        Json::number(2.0),
        Json::array([Json::number(0.0), Json::number(1.0)]),
      ]),
      "range exceeds",
    ),
    (Json::array([Json::number(4.0)]), "unique earlier"),
    (Json::array([Json::number(0.0), Json::number(0.0)]), "unique earlier"),
    (
      Json::array([
        Json::array([Json::number(0.0), Json::number(1.0)]),
        Json::number(1.0),
      ]),
      "unique earlier",
    ),
    (
      Json::array([
        Json::number(3.0),
        Json::array([Json::number(0.0), Json::number(2.0)]),
      ]),
      "strictly increasing",
    ),
  ]
  for _, value in cases {
    let (source_event_seqs, message) = value
    let rows = [
      feedback(0),
      feedback(1),
      feedback(2),
      feedback(3),
      user_message(4, Some(source_event_seqs)),
    ]
    assert_true(decode_error(minimal_header(), rows, Strict).contains(message))
  }
}

///|
test "contains ordinary row failures in a recoverable tail (codec.spec.ts:243)" {
  let artifact = decoded(
    minimal_header(),
    [feedback(0), Json::null()],
    Recoverable,
  )
  assert_eq(artifact.events.length(), 1)
  let primitive = decoded(
    minimal_header(),
    [feedback(0), Json::string("bad")],
    Recoverable,
  )
  assert_eq(primitive.events.length(), 1)
  let leading = decoded(
    minimal_header(),
    [Json::null(), Json::array([]), feedback(0)],
    Recoverable,
  )
  assert_eq(leading.events.length(), 0)
}

///|
test "refuses malformed strict rows, gaps, and terminal recoverable tails (codec.spec.ts:262)" {
  assert_true(
    decode_error(minimal_header(), [Json::null()], Strict).contains("row 0"),
  )
  assert_true(
    decode_error(minimal_header(), [feedback(1)], Strict).contains("seq gap"),
  )
  assert_true(
    decode_error(minimal_header(), [turn_end(1)], Recoverable).contains(
      "seq gap",
    ),
  )
  assert_true(
    decode_error(minimal_header(), [Json::null(), turn_end(0)], Recoverable).contains(
      "row 0",
    ),
  )
  let extra : Map[String, Json] = {
    "type": Json::string("feedback/record"),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
    "data": Json::object({}),
    "extra": Json::boolean(true),
  }
  assert_true(
    decode_error(minimal_header(), [Json::object(extra)], Strict).contains(
      "unexpected field extra",
    ),
  )
  let missing_data : Map[String, Json] = {
    "type": Json::string("feedback/record"),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
  }
  assert_true(
    decode_error(minimal_header(), [Json::object(missing_data)], Strict).contains(
      "lacks required field data",
    ),
  )
  let non_string_type : Map[String, Json] = {
    "type": Json::number(1.0),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
    "data": Json::object({}),
  }
  assert_true(
    decode_error(minimal_header(), [Json::object(non_string_type)], Strict).contains(
      "type must be a string",
    ),
  )
  let false_ignorable : Map[String, Json] = {
    "type": Json::string("feedback/record"),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
    "data": Json::object({}),
    "ignorable": Json::boolean(false),
  }
  assert_true(
    decode_error(minimal_header(), [Json::object(false_ignorable)], Strict).contains(
      "ignorable must be true",
    ),
  )
}

///|
test "keeps the prefix before a recoverable non-terminal seq gap (codec.spec.ts:283)" {
  let artifact = decoded(
    minimal_header(),
    [feedback(0), feedback(3), feedback(1)],
    Recoverable,
  )
  assert_eq(artifact.events.length(), 1)
  assert_eq(artifact.events[0].seq, 0)
}

///|
test "derives the last tagged seed marker and rejects lineage disagreements (codec.spec.ts:289)" {
  let markers = [
    seed_marker(0, Json::object({ "inherited": Json::boolean(true) })),
    seed_marker(1, Json::object({})),
    seed_marker(2, Json::object({ "inherited": Json::boolean(true) })),
  ]
  assert_eq(decoded(seeded_header(), markers, Strict).inherited_event_count, 2)
  assert_eq(
    decoded(seeded_header(), [markers[0]], Strict).inherited_event_count,
    0,
  )
  assert_true(
    decode_error(seeded_header(), [], Strict).contains(
      "lacks an inherited end-seed marker",
    ),
  )
  assert_true(
    decode_error(minimal_header(), [markers[0]], Strict).contains(
      "unseeded Session contains an inherited end-seed marker",
    ),
  )
  assert_true(
    decode_error(seeded_header(), [seed_marker(0, Json::null())], Strict).contains(
      "must be an object",
    ),
  )
}

///|
test "round-trips a decoded event through the physical form" {
  let artifact = decoded(
    minimal_header(),
    [feedback(0), user_message(1, Some(Json::array([Json::number(0.0)])))],
    Strict,
  )
  match encode_event(artifact.events[1]) {
    Ok(row) =>
      match decode_artifact(minimal_header(), [feedback(0), row], Strict) {
        Ok(redecoded) => assert_eq(redecoded.events[1], artifact.events[1])
        Err(error) => abort(error.message())
      }
    Err(error) => abort(error.message())
  }
}

///|
test "streams rows through the public decoder API" {
  match create_decoder(minimal_header(), Recoverable) {
    Ok(decoder) => {
      match decoder.decode_row(feedback(0)) {
        Ok(Some(event)) => assert_eq(event.seq, 0)
        _ => abort("expected one accepted row")
      }
      match decoder.decode_row(Json::null()) {
        Ok(None) => ()
        _ => abort("expected a dropped row")
      }
      match decoder.finish() {
        Ok(cut) => assert_eq(cut, 0)
        Err(error) => abort(error.message())
      }
    }
    Err(error) => abort(error.message())
  }
  // The decoder also admits a caller-supplied vocabulary.
  let row = Json::object({
    "type": Json::string("custom/event"),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
    "data": Json::object({ "retained": Json::boolean(true) }),
  })
  match
    create_decoder(minimal_header(), Strict, known_event_types=["custom/event"]) {
    Ok(decoder) =>
      match decoder.decode_row(row) {
        Ok(Some(event)) => assert_eq(event.type_, "custom/event")
        _ => abort("expected the custom event to be admitted")
      }
    Err(error) => abort(error.message())
  }
}
