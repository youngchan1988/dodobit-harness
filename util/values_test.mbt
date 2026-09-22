// Blackbox tests for the JSON lossless-value helpers and the keyed container.
//
// Cases with a native spec mirror `packages/util/values/tests/`; the rest cite
// the function semantics in `packages/util/values/src/index.ts`, which is the
// module's only other source of truth.

///|
test "looks up keys while iterating strongly retained values in insertion order (weak-map-with-values.spec.ts:5)" {
  let values : @util.KeyedValues[String, String] = @util.KeyedValues::new()
  assert_true(values.get("first") is None)
  assert_false(values.has("first"))
  values.set("first", "one")
  values.set("second", "two")
  assert_eq(values.get("first"), Some("one"))
  assert_true(values.has("second"))
  assert_eq(values.values(), ["one", "two"])
}

///|
test "keeps an identical association and replaces its prior retained value (weak-map-with-values.spec.ts:22)" {
  let values : @util.KeyedValues[String, String] = @util.KeyedValues::new()
  values.set("key", "first")
  values.set("key", "first")
  assert_eq(values.values(), ["first"])
  values.set("key", "replacement")
  assert_eq(values.get("key"), Some("replacement"))
  assert_eq(values.values(), ["replacement"])
}

///|
test "deletes one association and clears every lookup and retained value (weak-map-with-values.spec.ts:37)" {
  let values : @util.KeyedValues[String, String] = @util.KeyedValues::new()
  values.set("first", "one")
  values.set("second", "two")
  assert_false(values.delete("absent"))
  assert_true(values.delete("first"))
  assert_false(values.has("first"))
  assert_eq(values.values(), ["two"])
  values.clear()
  assert_true(values.get("second") is None)
  assert_false(values.has("second"))
  assert_eq(values.values(), [])
  values.set("first", "again")
  assert_eq(values.get("first"), Some("again"))
  assert_eq(values.values(), ["again"])
}

///|
test "tracks the live association count (index.ts:247 WeakMapWithValues)" {
  let values : @util.KeyedValues[String, String] = @util.KeyedValues::new()
  assert_eq(values.length(), 0)
  values.set("a", "one")
  values.set("b", "two")
  assert_eq(values.length(), 2)
  values.set("a", "one")
  assert_eq(values.length(), 2)
  let _ = values.delete("a")
  assert_eq(values.length(), 1)
}

///|
test "accepts every JSON scalar and both container shapes (index.ts:181 isJsonValue)" {
  let values : Array[@util.JsonValue] = [
    null,
    true,
    false,
    Json::number(1.5),
    Json::string("text"),
    Json::array([Json::number(0.0), Json::string("")]),
    Json::object({ "key": Json::number(-2.5) }),
    Json::object({}),
    Json::array([]),
  ]
  for value in values {
    assert_true(@util.is_json_value(value))
  }
}

///|
test "rejects the numbers JSON.stringify cannot carry (index.ts:129)" {
  assert_false(@util.is_json_value(Json::number(@double.not_a_number)))
  assert_false(@util.is_json_value(Json::number(@double.infinity)))
  assert_false(@util.is_json_value(Json::number(@double.neg_infinity)))
  // `-0` stringifies to `0`, so it does not survive the round trip.
  assert_false(@util.is_json_value(Json::number(-0.0)))
  assert_true(@util.is_json_value(Json::number(0.0)))
}

///|
test "rejects a nested non-finite number, not just a top-level one (index.ts:129)" {
  let nested = Json::object({
    "list": Json::array([Json::number(1.0), Json::number(@double.infinity)]),
  })
  assert_false(@util.is_json_value(nested))
}

///|
test "rejects a container that contains itself (index.ts:134)" {
  let items : Array[@util.JsonValue] = []
  let cyclic = Json::array(items)
  items.push(cyclic)
  assert_false(@util.is_json_value(cyclic))
  let entries : Map[String, @util.JsonValue] = Map([])
  let cyclic_object = Json::object(entries)
  entries["self"] = cyclic_object
  assert_false(@util.is_json_value(cyclic_object))
}

///|
test "accepts one container reached twice, which is sharing and not a cycle (index.ts:134)" {
  let shared = Json::array([Json::number(1.0)])
  let root = Json::array([shared, shared])
  assert_true(@util.is_json_value(root))
}

///|
test "detaches the snapshot from later mutation of the source container (index.ts:172 snapshotJsonValue)" {
  let items : Array[@util.JsonValue] = [Json::number(1.0)]
  let source = Json::array(items)
  let snapshot = @util.snapshot_json_value(source)
  items.push(Json::number(2.0))
  assert_eq(source.stringify(), "[1,2]")
  assert_eq(snapshot.unwrap().stringify(), "[1]")
}

///|
test "detaches an object snapshot away from its nested containers too (index.ts:172 snapshotJsonValue)" {
  let entries : Map[String, @util.JsonValue] = Map([])
  entries["list"] = Json::array([Json::number(1.0)])
  let source = Json::object(entries)
  let snapshot = @util.snapshot_json_value(source)
  entries["later"] = Json::string("added after the snapshot")
  assert_eq(snapshot.unwrap().stringify(), "{\"list\":[1]}")
  assert_true(source.stringify().contains("added after the snapshot"))
}

///|
test "returns nothing when the value is not lossless JSON (index.ts:172 snapshotJsonValue)" {
  assert_true(
    @util.snapshot_json_value(Json::number(@double.not_a_number)) is None,
  )
  assert_true(@util.snapshot_json_value(Json::number(1.0)) is Some(_))
}

///|
test "compares arrays element-wise and objects independently of key order (index.ts:191 deepEqualJson)" {
  assert_true(@util.deep_equal_json(Json::number(1.0), Json::number(1.0)))
  assert_false(@util.deep_equal_json(Json::number(1.0), Json::number(2.0)))
  assert_false(
    @util.deep_equal_json(Json::array([Json::number(1.0)]), Json::array([])),
  )
  let left = Json::object({
    "a": Json::number(1.0),
    "b": Json::array([Json::string("x")]),
  })
  let right = Json::object({
    "b": Json::array([Json::string("x")]),
    "a": Json::number(1.0),
  })
  assert_true(@util.deep_equal_json(left, right))
  let missing = Json::object({ "a": Json::number(1.0) })
  assert_false(@util.deep_equal_json(left, missing))
}

///|
test "panic reports an unreachable variant with its rendered value (index.ts:12 assertNever)" {
  @util.assert_never(Some("impossible"))
}

///|
test "panic labels the unreachable variant with its switch site (index.ts:12 assertNever)" {
  @util.assert_never("impossible", context="surface placement")
}
