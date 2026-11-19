// Whitebox cases for the port's own helpers.
//
// These have no `registry.spec.ts` counterpart: the spec exercises the helpers
// through the drive, and the two it cannot reach through the public surface are
// the identity gates, whose whole job is to be invisible when they work. Each
// case names the source line whose semantics it pins.

///|
/// The two spellings of one JSON container are the same container, and two
/// containers that merely hold equal content are not.
/// Source: `index.ts:647`, `:682`, `:691` — the `Object.is` gates.
test "json identity follows the container payload, not the enum value (index.ts:647)" {
  let payload : Map[String, Json] = Map([("marks", Json::array([]))])
  assert_true(json_identity(Json::object(payload), Json::object(payload)))
  assert_false(
    json_identity(
      Json::object(payload),
      Json::object(Map([("marks", Json::array([]))])),
    ),
  )
  let items : Array[Json] = []
  assert_true(json_identity(Json::array(items), Json::array(items)))
  assert_false(json_identity(Json::array(items), Json::array([])))
}

///|
/// Primitives are compared by value, because the JSON domain carries no
/// identity for them.
/// Source: `index.ts:647` — `Object.is` on a JS number or string.
test "json identity compares primitives by value (index.ts:647)" {
  assert_true(json_identity(Json::null(), Json::null()))
  assert_true(json_identity(Json::number(1.0), Json::number(1.0)))
  assert_false(json_identity(Json::number(1.0), Json::number(2.0)))
  assert_true(json_identity(Json::string("a"), Json::string("a")))
  assert_false(json_identity(Json::string("a"), Json::string("b")))
  assert_true(json_identity(Json::boolean(true), Json::boolean(true)))
  assert_false(json_identity(Json::boolean(true), Json::boolean(false)))
  // A container never equals a primitive, however the primitive is spelled.
  assert_false(json_identity(Json::array([]), Json::null()))
  assert_false(json_identity(Json::string(""), Json::null()))
}

///|
/// The view buffer's empty slots are `undefined`, and two empty slots are
/// identical — which is why the first filled slot always publishes.
/// Source: `index.ts:156` `views: [unknown, unknown]`.
test "two empty view slots are identical and a filled one is not (index.ts:156)" {
  assert_true(view_identity(None, None))
  assert_false(view_identity(None, Some(Json::null())))
  assert_false(view_identity(Some(Json::null()), None))
  let payload : Map[String, Json] = Map([])
  assert_true(
    view_identity(Some(Json::object(payload)), Some(Json::object(payload))),
  )
  assert_false(
    view_identity(Some(Json::object(payload)), Some(Json::object(Map([])))),
  )
}

///|
/// The empty-log cursor sits before the first event, and every offset above it
/// sits exactly one below its own value.
/// Source: `index.ts:177-179` `cursorBefore`.
test "cursorBefore anchors one below the offset and at -1 for the empty log (index.ts:177)" {
  assert_eq(cursor_index(cursor_before(offset_of(0))), -1)
  assert_eq(cursor_index(cursor_before(offset_of(1))), 0)
  assert_eq(cursor_index(cursor_before(offset_of(9))), 8)
  // The two spellings agree with the cursor the session vocabulary mints.
  assert_eq(cursor_before(offset_of(0)), @session.BeforeFirst)
  assert_eq(cursor_before(offset_of(3)), @session.At(seq_of(2)))
}

///|
/// A registry message names its key the way the TS template literal does: the
/// bare key rendered as a JSON string.
/// Source: `index.ts:271` — `JSON.stringify(definition.key)`.
test "a registry message quotes its key as JSON does (index.ts:271)" {
  assert_eq(quoted("test/marks"), "\"test/marks\"")
  assert_eq(quoted(""), "\"\"")
}

///|
/// A rejected registration message is exactly the TS text, key included.
/// Source: `index.ts:270-272`.
test "the stateVersion rejection matches the TS message (index.ts:270)" {
  assert_eq(
    ProjectionError::message(
      Rejected(
        "session projection \{quoted("test/marks")} stateVersion must be a non-negative integer, got -1",
      ),
    ),
    "session projection \"test/marks\" stateVersion must be a non-negative integer, got -1",
  )
}

///|
/// The registry-level keyed read is deprecated but still works, and reports
/// each key once per registry — the port's stand-in for
/// `ctx.logger.warn` (see `projection.mbt`'s header).
/// Source: `index.ts:306-320` `stateOf`; `compatibility.spec.ts:110-126`.
test "records one deprecation per key for registry-level reads (compatibility.spec.ts:110)" {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let store = @session.SessionStore::new()
  let registry = SessionProjectionRegistry::new(ctx, store)
  let session = store.create() catch {
    @session.SessionError::Rejected(message) => abort(message)
    @session.SessionError::SessionForkError(message, _) => abort(message)
  }
  let read = fn(key) {
    let _ = registry.state_of(session, key) catch {
      Rejected(message) => abort(message)
    }
  }
  // Two reads of one key report once; another key reports once more.
  read("test/legacy")
  read("test/legacy")
  read("test/missing-legacy")
  assert_eq(registry.state.deprecated_state_of_keys, [
    "test/legacy", "test/missing-legacy",
  ])
}
