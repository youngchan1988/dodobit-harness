// Whitebox cases for the `run_code` schema half: the invariants the public
// surface reaches only through a fixture large enough to hide the boundary
// being pinned.

///|
/// A chain of `levels` single-element JSON arrays around `leaf`.
fn nest(levels : Int, leaf : Json) -> Json {
  let mut value = leaf
  for _ in 0..<levels {
    value = Json::array([value])
  }
  value
}

///|
/// One JSON object over a single field, in insertion order.
fn one_field(key : String, value : Json) -> Json {
  let entries : Map[String, Json] = Map([])
  entries[key] = value
  Json::object(entries)
}

///|
test "compacts every subtree past the ten-character indentation budget (ptc.ts:235)" {
  // Containers at depths 0-4 render with indentation; the first compacted one
  // is the container at depth 5, which is what keeps a deep tree linear in the
  // canonical JSON size rather than quadratic in its depth. The three cases
  // below are the same chain one level apart, so together they pin the edge.
  assert_eq(
    render_json_value(nest(5, Json::number(7.0))),
    "[\n  [\n    [\n      [\n        [\n          7\n        ]\n      ]\n    ]\n  ]\n]",
  )
  assert_eq(
    render_json_value(nest(6, Json::number(7.0))),
    "[\n  [\n    [\n      [\n        [\n          [7]\n        ]\n      ]\n    ]\n  ]\n]",
  )
  // A compacted object drops the space after the colon and the newline between
  // entries, exactly as a compact `JSON.stringify` does.
  assert_eq(
    render_json_value(nest(5, one_field("k", Json::number(1.0)))),
    "[\n  [\n    [\n      [\n        [\n          {\"k\":1}\n        ]\n      ]\n    ]\n  ]\n]",
  )
}

///|
test "keys the flavor table off every shipped SDK language (ptc.ts:85)" {
  // The TS table is `satisfies`-checked against `PtcSdkLanguage`; the port's
  // guarantee is `flavor_of`'s exhaustive match, and this case is what pins the
  // table built from it to that same union.
  let flavors = run_code_flavors()
  assert_eq(flavors.length(), 2)
  for language in [TypeScript, Python] {
    assert_eq(flavors.get(language.name()).unwrap(), flavor_of(language))
  }
  assert_true(flavors.get("ruby") is None)
}

///|
test "reads an off-contract output record without raising (ptc.ts:364)" {
  // The render closure is non-raising by signature, so every field read has to
  // be total: a record that is not an object, a log field that is not an array,
  // and log entries that are not strings all degrade to the empty-run notice
  // rather than aborting.
  let peek : () -> PtcRuntimeSeam? = fn() { None }
  let no_output = "(run_code completed with no output)"
  assert_eq(render_run_code_output(peek, Json::null()), no_output)
  assert_eq(
    render_run_code_output(peek, one_field("logs", Json::string("x"))),
    no_output,
  )
  assert_eq(
    render_run_code_output(
      peek,
      one_field("logs", Json::array([Json::number(1.0)])),
    ),
    no_output,
  )
  assert_true(json_field(Json::null(), "logs") is None)
  // Sandbox facts off-contract in either field still render the clauses they
  // can. An absent mode reads as an empty string, not as JavaScript's
  // `undefined`; see the module header.
  assert_eq(
    render_run_code_output(
      peek,
      one_field("sandbox", one_field("enforcement", Json::number(1.0))),
    ),
    no_output,
  )
  assert_eq(
    render_run_code_output(
      peek,
      one_field("sandbox", one_field("denied", Json::boolean(true))),
    ),
    "The  file sandbox denied an operation.",
  )
}
