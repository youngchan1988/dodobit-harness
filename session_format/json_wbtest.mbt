// Whitebox tests for the lossless JSON admission helpers.
// Behavior cases mirror `packages/session/session-format/tests/json.spec.ts`
// (57 lines), minus the JavaScript-only runtime-shape cases recorded in
// `json.mbt`.

///|
/// Whether `snapshot_session_format_json` accepts a value.
fn snapshot_accepts(value : Json) -> Bool {
  try {
    let _ = snapshot_session_format_json(value, "payload")
    true
  } catch {
    _ => false
  }
}

///|
test "refuses numbers JSON cannot preserve (json.spec.ts:6)" {
  assert_false(snapshot_accepts(Json::number(1.0 / 0.0)))
  assert_false(snapshot_accepts(Json::number(-1.0 / 0.0)))
  assert_false(snapshot_accepts(Json::number(0.0 / 0.0)))
  assert_false(snapshot_accepts(Json::number(-0.0)))
  assert_true(snapshot_accepts(Json::number(0.0)))
  assert_true(snapshot_accepts(Json::number(1.5)))
}

///|
test "detaches repeated non-cyclic values and retains keys (json.spec.ts:26)" {
  let shared = Json::object({ "value": Json::number(1.0) })
  let source_items : Array[Json] = [shared, shared]
  let source = Json::object({
    "__proto__": Json::object({ "safe": Json::boolean(true) }),
    "values": Json::array(source_items),
  })
  let snapshot = snapshot_session_format_json(source, "payload")
  assert_eq(snapshot, source)
  // Mutating the caller's array cannot reach the detached snapshot.
  source_items.push(Json::string("later"))
  assert_eq(
    snapshot,
    Json::object({
      "__proto__": Json::object({ "safe": Json::boolean(true) }),
      "values": Json::array([shared, shared]),
    }),
  )
}

///|
test "refuses cyclic containers (json.spec.ts:37)" {
  let items : Array[Json] = []
  let value = Json::array(items)
  items.push(value)
  assert_false(snapshot_accepts(value))
}

///|
test "counts reject negatives, fractions, and negative zero (json.spec.ts:37)" {
  let rejection = try {
    let _ = session_format_count(Json::number(-1.0), "count")
    None
  } catch {
    Invalid(message) => Some(message)
    Unsupported(message) => Some(message)
  }
  assert_eq(rejection, Some("count must be a non-negative safe integer"))
  assert_eq(session_format_count(Json::number(0.0), "count"), 0)
  assert_eq(session_format_count(Json::number(7.0), "count"), 7)
  assert_true(
    try {
      let _ = session_format_count(Json::number(1.5), "count")
      false
    } catch {
      _ => true
    },
  )
  assert_true(
    try {
      let _ = session_format_count(Json::number(-0.0), "count")
      false
    } catch {
      _ => true
    },
  )
  assert_true(
    try {
      let _ = session_format_count(Json::string("1"), "count")
      false
    } catch {
      _ => true
    },
  )
}

///|
test "safe integers admit negative times but not fractions (json.spec.ts:37)" {
  assert_eq(session_format_safe_integer(Json::number(-100.0), "time"), -100)
  assert_eq(session_format_safe_integer(Json::number(0.0), "time"), 0)
  assert_true(
    try {
      let _ = session_format_safe_integer(Json::number(1.5), "time")
      false
    } catch {
      _ => true
    },
  )
  assert_true(
    try {
      let _ = session_format_safe_integer(Json::number(-0.0), "time")
      false
    } catch {
      _ => true
    },
  )
}

///|
test "exact key sets reject missing and unaudited members" {
  let record = Json::object({
    "type": Json::string("turn/start"),
    "seq": Json::number(0.0),
    "time": Json::number(1.0),
    "data": Json::object({}),
  })
  let entries = match record {
    Object(entries) => entries
    _ => abort("expected object")
  }
  let accepted = try {
    exact_keys(entries, event_required_fields, event_optional_fields, "row")
    true
  } catch {
    _ => false
  }
  assert_true(accepted)
  let missing = try {
    exact_keys(entries, ["type", "seq", "missing"], [], "row")
    None
  } catch {
    Invalid(message) => Some(message)
    Unsupported(message) => Some(message)
  }
  assert_eq(missing, Some("row lacks missing"))
  let unexpected = try {
    exact_keys(entries, event_required_fields, event_optional_fields, "row")
    let _ = {
      let widened : Map[String, Json] = Map([])
      for key, value in entries {
        widened[key] = value
      }
      widened["extra"] = Json::boolean(true)
      exact_keys(widened, event_required_fields, event_optional_fields, "row")
    }
    None
  } catch {
    Invalid(message) => Some(message)
    Unsupported(message) => Some(message)
  }
  assert_eq(unexpected, Some("row has unexpected field extra"))
}
