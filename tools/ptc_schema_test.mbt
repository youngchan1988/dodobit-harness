// Blackbox cases for the `run_code` schema half.
//
// Every case carries the `deepseek-harness` case it aligns to in its name:
// `ptc.spec.ts:<line>` for a native case, `ptc.ts:<line>` for the one literal
// no native case pins (the output schema, which the suite reaches only through
// the dispatch bridge this stage excludes).
//
// `ts-types.spec.ts`'s two SDK-text cases ("keeps REPL output syntax distinct
// from function bodies", "uses a returned result in function-body mode") are
// not ported: the renderers they exercise are not ported either (see
// `registry.mbt`'s header). The program-format fact they pin survives in two
// places: the instruction snapshots below, and `registry_test.mbt`'s
// "threads the runtime's program format into the SDK renderer".

///|
/// One JSON object over already-built fields, in the order given.
fn json_of(fields : Array[(String, Json)]) -> Json {
  let entries : Map[String, Json] = Map([])
  for field in fields {
    entries[field.0] = field.1
  }
  Json::object(entries)
}

///|
/// One field of a JSON object, aborting when the record does not have it.
fn require_field(value : Json, key : String) -> Json {
  match value {
    Json::Object(entries) =>
      match entries.get(key) {
        Some(field) => field
        None => abort("missing field \{key}")
      }
    _ => abort("\{key} is not a field of an object")
  }
}

///|
/// The `properties.<name>.description` of one compiled parameter schema.
fn parameter_description(parameters : Json, name : String) -> String {
  let property = require_field(require_field(parameters, "properties"), name)
  match require_field(property, "description") {
    Json::String(text) => text
    _ => abort("description is not a string")
  }
}

///|
/// The text of the single content block a `run_code` output renders to.
fn rendered_text(blocks : Array[@llm.ContentBlock]) -> String {
  match blocks {
    [@llm.Text(block)] => block.text
    _ => abort("expected exactly one text block")
  }
}

///|
/// The durable content of one `run_code` output value, over a mount with no
/// runtime (the flavor and guidance readers degrade, which the cases that care
/// about a mounted runtime restate).
fn render_output(output : Json) -> String raise Error {
  let peek : () -> @tools.PtcRuntimeSeam? = fn() { None }
  let definition = @tools.run_code_output(peek)
  rendered_text((definition.render)(Json::null(), output))
}

///|
/// One runtime seam carrying only a language.
fn language_seam(language : String) -> @tools.PtcRuntimeSeam {
  @tools.ptc_runtime_seam(language~)
}

///|
test "emits a TypeScript-flavored run_code schema under a typescript runtime (ptc.spec.ts:447)" {
  let peek : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(language_seam("typescript"))
  }
  let description = @tools.run_code_description(peek)
  assert_true(description.contains("Execute a TypeScript program"))
  assert_true(description.contains("BODY of an"))
  // Both required arguments are named here, not only in the parameter schema:
  // prose describing the call as "pass the program" is what leads a model to
  // emit `{code}` alone and fail INVALID_ARGS.
  assert_true(description.contains("`description`"))
  assert_eq(
    parameter_description(@tools.run_code_parameters(peek), "code"),
    "The program: the body of an async TypeScript function.",
  )
}

///|
/// The `required` names of one compiled parameter schema, in declaration order.
fn required_names(parameters : Json) -> Array[String] {
  let items = match require_field(parameters, "required") {
    Json::Array(items) => items
    _ => abort("required is not an array")
  }
  let names : Array[String] = []
  for item in items {
    match item {
      Json::String(name) => names.push(name)
      _ => abort("a required entry is not a string")
    }
  }
  names
}

///|
test "keeps REPL instructions while ordering code before description (ptc.spec.ts:505)" {
  // A REPL runtime evaluates statements, so its schema must not describe the
  // program as a function body and must not ask for a `return`.
  let peek : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(
      @tools.ptc_runtime_seam(
        language="typescript",
        program_format=@tools.PtcProgramFormat::Repl,
      ),
    )
  }
  let description = @tools.run_code_description(peek)
  assert_false(description.contains("BODY of an async function"))
  assert_true(description.contains("`code`, the program to execute"))
  assert_eq(required_names(@tools.run_code_parameters(peek)), [
    "code", "description",
  ])
}

///|
test "keeps the function-body and REPL instruction text distinct (ptc.spec.ts:490)" {
  // The instruction prose is verbatim model-facing text: a snapshot each way is
  // what keeps a future edit from silently switching one format's syntax into
  // the other's. The two runtimes differ only in `program_format`.
  let body : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(
      @tools.ptc_runtime_seam(
        language="typescript",
        program_format=@tools.PtcProgramFormat::FunctionBody,
      ),
    )
  }
  let repl : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(
      @tools.ptc_runtime_seam(
        language="typescript",
        program_format=@tools.PtcProgramFormat::Repl,
      ),
    )
  }
  assert_eq(
    @tools.run_code_description(body),
    "Execute a TypeScript program against the available tools. Takes two required arguments: `code`, the BODY of an async function (erasable syntax only; top-level `await` and `return` work), and `description`, a short summary of what the program does. Call tools as `await tools.name(args)` per the declarations in the system prompt. Only what you print or return is program output — curate it. Image-bearing subtool results are attached after the run. Each program starts in the Session's current directory. Running programs keep their initial directory.",
  )
  assert_eq(
    @tools.run_code_description(repl),
    "Execute a TypeScript program against the available tools. Takes two required arguments: `code`, the program to execute, and `description`, a short summary of what the program does. Call tools as `await tools.name(args)` per the declarations in the system prompt. Curate the program output. Image-bearing subtool results are attached after the run. Each program starts in the Session's current directory. Running programs keep their initial directory.",
  )
  assert_eq(
    parameter_description(@tools.run_code_parameters(body), "code"),
    "The program: the body of an async TypeScript function.",
  )
  assert_eq(
    parameter_description(@tools.run_code_parameters(repl), "code"),
    "The TypeScript program to execute, following this tool's execution instructions.",
  )
}

///|
test "emits a Python-flavored run_code schema under a python runtime (ptc.spec.ts:462)" {
  let peek : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(language_seam("python"))
  }
  let description = @tools.run_code_description(peek)
  assert_true(description.contains("Execute a Python program"))
  // 0.2.1 replaced the hand-written Python flavor with the shared factory, so
  // the output instruction is the generic curated-output sentence.
  assert_true(description.contains("Curate the program output."))
  assert_true(description.contains("`description`"))
  assert_false(description.contains("TypeScript"))
  assert_eq(
    parameter_description(@tools.run_code_parameters(peek), "code"),
    "The Python program to execute, following this tool's execution instructions.",
  )
}

///|
test "resolves the run_code schema flavor lazily and fails loud on a language absent from the flavor table (ptc.spec.ts:475)" {
  // The flavor reader owns the flavor-table guard, not the runtime lookup that
  // an assembly runs first: what it covers is a mounted runtime naming a
  // language absent from every table, and it must be at least as diagnosable as
  // the table it mirrors, so it names the known languages.
  let peek : () -> @tools.PtcRuntimeSeam? = fn() { Some(language_seam("ruby")) }
  let rejection = try {
    let _ = @tools.run_code_description(peek)
    "accepted"
  } catch {
    error => @llm.error_chain(error)
  }
  assert_eq(
    rejection, "dsh-tools: no run_code schema flavor registered for runtime language \"ruby\" (known: \"typescript\", \"python\")",
  )
}

///|
test "degrades the run_code flavor to TypeScript when no runtime is mounted (ptc.spec.ts:492)" {
  // The shipped reader without a mounted runtime is the tool-catalog harvest,
  // which reads run_code's schema under PTC mode without a runtime. None of
  // those readers feeds a model, so the fallback degrades instead of throwing.
  let peek : () -> @tools.PtcRuntimeSeam? = fn() { None }
  assert_true(
    @tools.run_code_description(peek).contains("Execute a TypeScript program"),
  )
  assert_eq(
    parameter_description(@tools.run_code_parameters(peek), "code"),
    "The TypeScript program to execute, following this tool's execution instructions.",
  )
}

///|
test "advertises configured timeout values and one-execution scope only when supported (ptc.spec.ts:2205)" {
  let confined_peek : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(
      @tools.ptc_runtime_seam(
        language="typescript",
        execution_instructions="Programs start with an empty environment.",
        timeout={ default_ms: 120_000, max_ms: 600_000, },
        sandbox_mode="read-only",
      ),
    )
  }
  let parameters = @tools.run_code_parameters(confined_peek).stringify()
  assert_true(parameters.contains("Default 120000; capped at 600000"))
  assert_true(parameters.contains("sandbox_permissions"))
  let description = @tools.run_code_description(confined_peek)
  assert_true(description.contains("Nested tools retain their own policies"))
  assert_true(description.contains("Programs start with an empty environment."))
  assert_true(
    description.contains(
      "Each program starts in the Session's current directory. Running programs keep their initial directory.",
    ),
  )

  // A runtime that declares neither a budget nor a confinement advertises
  // neither control, rather than falling back to the static catalog set.
  let plain_peek : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(language_seam("python"))
  }
  let plain_parameters = @tools.run_code_parameters(plain_peek).stringify()
  assert_false(plain_parameters.contains("timeoutMs"))
  assert_false(plain_parameters.contains("sandbox_permissions"))
  let plain_description = @tools.run_code_description(plain_peek)
  assert_false(
    plain_description.contains("Programs start with an empty environment."),
  )
  assert_true(
    plain_description.contains(
      "Each program starts in the Session's current directory. Running programs keep their initial directory.",
    ),
  )
}

///|
test "advertises each control group independently of the other (ptc.ts:106)" {
  // `controlParameters` spreads the two groups separately, so a runtime that
  // supports a budget but not confinement advertises the budget alone. No
  // native case configures one group without the other; this reads the source
  // spread.
  let budget_only : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(
      @tools.ptc_runtime_seam(language="typescript", timeout={
        default_ms: 120_000,
        max_ms: 600_000,
      }),
    )
  }
  let parameters = @tools.run_code_parameters(budget_only).stringify()
  assert_true(parameters.contains("Default 120000; capped at 600000"))
  assert_false(parameters.contains("sandbox_permissions"))
  assert_false(
    @tools.run_code_description(budget_only).contains(
      "Nested tools retain their own policies",
    ),
  )
}

///|
test "keeps logs, result, and no output distinct in durable content (ptc.spec.ts:1584)" {
  assert_eq(
    render_output(json_of([("logs", Json::array([jstr("printed")]))])),
    "printed",
  )
  assert_eq(
    render_output(
      json_of([("logs", Json::array([])), ("result", jstr("returned"))]),
    ),
    "returned",
  )
  assert_eq(
    render_output(
      json_of([
        ("logs", Json::array([jstr("printed")])),
        ("result", jstr("returned")),
      ]),
    ),
    "printed\nreturned",
  )
  assert_eq(
    render_output(json_of([("logs", Json::array([]))])),
    "(run_code completed with no output)",
  )
}

///|
test "renders every non-string JSON root as pretty JSON while preserving strings raw (ptc.spec.ts:1795)" {
  let with_result = fn(value : Json) -> String raise Error {
    render_output(json_of([("logs", Json::array([])), ("result", value)]))
  }
  assert_eq(
    with_result(json_of([("n", jnum(42.0)), ("ok", Json::boolean(true))])),
    "{\n  \"n\": 42,\n  \"ok\": true\n}",
  )
  assert_eq(with_result(json_of([])), "{}")
  assert_eq(
    with_result(
      json_of([("outer", jarr([json_of([("inner", Json::boolean(true))])]))]),
    ),
    "{\n  \"outer\": [\n    {\n      \"inner\": true\n    }\n  ]\n}",
  )
  assert_eq(with_result(jarr([jstr("x"), jnum(2.0)])), "[\n  \"x\",\n  2\n]")
  assert_eq(with_result(jarr([])), "[]")
  assert_eq(with_result(Json::null()), "null")
  assert_eq(with_result(Json::boolean(false)), "false")
  assert_eq(with_result(jstr("raw")), "raw")
}

///|
test "renders deeply nested JSON without recursive traversal or quadratic indentation (ptc.spec.ts:1818)" {
  let leaf = json_of([
    ("emptyArray", jarr([])),
    ("emptyObject", json_of([])),
    ("pair", jarr([jstr("leaf"), jnum(2.0)])),
    (
      "record",
      json_of([("first", Json::boolean(true)), ("second", Json::null())]),
    ),
  ])
  let mut value = leaf
  for _ in 0..<5_000 {
    value = jarr([value])
  }
  let text = @tools.render_value(value)
  assert_true(text.has_prefix("[\n  [\n    ["))
  assert_true(text.contains("\"leaf\""))
  assert_true(text.has_suffix("]"))
  // Linear, not quadratic: past ten characters of total indentation the
  // renderer compacts every deeper subtree.
  assert_true(text.length() < 11_000)
}

///|
test "preserves partial enforcement and observed denial in successful output (ptc.spec.ts:2157)" {
  let output = json_of([
    ("logs", jarr([])),
    (
      "sandbox",
      json_of([
        ("mode", jstr("read-only")),
        ("enforcement", jstr("partial")),
        ("denied", Json::boolean(true)),
      ]),
    ),
  ])
  assert_eq(
    render_output(output),
    "File sandbox enforcement is partial on this host.\nThe read-only file sandbox denied an operation.",
  )
  // The denial clause carries the escalation guidance of the mounted runtime,
  // so a model that sees the denial also sees what a retry would cost.
  let confined : () -> @tools.PtcRuntimeSeam? = fn() {
    Some(
      @tools.ptc_runtime_seam(language="typescript", sandbox_mode="read-only"),
    )
  }
  let definition = @tools.run_code_output(confined)
  let text = rendered_text((definition.render)(Json::null(), output))
  assert_true(text.contains("Nested tools retain their own policies"))
}

///|
test "CodeRunFailedError is a harness failure with the CODE_RUN_FAILED code (ptc.spec.ts:1463)" {
  let failure = @tools.code_run_failed_error("boom")
  assert_eq(failure.code(), "CODE_RUN_FAILED")
  assert_eq(failure.name(), "CodeRunFailedError")
  assert_eq(failure.message(), "boom")
}

///|
test "rejects a binding argument that is not lossless JSON (ptc.spec.ts:1283)" {
  // A self-referential array cannot survive a JSON round trip.
  let items : Array[Json] = []
  let cyclic = Json::array(items)
  items.push(cyclic)
  let rejection = try {
    let _ = @tools.json_normalize_args(Some(cyclic))
    "accepted"
  } catch {
    error => @llm.error_chain(error)
  }
  assert_true(rejection.contains("lossless JSON"))
}

///|
test "rejects a binding call with no arguments object (ptc.spec.ts:1665)" {
  let rejection = try {
    let _ = @tools.json_normalize_args(None)
    "accepted"
  } catch {
    error => @llm.error_chain(error)
  }
  assert_eq(
    rejection, "tool arguments must be lossless JSON (call the tool with an arguments object, e.g. `{}`)",
  )
}

///|
test "dispatches and logs independent snapshots of the same lossless JSON value (ptc.spec.ts:1301)" {
  let argument = Json::array([jstr("same")])
  let normalized = @tools.json_normalize_args(Some(argument))
  assert_eq(normalized.dispatched.stringify(), "[\"same\"]")
  assert_eq(normalized.logged.stringify(), "[\"same\"]")
  // Neither the dispatch copy nor the log copy aliases the caller's value, and
  // the two do not alias each other: mutating one leaves the other intact.
  match argument {
    Json::Array(items) => items.push(jstr("later"))
    _ => abort("expected an array")
  }
  match normalized.dispatched {
    Json::Array(items) => items.push(jstr("dispatched-only"))
    _ => abort("expected an array")
  }
  assert_eq(normalized.dispatched.stringify(), "[\"same\",\"dispatched-only\"]")
  assert_eq(normalized.logged.stringify(), "[\"same\"]")
}

///|
test "declares the run_code output schema over logs, result, and sandbox facts (ptc.ts:346)" {
  // No case in `tests/ptc.spec.ts` pins this literal: the suite reaches the
  // output declaration only through the dispatch bridge this stage excludes.
  // The assertions below read the source record's fields, types, and
  // requiredness, and the catalog's generated `run_code` entry agrees with it.
  assert_eq(
    @tools.run_code_output_schema().stringify(),
    "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" +
    "\"logs\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}," +
    // `type: 'json'` is an author node with no enforced shape, so it projects
    // to an annotation-only schema.
    "\"result\":{}," +
    "\"sandbox\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" +
    "\"mode\":{\"type\":\"string\",\"enum\":[\"read-only\",\"workspace-write\",\"danger-full-access\"]}," +
    "\"denied\":{\"type\":\"boolean\"}," +
    "\"enforcement\":{\"type\":\"string\",\"enum\":[\"full\",\"partial\"]}}," +
    "\"required\":[\"mode\",\"denied\"]}}," +
    // Only the log array is required: a program may complete with no value and
    // a host may report no sandbox facts.
    "\"required\":[\"logs\"]}",
  )
}
