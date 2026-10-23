///|
/// The minimal v4 logical header.
fn codec_v4_header(seeded : Bool, parent : String?) -> SessionFormatHeader {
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
/// The physical image of `codec_v4_header`.
fn codec_v4_header_json(seeded : Bool, parent : String?) -> Json {
  let fields : Map[String, Json] = {
    "type": Json::string("session"),
    "version": Json::number(4.0),
    "id": Json::string("native-relations"),
    "createdAt": Json::number(1.0),
    "isSeeded": Json::boolean(seeded),
    "delegationDepth": Json::number(0.0),
  }
  match parent {
    Some(parent) => fields["parentSession"] = Json::string(parent)
    None => ()
  }
  Json::object(fields)
}

// Whitebox tests for the v4 physical codec.
//
// Behavior cases mirror
// `packages/session/session-format-v3-to-v4/tests/codec.spec.ts` (181 lines):
// the released framing is reused, native v4 headers are strict, row admission
// runs before a recoverable suffix can drop a row, and delivery markers are
// validated only for the active generation.

///|
/// One plain informational event.
fn v4_codec_fact() -> SessionFormatEvent {
  {
    type_: "feedback/record",
    seq: 0,
    time: 1,
    data: Json::object({ "text": Json::string("retained") }),
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  }
}

///|
test "reuses released framing and round trips native v4 rows" {
  let header = codec_v4_header(false, None)
  let physical = match encode_v4_header(header, 0) {
    Ok(physical) => physical
    Err(error) => abort("header encode failed: " + error.message())
  }
  match physical {
    Object(fields) =>
      assert_eq(fields.get("version").unwrap_or(Json::null()).stringify(), "4")
    _ => abort("physical header must be an object")
  }
  let decoded = match decode_v4_header(physical) {
    Ok(decoded) => decoded
    Err(error) => abort("header decode failed: " + error.message())
  }
  assert_eq(decoded, header)
  let decoder = match create_v4_decoder(physical, Strict) {
    Ok(decoder) => decoder
    Err(error) => abort("decoder creation failed: " + error.message())
  }
  assert_eq(decoder.header(), header)
  let event = v4_codec_fact()
  let row = match encode_v4_event(event) {
    Ok(row) => row
    Err(error) => abort("event encode failed: " + error.message())
  }
  let accepted = match decoder.decode_row(row) {
    Ok(Some(event)) => event
    Ok(None) => abort("row was dropped")
    Err(error) => abort("row decode failed: " + error.message())
  }
  assert_eq(accepted, event)
  assert_eq(decoder.finish() is Ok(_), true)
}

///|
test "rejects mismatched versions and malformed physical metadata" {
  assert_true(
    match
      create_v4_decoder(
        Json::object({
          "type": Json::string("session"),
          "version": Json::number(3.0),
          "id": Json::string("x"),
          "createdAt": Json::number(1.0),
          "isSeeded": Json::boolean(false),
          "delegationDepth": Json::number(0.0),
        }),
        Strict,
      ) {
      Ok(_) => false
      Err(error) => error.message().contains("v4 physical")
    },
  )
  assert_true(
    match decode_v4_header(Json::null()) {
      Ok(_) => false
      Err(error) => error.message().contains("must be an object")
    },
  )
}

///|
test "rejects released wrapper rows before structural recovery" {
  let wrapper = Json::object({
    "type": Json::string("tool/result"),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
    "data": Json::object({
      "message": Json::object({ "role": Json::string("user") }),
    }),
  })
  let decoder = match
    create_v4_decoder(codec_v4_header_json(false, None), Recoverable) {
    Ok(decoder) => decoder
    Err(error) => abort("decoder creation failed: " + error.message())
  }
  match decoder.decode_row(wrapper) {
    Ok(_) => abort("wrapper row was admitted")
    Err(error) => assert_true(error.message().contains("first-class message"))
  }
}

///|
test "retains non-native generations of the active delivery marker" {
  let known = [
    "feedback/record", "session-log-deepseek/delivery-accepted", "session/end-seed",
  ]
  let fact = v4_codec_fact()
  let marker = fn(version : Int, session_id : String, seq : Int) {
    {
      type_: "session-log-deepseek/delivery-accepted",
      seq,
      time: 1,
      data: Json::object({
        "sessionId": Json::string(session_id),
        "throughSeq": Json::number(0.0),
        "sessionFormatVersion": Json::number(version.to_double()),
      }),
      ignorable: false,
      surface_op: None,
      source_event_seqs: None,
    }
  }
  // Predecessor generations are retained whatever they name.
  assert_true(
    match validate_delivery_accepted(marker(3, "foreign", 1), 4) {
      Ok(None) => true
      _ => false
    },
  )
  assert_true(
    match validate_delivery_accepted(marker(4, "native-relations", 1), 4) {
      Ok(Some(id)) => id == "native-relations"
      _ => false
    },
  )
  assert_true(
    match validate_delivery_accepted(marker(4, "foreign", 1), 4) {
      Ok(Some(id)) => id == "foreign"
      _ => false
    },
  )
  let current = marker(4, "foreign", 1)
  assert_true(
    match
      restore_released_v4_artifact(
        {
          header: codec_v4_header(false, None),
          inherited_event_count: 0,
          events: [fact, current],
        },
        known,
      ) {
      Ok(_) => false
      Err(error) => error.message().contains("wrong Session")
    },
  )
  let inherited = marker(4, "ancestor", 1)
  assert_true(
    match
      restore_released_v4_artifact(
        {
          header: { ..codec_v4_header(true, Some("ancestor")), },
          inherited_event_count: 2,
          events: [
            fact,
            inherited,
            {
              type_: "session/end-seed",
              seq: 2,
              time: 3,
              data: Json::object({ "inherited": Json::boolean(true) }),
              ignorable: false,
              surface_op: None,
              source_event_seqs: None,
            },
          ],
        },
        known,
      ) {
      Ok(_) => true
      Err(_) => false
    },
  )
}

///|
test "validates active delivery coordinates" {
  let marker = fn(through_seq : Double, session_id : String) {
    {
      type_: "session-log-deepseek/delivery-accepted",
      seq: 2,
      time: 1,
      data: Json::object({
        "sessionId": Json::string(session_id),
        "throughSeq": Json::number(through_seq),
        "sessionFormatVersion": Json::number(4.0),
      }),
      ignorable: false,
      surface_op: None,
      source_event_seqs: None,
    }
  }
  assert_true(
    match validate_delivery_accepted(marker(2.0, "native"), 4) {
      Ok(_) => false
      Err(error) => error.message().contains("must precede its marker")
    },
  )
  assert_true(
    match validate_delivery_accepted(marker(-1.0, "native"), 4) {
      Ok(_) => false
      Err(error) => error.message().contains("throughSeq")
    },
  )
  assert_true(
    match validate_delivery_accepted(marker(0.0, ""), 4) {
      Ok(_) => false
      Err(error) => error.message().contains("nonempty")
    },
  )
}
