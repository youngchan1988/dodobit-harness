// Shared builders and assertions for the `tools` blackbox suite.
//
// The cases themselves live in `json_schema_test.mbt`, `schema_test.mbt` and
// `fixture_test.mbt`, each named with the `deepseek-harness` line it comes
// from. This file only holds the shapes those cases construct.

///|
/// One JSON string.
fn jstr(value : String) -> Json {
  Json::string(value)
}

///|
/// One JSON number.
fn jnum(value : Double) -> Json {
  Json::number(value)
}

///|
/// One JSON object over already-built fields.
fn jobj(schema : Map[String, Json]) -> Json {
  Json::object(schema)
}

///|
/// One JSON array over already-built items.
fn jarr(items : Array[Json]) -> Json {
  Json::array(items)
}

///|
/// A JSON array of strings — the `enum` and `required` payloads.
fn strings(values : Array[String]) -> Json {
  let items : Array[Json] = []
  for value in values {
    items.push(Json::string(value))
  }
  Json::array(items)
}

///|
/// The violations of one rejected schema, or an abort when it was accepted.
///
/// Source: `json-schema.spec.ts:22` `violationsOf` — the same
/// assert-or-report shape, with the report swapped for an abort because a
/// MoonBit test has no `expect` to fail.
fn violations_of(schema : Json, object_root? : Bool = false) -> Array[String] {
  try {
    if object_root {
      @tools.assert_object_json_schema(schema)
    } else {
      @tools.assert_supported_json_schema(schema)
    }
    abort("expected schema rejection")
  } catch {
    @tools.JsonSchemaError(violations) => violations
  }
}

///|
/// The rejection message of one refused value schema, or `"accepted"`.
///
/// Source: `schema.spec.ts:77` — `expect(() => ...).toThrow(JsonSchemaError)`,
/// read for what it says rather than only for that it threw.
fn schema_rejection(spec : Json) -> String {
  try {
    let _ = @tools.value_schema_spec_to_json_schema(spec)
    "accepted"
  } catch {
    error => error.message()
  }
}

///|
/// The rejection message of one refused parameter schema.
fn parameters_rejection(spec : Json) -> String {
  try {
    let _ = @tools.parameter_schema_spec_to_json_schema(spec)
    "accepted"
  } catch {
    error => error.message()
  }
}

///|
/// The rejection message of one refused argument validation.
fn args_rejection(spec : Json, args : Json) -> String {
  try {
    let _ = @tools.validate_args(spec, args)
    "accepted"
  } catch {
    error => error.message()
  }
}

///|
/// An output declaration whose render is the canonical value as one text block.
fn text_output(schema : Json) -> @tools.ToolOutputDefinition {
  {
    schema,
    render: fn(_args, value) { [@llm.Text({ text: value.stringify(), })] },
    presentation_meta: None,
  }
}

///|
/// A context for the callbacks that take one.
fn run_context() -> @tools.ToolRunContext {
  {
    call_id: @llm.tool_call_id("c1"),
    root_call_id: @llm.tool_call_id("c1"),
    name: "x",
  }
}
