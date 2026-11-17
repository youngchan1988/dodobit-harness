// PTC mode `run_code` — the pure schema half: the language flavor table, the
// per-program execution controls, the model-facing description clauses, the
// argument-normalization boundary, and the iterative JSON presentation the
// tool's own result renderer is built on.
//
// Ported from deepseek-harness `packages/core/tools/src/ptc.ts` (792 lines at
// 0.2.1-rc.2),
// limited to the schema half this stage declares: `:22-288`, plus the schema
// emission members of `createRunCodeTool` (`:326-370` output schema and render
// closure, `:737-761` language-aware description and parameters). The dispatch
// bridge (`:289-763` minus those members) is NOT ported — it is driven by
// `PtcRuntime.run`, `session.append`, `approveEscalation`, `AbortController`
// and Promise concurrency, none of which reduce to the synchronous model.
//
// Deviations from the TS source, all deliberate:
//
// - `PtcRuntime` is not ported. The readers below touch exactly four of its
//   fields — `language`, `executionInstructions`, `timeout`, `sandboxMode` —
//   and reach all four through `peekRuntime`; the port carries them on
//   `PtcRuntimeSeam`. That record is a TEST SEAM, not a runtime: it has no
//   `run`, no session, no signal, and nothing outside tests constructs one. The
//   real runtime arrives with the dispatch bridge, which satisfies these
//   signatures from its own record.
// - `peekRuntime: () => PtcRuntime | undefined` becomes `() -> PtcRuntimeSeam?`.
//   Both branches the TS guard owns survive: `None` is "no runtime mounted"
//   (degrade to the TypeScript default), and an unknown `language` on a mounted
//   runtime is the loud rejection.
// - `RUN_CODE_FLAVORS` is built from `flavor_of`, an exhaustive match over
//   `PtcSdkLanguage`. The TS table is `satisfies`-checked against that union,
//   which makes "a language added to the union but not to the table" a
//   typecheck failure; an exhaustive match is the same guarantee from the same
//   compiler.
// - `Object.hasOwn(RUN_CODE_FLAVORS, language)`'s own-property read has no
//   counterpart: `Map::get` cannot reach an inherited member, so a language
//   named `toString` or `constructor` is simply absent — which is the branch
//   the TS guard exists to take.
// - `run_code`'s description and parameters are plain functions here
//   (`run_code_description` / `run_code_parameters`), not accessors installed
//   on a minted `ToolDefinition`. MoonBit has no property getters, and the
//   definition carrying them is minted by the dispatch bridge
//   (`createRunCodeTool`), which this stage excludes. The behavior the accessor
//   exists for — resolving the flavor at schema-emission time rather than at
//   registration — is preserved by resolving inside the function.
// - Plain `throw new Error(...)` sites (the flavor-table guard,
//   `jsonNormalizeArgs`'s rejections) raise the builtin `Failure`, MoonBit's
//   spelling of a plain error. `@llm.error_chain` renders it as its bare
//   message, which is what the TS callers read off `.message`.
// - 0.2.1 additions and where they live. `runCodeFlavor` is now a factory
//   (`run_code_flavor`) over three shipped flavors: the generic per-language
//   one, the TypeScript `function-body` variant, and Python; `resolve_flavor`
//   picks the `function-body` variant for a TypeScript runtime whose
//   `programFormat` says so, so the model-facing schema and the SDK
//   instructions always agree on the execution syntax. The working-directory
//   sentence now states that each program starts in the Session's current
//   directory and keeps it. The `justification` control asks for the user's
//   language. The dispatch-bridge behaviors 0.2.1 added — the
//   `createRunCodeTool(registry, options, ctx)` third parameter, the
//   `resolveWorkingDirectory` bridge option, `PtcCalls` gating, per-agent
//   `stateOwner` registration, and `meta` on the `tool/ptc-dispatch` event —
//   are NOT ported: the port has no `dsh-ptc-runtime` executor, the transport
//   remains the `PtcDispatchSeam` declared in `registry.mbt`, and
//   `ptc_calls.mbt` ports the `PtcCalls` policy gate on its own so the seam's
//   future implementation has the contract to satisfy. The deferred
//   image-context message upstream now carries source kind `'ptc-mode'`
//   (`ptc.ts:15`, emitted at `ptc.ts:644`); the port's `MessageSource` has no
//   such variant — the closed-enum stand-in for open upstream kinds is
//   `Named(String, ContextForm)`, so a ported bridge records it as
//   `Named("ptc-mode", ...)`. (The registry likewise declares a `'tool-registry'`
//   message source upstream, `index.ts:35`, with no emission site.)
// - `CodeRunFailedError extends HarnessError` becomes the suberror
//   `CodeRunFailedError` carrying the message, with `code` and `name`
//   accessors. MoonBit has no subclassing, so `HarnessError`'s payload cannot
//   be inherited; `@llm.is_harness_error` therefore does not recognise it —
//   match the suberror instead. This is the cut `json_schema.mbt` already
//   records for `JsonSchemaError`, which also extends `HarnessError` in TS.
// - `jsonNormalizeArgs`'s inner detail is not recoverable:
//   `@util.snapshot_json_value` reports a non-lossless value as `None` without
//   a reason, so the wrapper prefix ("tool arguments must be lossless JSON")
//   is kept and the `: <detail>` suffix is dropped.
// - The denial clause reads an absent `sandbox.mode` as an empty string. The TS
//   template interpolates JavaScript's `undefined` there instead, which is the
//   worse of the two renderings for a fact the output schema already declares
//   required; nothing off-contract produces a good one, so the port takes the
//   one that names no mode rather than a name that is not a mode.
// - `Json` object rendering is insertion-ordered in both languages — MoonBit's
//   `Map` is a linked hash map — with one edge left over: JavaScript's
//   `Object.keys` hoists integer-like keys ahead of the rest, which the port
//   does not. No `run_code` result is built from such a record.
//
// rc.3 location (`455686626d`): upstream moved `ptc.ts` out of
// `packages/core/tools` into `packages/core/tool-executor-ptc`, together with
// the dispatch bridge. Verified against that new location: the flavor table
// (`RUN_CODE_FLAVORS` with `typescript` / `python` and the
// `function-body` TypeScript variant), the tool and `code` descriptions,
// `RUN_CODE_CONTROLS`, the timeout/escalation control emission, and the
// working-directory sentence are textually unchanged. What changed there is
// runtime dependence: `controlParameters` and `resolveFlavor` now take a
// required runtime (the executor only projects a schema with one mounted) and
// the unknown-language guard moved to `requirePtcRuntime`. The port keeps its
// `PtcRuntimeSeam?` form — no runtime degrades to the TypeScript flavor and the
// static controls for catalog readers — and keeps the flavor-table rejection
// beside the projection; both are the documented test-seam deviation above.

///|
/// The model-facing name of the PTC mode tool.
/// Source: `ptc.ts:22` `RUN_CODE_NAME`.
pub const RUN_CODE_NAME : String = "run_code"

///|
/// The languages PTC mode ships a presentation for.
///
/// Source: `ptc.ts:81` `PtcSdkLanguage`. Both per-language tables — the flavors
/// below and the SDK renderers of the wire-projection half — are pinned against
/// this union, so a language added to one and not the other fails the compiler
/// instead of waiting for a runtime that reports it.
pub(all) enum PtcSdkLanguage {
  TypeScript
  Python
} derive(Eq, Debug)

///|
/// The runtime-facing spelling of one shipped SDK language.
/// Source: `ptc.ts:82` — the `'typescript' | 'python'` union's members.
pub fn PtcSdkLanguage::name(self : PtcSdkLanguage) -> String {
  match self {
    TypeScript => "typescript"
    Python => "python"
  }
}

///|
/// The language-specific `run_code` schema text: the tool `description` and its
/// `code` parameter description, kept together so a language's two model-facing
/// strings share one source of truth.
///
/// Source: `ptc.ts:32` `RunCodeFlavor`. The emitted flavor MUST match the
/// semantics the same language's SDK instructions promise, so the model never
/// receives a TypeScript schema beside a Python SDK.
pub(all) struct RunCodeFlavor {
  /// The tool `description` the model sees for this language.
  description : String
  /// The `code` parameter's description for this language.
  code_description : String
} derive(Eq, Debug)

///|
/// The program-syntax a mounted runtime evaluates: a `function-body` runtime
/// wraps the program in an async function (a `return` hands back a result); a
/// `repl` runtime evaluates statements (the program emits output).
///
/// Source: `PtcRuntime.programFormat` — the `'function-body' | 'repl'` union
/// (`ptc.ts:157` reads it, `ts-types.ts` defaults its SDK renderer parameter
/// to `'function-body'`). The schema half needs it because a TypeScript
/// runtime's flavor — and therefore the model-facing `code` description —
/// depends on it.
pub(all) enum PtcProgramFormat {
  FunctionBody
  Repl
} derive(Eq, Debug)

///|
/// The runtime-facing spelling of one program syntax.
/// Source: `ptc.ts:157` — the `'function-body'` / `'repl'` literals.
pub fn PtcProgramFormat::name(self : PtcProgramFormat) -> String {
  match self {
    FunctionBody => "function-body"
    Repl => "repl"
  }
}

///|
/// Build one language's `run_code` schema text. The tool-call rules stay here;
/// the runtime owns evaluation syntax and state retention.
///
/// Source: `ptc.ts:49` `runCodeFlavor` (added upstream in 0.2.1, replacing the
/// two hand-written `TYPESCRIPT_FLAVOR` / `PYTHON_FLAVOR` constants). The
/// defaults are the factory's own: the generic program description, the
/// curated-output instruction, and the per-language code description.
pub fn run_code_flavor(
  language : String,
  program_description? : String = "the program to execute",
  output_instruction? : String = "Curate the program output.",
  code_description? : String,
) -> RunCodeFlavor {
  let code_description = match code_description {
    Some(description) => description
    None =>
      "The \{language} program to execute, following this tool's execution instructions."
  }
  {
    description: "Execute a \{language} program against the available tools. Takes two required arguments: `code`, \{program_description}, and `description`, a short summary of what the program does. Call tools as `await tools.name(args)` per the declarations in the system prompt. \{output_instruction} Image-bearing subtool results are attached after the run.",
    code_description,
  }
}

///|
/// The TypeScript flavor: the fallback for a schema read with no runtime
/// mounted (see `resolve_flavor` for which readers reach that) and for a
/// TypeScript runtime evaluating REPL statements. A real `function-body`
/// assembly resolves `typescript_function_body_flavor` instead, so the model
/// never sees this fallback outside its own language and syntax.
/// Source: `ptc.ts:71` `TYPESCRIPT_FLAVOR`.
pub fn typescript_flavor() -> RunCodeFlavor {
  run_code_flavor("TypeScript")
}

///|
/// The TypeScript `function-body` flavor: the erasable-syntax body contract
/// with a `return`, matching the SDK instructions a `function-body` runtime
/// renders.
/// Source: `ptc.ts:72-76` `TYPESCRIPT_FUNCTION_FLAVOR`.
pub fn typescript_function_body_flavor() -> RunCodeFlavor {
  run_code_flavor(
    "TypeScript",
    program_description="the BODY of an async function (erasable syntax only; top-level `await` and `return` work)",
    output_instruction="Only what you print or return is program output — curate it.",
    code_description="The program: the body of an async TypeScript function.",
  )
}

///|
/// The Python flavor: the program to execute, matching `py-types.ts`'s SDK
/// instructions.
/// Source: `ptc.ts:77` `PYTHON_FLAVOR`.
pub fn python_flavor() -> RunCodeFlavor {
  run_code_flavor("Python")
}

///|
/// The flavor one shipped language presents.
///
/// Source: `ptc.ts:85` `RUN_CODE_FLAVORS satisfies Record<PtcSdkLanguage,
/// RunCodeFlavor>`. The exhaustive match is what the `satisfies` clause buys:
/// a language added to `PtcSdkLanguage` fails to compile here until it is given
/// a flavor.
pub fn flavor_of(language : PtcSdkLanguage) -> RunCodeFlavor {
  match language {
    TypeScript => typescript_flavor()
    Python => python_flavor()
  }
}

///|
/// Per-language `run_code` schema flavors, keyed by `PtcRuntimeSeam.language`.
///
/// Source: `ptc.ts:85` `RUN_CODE_FLAVORS`. The table stays keyed by `String`
/// because a mounted runtime's language is an unconstrained string: the union
/// above pins what the harness ships, and the absent-key branch of
/// `resolve_flavor` rejects what a mounted runtime may report beyond it.
pub fn run_code_flavors() -> Map[String, RunCodeFlavor] {
  let flavors : Map[String, RunCodeFlavor] = Map([])
  for language in [TypeScript, Python] {
    flavors[language.name()] = flavor_of(language)
  }
  flavors
}

///|
/// One JSON string rendered as a JSON literal, for embedding a runtime-supplied
/// value in a diagnostic. Source: `ptc.ts:155` — `JSON.stringify(name)`.
fn quoted(value : String) -> String {
  Json::string(value).stringify()
}

///|
/// One positive elapsed-time budget the host enforces on a program run.
/// Source: `PtcRuntime.timeout` (`packages/ptc/runtime/src/index.ts`) — the
/// `{ defaultMs, maxMs }` record the `timeoutMs` control description quotes.
pub(all) struct PtcTimeoutBudget {
  /// The budget a program gets when the call names none.
  default_ms : Int
  /// The deployment maximum a call's `timeoutMs` is capped at.
  max_ms : Int
} derive(Eq, Debug)

///|
/// The four fields of a mounted PTC runtime that schema emission reads.
///
/// Source: the `PtcRuntime` fields `ptc.ts` touches through `peekRuntime` —
/// `language` (`:151`), `executionInstructions` (`:745`), `timeout` (`:111`)
/// and `sandboxMode` (`:114`). This is a TEST SEAM, not a runtime: it carries
/// no `run`, no session and no signal, and nothing outside tests constructs
/// one. The real record arrives with the dispatch bridge, which reads these
/// same four fields off it.
pub(all) struct PtcRuntimeSeam {
  /// The loaded SDK language, an unconstrained string: a runtime may report one
  /// neither flavor table knows, which `resolve_flavor` rejects.
  language : String
  /// The program syntax the runtime evaluates; a TypeScript `function-body`
  /// runtime selects `typescript_function_body_flavor`. Upstream
  /// `PtcRuntime.programFormat` (`ptc.ts:157`); a missing runtime degrades to
  /// the REPL-agnostic generic flavor.
  program_format : PtcProgramFormat
  /// Instructions the runtime wants appended to the model-facing description;
  /// absent when it has none.
  execution_instructions : String?
  /// The budget the runtime enforces; absent when it enforces none, which hides
  /// the `timeoutMs` control.
  timeout : PtcTimeoutBudget?
  /// The standing sandbox mode; absent when the runtime does not confine
  /// programs, which hides the escalation pair and its clause.
  sandbox_mode : String?
} derive(Eq, Debug)

///|
/// One runtime seam over its fields. Source: the `PtcRuntime` member read
/// sites listed on `PtcRuntimeSeam`. `program_format` defaults to
/// `FunctionBody`, the TS SDK renderer parameter's default (`ts-types.ts`);
/// the seam needs no runtime mounted to carry the default a real runtime must
/// declare.
pub fn ptc_runtime_seam(
  language~ : String,
  program_format? : PtcProgramFormat = PtcProgramFormat::FunctionBody,
  execution_instructions? : String,
  timeout? : PtcTimeoutBudget,
  sandbox_mode? : String,
) -> PtcRuntimeSeam {
  { language, program_format, execution_instructions, timeout, sandbox_mode, }
}

///|
/// Resolve the `RunCodeFlavor` for the loaded runtime's language.
///
/// Source: `ptc.ts:143` `resolveFlavor`. Read at schema-emission time so the
/// model-visible `run_code` schema always matches the SDK section's language.
/// A missing runtime degrades to the TypeScript default; a mounted runtime
/// whose language has no flavor entry fails loud, exactly as the registry's
/// assembly-time check rejects such a language.
pub fn resolve_flavor(
  peek_runtime : () -> PtcRuntimeSeam?,
) -> RunCodeFlavor raise Error {
  match peek_runtime() {
    None =>
      // No runtime mounted: reached by definition readers and the doc-catalog
      // harvest, none of which feeds a model.
      typescript_flavor()
    Some(runtime) => {
      let flavors = run_code_flavors()
      match flavors.get(runtime.language) {
        Some(flavor) =>
          // A TypeScript `function-body` runtime presents the erasable-syntax
          // body contract; every other combination keeps its language flavor.
          // Source: `ptc.ts:157` `resolveFlavor`'s program-format switch.
          if runtime.language == "typescript" &&
            runtime.program_format is FunctionBody {
            typescript_function_body_flavor()
          } else {
            flavor
          }
        None => {
          let known : Array[String] = []
          for name, _ in flavors {
            known.push(quoted(name))
          }
          raise Failure(
            "dsh-tools: no run_code schema flavor registered for runtime language \{quoted(runtime.language)} (known: \{known.join(", ")})",
          )
        }
      }
    }
  }
}

///|
/// The `description` parameter's model-facing description: language-independent
/// (the UI label contract is the same for every runtime), shared between the
/// static spec and the language-aware parameters emission so the two can never
/// drift.
/// Source: `ptc.ts:92` `RUN_CODE_DESCRIPTION_PARAM_DESCRIPTION`.
pub const RUN_CODE_DESCRIPTION_PARAM_DESCRIPTION : String = "Clear, concise description of what this program does in active voice, 5-10 words (shown in the UI). Examples: \"Count TODO markers across packages\"; \"Read failing test and its fixture\"; \"Rename config key in every cordis.yml\"."

///|
/// The sandbox modes a program may escalate to.
/// Source: `ptc.ts:103` — `ESCALATION_TARGETS`, defined at
/// `packages/sandbox/sandbox/src/index.ts` as the modes above the standing
/// `read-only` default and pinned by `escalation.spec.ts:28`.
fn escalation_targets() -> Array[String] {
  ["workspace-write", "danger-full-access"]
}

///|
/// The escalation clause appended to the model-facing `run_code` description
/// when the mounted runtime confines programs at all.
/// Source: `ptc.ts:122` `escalationGuidance`.
pub const ESCALATION_GUIDANCE : String = " A sandbox escalation approves this complete program for one execution only. Nested tools retain their own policies and approvals. Request wider access only after evidence of a denial. Earlier effects may already have completed: inspect them before explicitly retrying. Programs are never replayed automatically."

///|
/// One JSON object over already-built fields, in the order given.
fn json_object(fields : Array[(String, Json)]) -> Json {
  let entries : Map[String, Json] = Map([])
  for field in fields {
    entries[field.0] = field.1
  }
  Json::object(entries)
}

///|
/// One JSON array of strings.
fn string_array(values : Array[String]) -> Json {
  let items : Array[Json] = []
  for value in values {
    items.push(Json::string(value))
  }
  Json::array(items)
}

///|
/// One `timeoutMs` control parameter over the given description.
/// Source: `ptc.ts:102`, whose description is swapped by `controlParameters`.
fn timeout_ms_control(description : String) -> Json {
  json_object([
    ("type", Json::string("number")),
    ("description", Json::string(description)),
  ])
}

///|
/// The three per-program execution controls every runtime-independent reader
/// sees: the budget, and the sandbox escalation pair.
///
/// Source: `ptc.ts:101` `RUN_CODE_CONTROLS`. Returned fresh per call because
/// the port's JSON containers are mutable; the TS constant is frozen.
pub fn run_code_controls() -> Map[String, Json] {
  let controls : Map[String, Json] = Map([])
  controls["timeoutMs"] = timeout_ms_control(
    "Positive elapsed-time budget in milliseconds, capped by the deployment maximum.",
  )
  controls["sandbox_permissions"] = json_object([
    ("type", Json::string("string")),
    ("enum", string_array(escalation_targets())),
    (
      "description",
      Json::string(
        "Wider sandbox mode for this complete program execution; requires justification and approval.",
      ),
    ),
  ])
  controls["justification"] = json_object([
    ("type", Json::string("string")),
    (
      "description",
      Json::string(
        "Reason this complete program needs wider access, shown to the user for approval. Use the language of the user’s current request.",
      ),
    ),
  ])
  controls
}

///|
/// The execution controls a mounted runtime actually supports.
///
/// Source: `ptc.ts:106` `controlParameters`. A catalog reader has no mounted
/// runtime, so it sees every control; a real runtime sees only the ones its own
/// fields declare — the budget only with a `timeout`, the escalation pair only
/// with a `sandboxMode` — and a runtime that declares neither advertises no
/// controls at all rather than the static set.
pub fn control_parameters(runtime : PtcRuntimeSeam?) -> Map[String, Json] {
  let static_controls = run_code_controls()
  match runtime {
    None => static_controls
    Some(seam) => {
      let controls : Map[String, Json] = Map([])
      match seam.timeout {
        Some(budget) =>
          controls["timeoutMs"] = timeout_ms_control(
            "Positive elapsed-time budget in milliseconds, including nested tool and approval waits. Default \{budget.default_ms}; capped at \{budget.max_ms}. Zero does not disable the deadline.",
          )
        None => ()
      }
      match seam.sandbox_mode {
        Some(_) => {
          controls["sandbox_permissions"] = static_controls["sandbox_permissions"]
          controls["justification"] = static_controls["justification"]
        }
        None => ()
      }
      controls
    }
  }
}

///|
/// The escalation clause for a mounted runtime's description.
/// Source: `ptc.ts:122` `escalationGuidance`: empty unless the runtime confines
/// programs, in which case the clause explains the one-execution scope.
pub fn escalation_guidance(runtime : PtcRuntimeSeam?) -> String {
  match runtime {
    Some(seam) =>
      match seam.sandbox_mode {
        Some(_) => ESCALATION_GUIDANCE
        None => ""
      }
    None => ""
  }
}

///|
/// The model-facing `run_code` description for the loaded runtime's language.
///
/// Source: `ptc.ts:741-750`, the language-aware `description` accessor: the
/// flavor's own description, then the runtime's execution instructions when it
/// has any, then the working-directory sentence, then the escalation clause.
pub fn run_code_description(
  peek_runtime : () -> PtcRuntimeSeam?,
) -> String raise Error {
  let runtime = peek_runtime()
  let instructions = match runtime {
    Some(seam) =>
      match seam.execution_instructions {
        Some(text) => if text == "" { "" } else { " \{text}" }
        None => ""
      }
    None => ""
  }
  let working_directory = match runtime {
    // 0.2.1: working-directory state is captured at program start by the
    // bridge's `resolveWorkingDirectory` (`index.ts:949-956`, `ptc.ts:337`),
    // so the description promises the directory a program STARTS with and
    // that running programs keep it.
    Some(_) =>
      " Each program starts in the Session's current directory. Running programs keep their initial directory."
    None => ""
  }
  let flavor_description = resolve_flavor(peek_runtime).description
  flavor_description +
  instructions +
  working_directory +
  escalation_guidance(runtime)
}

///|
/// The model-facing `run_code` parameter schema for the loaded runtime's
/// language.
///
/// Source: `ptc.ts:752-761`, the language-aware `parameters` accessor: the two
/// required model-facing arguments, then the controls the runtime supports,
/// recompiled through the same spec→schema projection `define_tool` applies so
/// the emitted schema always matches the validated specification.
pub fn run_code_parameters(
  peek_runtime : () -> PtcRuntimeSeam?,
) -> Json raise Error {
  let flavor = resolve_flavor(peek_runtime)
  let spec : Map[String, Json] = Map([])
  spec["code"] = json_object([
    ("type", Json::string("string")),
    ("required", Json::boolean(true)),
    ("description", Json::string(flavor.code_description)),
  ])
  spec["description"] = json_object([
    ("type", Json::string("string")),
    ("required", Json::boolean(true)),
    ("description", Json::string(RUN_CODE_DESCRIPTION_PARAM_DESCRIPTION)),
  ])
  for key, value in control_parameters(peek_runtime()) {
    spec[key] = value
  }
  parameter_schema_spec_to_json_schema(Json::object(spec))
}

///|
/// Thrown by `run_code` when the program run itself failed — a program
/// exception, a budget expiry, an abort, or substrate death.
///
/// Source: `ptc.ts:196` `CodeRunFailedError`. The TS class extends
/// `HarnessError` with the `CODE_RUN_FAILED` code; the port carries the code as
/// an accessor, following `json_schema.mbt`. The registry's execution pipeline
/// converts it into a structured `isError` result whose text carries the
/// failure kind plus the captured logs, so the model can self-correct.
pub(all) suberror CodeRunFailedError {
  /// The failure detail as the run's transport reported it.
  CodeRunFailedError(String)
}

///|
/// Build one program-run failure. Source: `ptc.ts:197` `constructor`.
pub fn code_run_failed_error(message : String) -> CodeRunFailedError {
  CodeRunFailedError(message)
}

///|
/// Stable machine-routable code of one program-run failure.
/// Source: `ptc.ts:198` `CODE_RUN_FAILED`.
pub fn CodeRunFailedError::code(_self : CodeRunFailedError) -> String {
  "CODE_RUN_FAILED"
}

///|
/// The rendered message of one program-run failure.
/// Source: `ptc.ts:197` — the `message` the constructor was given.
pub fn CodeRunFailedError::message(self : CodeRunFailedError) -> String {
  match self {
    CodeRunFailedError(message) => message
  }
}

///|
/// The failure's own name, which the TS class sets so a routed failure reads as
/// `CodeRunFailedError` rather than as its base class.
/// Source: `ptc.ts:199` `this.name = 'CodeRunFailedError'`.
pub fn CodeRunFailedError::name(_self : CodeRunFailedError) -> String {
  "CodeRunFailedError"
}

///|
/// One binding call's arguments, detached for dispatch and for durable logging.
///
/// Source: `ptc.ts:215` — the inline `{ dispatched, logged }` return type.
pub(all) struct JsonNormalizedArgs {
  /// The value handed to the tool.
  dispatched : Json
  /// The value appended to the dispatch log; a second, independent snapshot.
  logged : Json
} derive(Eq, Debug)

///|
/// Snapshot one binding call's argument as lossless JSON, then snapshot that
/// detached value again so dispatch and logging stay independent.
///
/// Source: `ptc.ts:216` `jsonNormalizeArgs`. `None` is the TS `undefined`: a
/// binding called with no arguments object at all, which is a different
/// rejection from a value that cannot survive a JSON round trip.
pub fn json_normalize_args(value : Json?) -> JsonNormalizedArgs raise Error {
  let snapshot = match value {
    None =>
      raise Failure(
        "tool arguments must be lossless JSON (call the tool with an arguments object, e.g. `{}`)",
      )
    Some(argument) =>
      match @util.snapshot_json_value(argument) {
        Some(snapshot) => snapshot
        // The TS wrapper appends the snapshot failure's own message here; the
        // port's snapshot reports the rejection without a reason, so the prefix
        // is all that survives.
        None => raise Failure("tool arguments must be lossless JSON")
      }
  }
  let logged = match @util.snapshot_json_value(snapshot) {
    Some(logged) => logged
    // Unreachable: `snapshot` is already a detached lossless JSON value, which
    // is exactly what the walker accepts by construction. The TS keeps the same
    // guard behind a `v8 ignore`; the port keeps it so the failure would be a
    // message rather than an abort.
    None =>
      raise Failure("tool arguments could not be detached for durable logging")
  }
  { dispatched: snapshot, logged, }
}

///|
/// Two-space JSON presentation, matching the shallow `run_code` text contract.
/// Source: `ptc.ts:228` `JSON_INDENT`.
const JSON_INDENT : String = "  "

///|
/// The total indentation budget of one rendered subtree.
///
/// Source: `ptc.ts:235` `MAX_JSON_INDENT_CHARS` — ECMAScript caps
/// `JSON.stringify`'s `space` string at ten characters, and the renderer caps
/// TOTAL indentation there too, compacting deeper subtrees so formatted output
/// stays linear in the canonical JSON size.
const MAX_JSON_INDENT_CHARS : Int = 10

///|
/// A pending fragment in the iterative JSON presentation traversal.
/// Source: `ptc.ts:238` `JsonRenderTask`.
priv enum JsonRenderTask {
  /// Literal text to append verbatim.
  RenderText(String)
  /// One value to render, its container depth, and whether an ancestor already
  /// exceeded the indentation budget.
  RenderValue(Json, Int, Bool)
}

///|
/// Render one non-string JSON root without recursive traversal or unbounded
/// indentation growth.
///
/// Source: `ptc.ts:245` `renderJsonValue`. The traversal keeps its own stack
/// because a result tree thousands of levels deep would otherwise exhaust the
/// call stack, and it compacts every subtree past `MAX_JSON_INDENT_CHARS` so a
/// deep tree costs linear, not quadratic, space.
fn render_json_value(value : Json) -> String {
  let chunks : Array[String] = []
  let tasks : Array[JsonRenderTask] = [RenderValue(value, 0, false)]
  while tasks.length() > 0 {
    let task = match tasks.pop() {
      Some(task) => task
      None => break
    }
    match task {
      RenderText(text) => chunks.push(text)
      RenderValue(current, depth, parent_compact) =>
        match current {
          Json::Null => chunks.push("null")
          Json::True => chunks.push("true")
          Json::False => chunks.push("false")
          // `String(number)` in TS; the fresh `Json::number` drops any parsed
          // `repr`, which is what `String` reads past.
          Json::Number(number, ..) =>
            chunks.push(Json::number(number).stringify())
          Json::String(text) => chunks.push(Json::string(text).stringify())
          Json::Array(items) => {
            let compact = parent_compact ||
              (depth + 1) * JSON_INDENT.length() > MAX_JSON_INDENT_CHARS
            chunks.push("[")
            if items.length() == 0 {
              chunks.push("]")
              continue
            }
            let child_depth = depth + 1
            tasks.push(
              RenderText(
                if compact {
                  "]"
                } else {
                  "\n\{JSON_INDENT.repeat(depth)}]"
                },
              ),
            )
            for index = items.length() - 1; index >= 0; index = index - 1 {
              tasks.push(RenderValue(items[index], child_depth, compact))
              tasks.push(
                RenderText(
                  if compact {
                    if index == 0 {
                      ""
                    } else {
                      ","
                    }
                  } else if index == 0 {
                    "\n\{JSON_INDENT.repeat(child_depth)}"
                  } else {
                    ",\n\{JSON_INDENT.repeat(child_depth)}"
                  },
                ),
              )
            }
          }
          Json::Object(entries) => {
            let compact = parent_compact ||
              (depth + 1) * JSON_INDENT.length() > MAX_JSON_INDENT_CHARS
            // MoonBit's `Map` is a linked hash map, so this is the TS
            // `Object.keys` order.
            let keys : Array[String] = []
            for key, _ in entries {
              keys.push(key)
            }
            chunks.push("{")
            if keys.length() == 0 {
              chunks.push("}")
              continue
            }
            let child_depth = depth + 1
            tasks.push(
              RenderText(
                if compact {
                  "}"
                } else {
                  "\n\{JSON_INDENT.repeat(depth)}}"
                },
              ),
            )
            for index = keys.length() - 1; index >= 0; index = index - 1 {
              let key = keys[index]
              let item = match entries.get(key) {
                Some(item) => item
                None => continue
              }
              tasks.push(RenderValue(item, child_depth, compact))
              tasks.push(
                RenderText(
                  if compact {
                    "\{if index == 0 { "" } else { "," }}\{quoted(key)}:"
                  } else {
                    "\{if index == 0 { "\n" } else { ",\n" }}\{JSON_INDENT.repeat(child_depth)}\{quoted(key)}: "
                  },
                ),
              )
            }
          }
        }
    }
  }
  chunks.join("")
}

///|
/// Render one present program completion value for the model-facing result
/// text: a string is its own presentation, everything else is pretty JSON.
/// Source: `ptc.ts:283` `renderValue`.
pub fn render_value(value : Json) -> String {
  match value {
    Json::String(text) => text
    _ => render_json_value(value)
  }
}

///|
/// One field of a JSON object, or `None` for a missing field or a non-object.
fn json_field(value : Json, key : String) -> Json? {
  match value {
    Json::Object(entries) => entries.get(key)
    _ => None
  }
}

///|
/// The `run_code` output schema: the captured logs, the optional program
/// result, and the sandbox facts the host observed.
///
/// Source: `ptc.ts:346-363` `output.schema`, the author spec `defineTool`
/// compiles. No case in `tests/ptc.spec.ts` pins this record; the fields, their
/// types and their requiredness are read off the source literal and
/// `docs/tool-catalog.md`'s generated `run_code` entry.
fn run_code_output_schema_spec() -> Json {
  json_object([
    ("type", Json::string("object")),
    ("additionalProperties", Json::boolean(false)),
    (
      "properties",
      json_object([
        (
          "logs",
          json_object([
            ("type", Json::string("array")),
            ("required", Json::boolean(true)),
            ("items", json_object([("type", Json::string("string"))])),
          ]),
        ),
        ("result", json_object([("type", Json::string("json"))])),
        (
          "sandbox",
          json_object([
            ("type", Json::string("object")),
            ("additionalProperties", Json::boolean(false)),
            (
              "properties",
              json_object([
                (
                  "mode",
                  json_object([
                    ("type", Json::string("string")),
                    ("required", Json::boolean(true)),
                    (
                      "enum",
                      string_array([
                        "read-only", "workspace-write", "danger-full-access",
                      ]),
                    ),
                  ]),
                ),
                (
                  "denied",
                  json_object([
                    ("type", Json::string("boolean")),
                    ("required", Json::boolean(true)),
                  ]),
                ),
                (
                  "enforcement",
                  json_object([
                    ("type", Json::string("string")),
                    ("enum", string_array(["full", "partial"])),
                  ]),
                ),
              ]),
            ),
          ]),
        ),
      ]),
    ),
  ])
}

///|
/// The enforced schema of one `run_code` output.
/// Source: `ptc.ts:347` — the spec above projected by the same compiler
/// `define_tool` runs over `output.schema`.
pub fn run_code_output_schema() -> Json raise Error {
  value_schema_spec_to_json_schema(run_code_output_schema_spec())
}

///|
/// Present one `run_code` output: the captured logs, then the curated result,
/// then the sandbox facts, or the empty-run notice when all three are absent.
///
/// Source: `ptc.ts:364-370` `output.render`. The escalation clause is resolved
/// at render time against the same runtime the schema reads, so a denial
/// explanation matches the schema the model was given.
fn render_run_code_output(
  peek_runtime : () -> PtcRuntimeSeam?,
  value : Json,
) -> String {
  let parts : Array[String] = []
  let logs = match json_field(value, "logs") {
    Some(Json::Array(entries)) => {
      let texts : Array[String] = []
      for entry in entries {
        match entry {
          Json::String(text) => texts.push(text)
          _ => ()
        }
      }
      texts.join("\n")
    }
    _ => ""
  }
  if logs.length() > 0 {
    parts.push(logs)
  }
  match json_field(value, "result") {
    Some(result) => {
      let rendered = render_value(result)
      if rendered.length() > 0 {
        parts.push(rendered)
      }
    }
    None => ()
  }
  let sandbox = json_field(value, "sandbox")
  match sandbox {
    Some(facts) => {
      match json_field(facts, "enforcement") {
        Some(Json::String(enforcement)) =>
          if enforcement == "partial" {
            parts.push("File sandbox enforcement is partial on this host.")
          }
        _ => ()
      }
      if json_field(facts, "denied") is Some(Json::True) {
        let mode = match json_field(facts, "mode") {
          Some(Json::String(mode)) => mode
          _ => ""
        }
        parts.push(
          "The \{mode} file sandbox denied an operation.\{escalation_guidance(peek_runtime())}",
        )
      }
    }
    None => ()
  }
  if parts.length() > 0 {
    parts.join("\n")
  } else {
    "(run_code completed with no output)"
  }
}

///|
/// The `run_code` output declaration: the canonical schema plus the render
/// closure the registry's pipeline projects into durable content.
///
/// Source: `ptc.ts:346-371` `output`. Building it takes the same `peekRuntime`
/// the description and parameters take, because the render closure's escalation
/// clause reads the mounted runtime.
pub fn run_code_output(
  peek_runtime : () -> PtcRuntimeSeam?,
) -> ToolOutputDefinition raise Error {
  {
    schema: run_code_output_schema(),
    render: fn(_args, value) {
      [@llm.Text({ text: render_run_code_output(peek_runtime, value), })]
    },
    presentation_meta: None,
  }
}
