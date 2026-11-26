// Whitebox cases for the `run_code` schema half: the invariants the public
// surface reaches only through a fixture large enough to hide the boundary
// being pinned.
//
// 0.2.2 deletes two of this file's cases with the code they exercised: the
// ten-character indentation budget (`render_json_value` and the whole pretty
// JSON presentation went with the outer `result` field) and the flavor table
// keyed off every shipped SDK language (`PtcSdkLanguage` and the Python flavor
// are gone; `resolve_flavor` now keys off the program format alone, which the
// blackbox cases cover).

///|
/// One JSON object over a single field, in insertion order.
fn one_field(key : String, value : Json) -> Json {
  let entries : Map[String, Json] = Map([])
  entries[key] = value
  Json::object(entries)
}

///|
test "reads an off-contract output record without raising (ptc.ts:181)" {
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
  // A non-boolean truncation marker is not a truncation: only `true` renders
  // the notice.
  assert_eq(
    render_run_code_output(
      peek,
      one_field("outputTruncated", Json::string("true")),
    ),
    no_output,
  )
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
