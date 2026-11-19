// Unified JSON-value schema DSL, compilation, and typed tool helper.
//
// Ported from deepseek-harness `packages/core/tools/src/schema.ts` (617
// lines).
//
// Deviations from the TS source, all deliberate:
//
// - An author schema arrives as `Json`, not as `ValueSchemaSpec`. The TS union
//   (`StringValueSchemaSpec` … `OneOfValueSchemaSpec`) is a compile-time
//   surface for TypeScript callers; what the module actually *does* at runtime
//   is compile an untrusted record and reject the forms outside the DSL, and
//   that compiler is what this stage ports. MoonBit has no structural typing,
//   so a port-local union could not represent the malformed inputs the suite
//   pins (`{ type: 'object' }` with no openness decision, `{ oneOf: [...] }`
//   with one branch, `{ type: 'number', enum: ['1'] }`); `Json` can, and every
//   one of those rejections survives. This is the same cut the stage makes for
//   `InferValue` / `InferArgs` (`schema.ts:124-175`), which are excluded as
//   pure type-level machinery with no runtime behavior: the port keeps the
//   runtime compiler and drops the type-level author surface.
// - `ValueSchemaAnnotations`, `ParameterPropertySpec` and
//   `ParameterSchemaSpec` go with it — they are the type-level spelling of the
//   same records. `ParameterJsonSchema` is likewise not a port type: it is
//   `ObjectJsonSchema` narrowed to a required `properties`, which the raw
//   schema validator already enforces.
// - `Simplified`/`Simplify`, `StringKeyOf`, `RequiredKeys`,
//   `InferProperty`/`InferProperties`/`InferObject`/`InferScalar`/
//   `NextInferenceDepth`/`InferValueAt`/`InferValue`/`InferArgs` are NOT
//   ported — the stage's declared exclusion, and the same category as the
//   `ValueSchemaSpec` union above.
// - `__proto__` assignment (`assignCompiledNode`'s `Object.defineProperty`,
//   and the `schema.spec.ts:131` case that pins it) has no counterpart. The
//   define-without-`__proto__`-semantics dance exists because a plain
//   `target[key] = node` write on a JavaScript object literal would reach the
//   prototype chain for that one key; `Map` has no prototype chain, so the
//   port writes the key directly and the case passes for the ordinary reason.
// - `isJsonSchemaRecord` / `isPlainJsonArray` become the shape tests they
//   reduce to for `Json` — see `json_schema.mbt`'s header.
// - `runSchemaCompiler` keeps the TS task graph rather than recursing, for the
//   reason `json_schema.mbt`'s header gives: the suite pins 5000 nested
//   unions. Its `OneOfNode` destination writes by index into a pre-sized
//   branch array, which is what the TS sparse-array write amounts to given the
//   compiler schedules branches in index order.
//
// `DefineToolOptions` callback notes:
//
// - `finalizeContent` (TS `ToolDefinition.finalizeContent`) and the 0.2.1
//   `projectContent` both take the registry's `ToolExecution` and
//   `ToolExecutionResult`; the execution pipeline landed in stage 9, so both
//   callbacks are ported here. `deferLoading` (0.2.1) is a plain boolean flag
//   forwarded verbatim.
// - `presentCall` / `presentResult` return `ToolCallView` / `ToolResultView`,
//   the render-intent unions of `presentation.ts`; stage 8 owns that module and
//   has landed it, so both callbacks are ported here with the identical
//   soft-validation rule `isConcurrencySafe` already carries: validate first
//   and fall back to `None` rather than raising, because a UI replays arbitrary
//   logged arguments (`schema.ts:600-612`).

///|
/// Invalid model-generated arguments for a typed tool.
///
/// Source: `schema.ts:461` `ToolArgsError`. The TS class extends
/// `HarnessError` with the `INVALID_ARGS` code; the port carries the code as an
/// accessor, following `json_schema.mbt`.
pub(all) suberror ToolArgsError {
  /// Individual violations in schema-walk order.
  ToolArgsError(Array[String])
}

///|
/// Build one argument rejection. Source: `schema.ts:465` `constructor`.
pub fn tool_args_error(violations : Array[String]) -> ToolArgsError {
  ToolArgsError(violations)
}

///|
/// The individual violations of one argument rejection.
/// Source: `schema.ts:463` `violations`.
pub fn ToolArgsError::violations(self : ToolArgsError) -> Array[String] {
  match self {
    ToolArgsError(violations) => violations
  }
}

///|
/// The rendered message of one argument rejection.
/// Source: `schema.ts:466` — `invalid arguments: <joined violations>`.
pub fn ToolArgsError::message(self : ToolArgsError) -> String {
  "invalid arguments: \{self.violations().join("; ")}"
}

///|
/// Stable machine-routable code of one argument rejection.
/// Source: `schema.ts:466` `INVALID_ARGS`.
pub fn ToolArgsError::code(_self : ToolArgsError) -> String {
  "INVALID_ARGS"
}

///|
/// A rejected `defineTool` option that is not a schema rejection.
///
/// Source: `schema.ts:564` — `defineTool` throws a plain `Error` for an
/// unusable timeout budget, while schema failures go through
/// `JsonSchemaError`. The port keeps the two distinguishable by giving this one
/// its own suberror; both reach the caller as `Error`, which is what a MoonBit
/// `raise` can carry.
pub(all) suberror DefineToolError {
  InvalidTimeout(String)
}

///|
/// Annotation keywords shared by every author-facing schema node.
/// Source: `schema.ts:177` `ANNOTATION_KEYS`.
let annotation_keys : Array[String] = [
  "description", "title", "default", "examples",
]

///|
/// Throw one author-schema violation through the shared schema error type.
/// Source: `schema.ts:180` `authorError`.
///
/// Generic in the result so a call site in a value position can use it the way
/// the TS `never` return type does; the body always raises.
fn[T] author_error(message : String) -> T raise JsonSchemaError {
  raise JsonSchemaError([message])
}

///|
/// Copy own annotation fields for validation by the raw-schema boundary.
/// Source: `schema.ts:185` `copyAnnotations`.
fn copy_annotations(
  source : Map[String, Json],
  target : Map[String, Json],
) -> Unit {
  for key in annotation_keys {
    match source.get(key) {
      Some(value) => target[key] = value
      None => ()
    }
  }
}

///|
/// Reject author-only keys outside one node's declared vocabulary.
/// Source: `schema.ts:193` `assertAuthorKeys`.
fn assert_author_keys(
  source : Map[String, Json],
  path : String,
  allowed : Array[String],
) -> Unit raise JsonSchemaError {
  let keys : Array[String] = []
  source.each(fn(key, _) { keys.push(key) })
  for key in keys {
    if !allowed.contains(key) {
      author_error("\{path}.\{key} is not supported by the value schema DSL")
    }
  }
}

///|
/// A detached copy of one JSON array, matching the TS `Array.from` copy the
/// compiler makes when it adopts a caller's `enum` values.
fn copy_json_array(values : Array[Json]) -> Array[Json] {
  let copied : Array[Json] = []
  for value in values {
    copied.push(value)
  }
  copied
}

///|
/// Render a string list as a JSON array — the `required` declaration.
fn json_string_array(values : Array[String]) -> Json {
  let encoded : Array[Json] = []
  for value in values {
    encoded.push(Json::string(value))
  }
  Json::array(encoded)
}

///|
/// The scalar author types that carry `enum` and `const`.
/// Source: `schema.ts:396-401` — the `case` labels of the scalar arm.
let scalar_author_types : Array[String] = [
  "string", "number", "integer", "boolean", "null",
]

///|
/// One node's admitted author keys: the shared annotation keys plus the keys
/// that node form adds. Source: `schema.ts:335` `assertAuthorKeys` call sites.
fn node_author_keys(
  author_keys : Array[String],
  extra : Array[String],
) -> Array[String] {
  let allowed : Array[String] = []
  for key in author_keys {
    allowed.push(key)
  }
  for key in extra {
    allowed.push(key)
  }
  allowed
}

///|
/// Compiled form of one implicit property map.
/// Source: `schema.ts:200` `CompiledPropertyMap`.
priv struct CompiledPropertyMap {
  properties : Map[String, Json]
  mut required : Array[String]?
}

///|
/// Mutable holder used only while an iterative compilation root is unresolved.
/// Source: `schema.ts:206` `CompileRoot`.
priv struct JsonHolder {
  mut value : Json?
}

///|
/// The holder twin of `JsonHolder` for a property-map root.
/// Source: `schema.ts:206` `CompileRoot<CompiledPropertyMap>`.
priv struct PropertyMapHolder {
  mut value : CompiledPropertyMap?
}

///|
/// Where one compiled value node is installed.
/// Source: `schema.ts:211` `NodeDestination`.
priv enum NodeDestination {
  RootNode(JsonHolder)
  PropertyNode(Map[String, Json], String)
  /// The containing object node's entries; the task installs `items`.
  ItemNode(Map[String, Json])
  OneOfNode(Array[Json], Int)
}

///|
/// Where one compiled property map is installed.
/// Source: `schema.ts:218` `PropertyMapDestination`.
priv enum PropertyMapDestination {
  RootPropertyMap(PropertyMapHolder)
  ObjectPropertyMap(Map[String, Json])
}

///|
/// Deferred work for the stack-safe author-schema compilation.
/// Source: `schema.ts:223` `CompileTask`.
priv enum CompileTask {
  /// `(input, path, allowRequired, destination)`.
  CompileValue(Json, String, Bool, NodeDestination)
  CompilePropertyMap(Json, String, PropertyMapDestination)
  /// `(property, path, key, properties, required)`.
  CompileProperty(Json, String, String, Map[String, Json], Array[String])
  CompilePropertyMapTail(
    CompiledPropertyMap,
    Array[String],
    PropertyMapDestination
  )
  CompileLeave(Json)
}

///|
/// Install a compiled node at its destination.
/// Source: `schema.ts:243` `assignCompiledNode`. The TS property case uses
/// `Object.defineProperty` to avoid `__proto__` assignment semantics; a `Map`
/// write has no such semantics, so the port writes the key directly.
fn assign_compiled_node(destination : NodeDestination, node : Json) -> Unit {
  match destination {
    RootNode(holder) => holder.value = Some(node)
    PropertyNode(target, key) => target[key] = node
    ItemNode(target) => target["items"] = node
    OneOfNode(target, index) => target[index] = node
  }
}

///|
/// Install a compiled property map at its root or containing object node.
/// Source: `schema.ts:266` `assignCompiledPropertyMap`.
fn assign_compiled_property_map(
  destination : PropertyMapDestination,
  compiled : CompiledPropertyMap,
) -> Unit {
  match destination {
    RootPropertyMap(holder) => holder.value = Some(compiled)
    ObjectPropertyMap(target) =>
      target["properties"] = Json::object(compiled.properties)
  }
}

///|
/// Execute an author-schema compilation task graph without recursive descent.
/// Source: `schema.ts:275` `runSchemaCompiler`.
fn run_schema_compiler(initial : CompileTask) -> Unit raise JsonSchemaError {
  let seen : Array[Json] = []
  let tasks : Array[CompileTask] = [initial]
  while tasks.length() > 0 {
    let task = tasks.pop().unwrap()
    match task {
      CompileLeave(input) => close_walk_path(seen, input)
      CompilePropertyMapTail(compiled, required, destination) =>
        if required.length() > 0 {
          compiled.required = Some(required)
          match destination {
            ObjectPropertyMap(target) =>
              target["required"] = json_string_array(required)
            RootPropertyMap(_) => ()
          }
        }
      CompileProperty(property, path, key, properties, required) => {
        let entries = as_object(property)
        if entries is None {
          author_error("\{path} must be a value schema object")
        }
        let entries = entries.unwrap()
        match entries.get("required") {
          Some(declared) =>
            if !(declared is True) {
              author_error("\{path}.required must be true when present")
            } else {
              required.push(key)
            }
          None => ()
        }
        tasks.push(
          CompileValue(property, path, true, PropertyNode(properties, key)),
        )
      }
      CompilePropertyMap(input, path, destination) => {
        let entries = as_object(input)
        if entries is None {
          author_error("\{path} must be an object of value schemas")
        }
        if on_walk_path(seen, input) {
          author_error("\{path} is circular")
        }
        seen.push(input)
        let compiled : CompiledPropertyMap = {
          properties: Map([]),
          required: None,
        }
        let required : Array[String] = []
        assign_compiled_property_map(destination, compiled)
        tasks.push(CompileLeave(input))
        tasks.push(CompilePropertyMapTail(compiled, required, destination))
        let keys : Array[String] = []
        entries.unwrap().each(fn(key, _) { keys.push(key) })
        for index = keys.length() - 1; index >= 0; index = index - 1 {
          let key = keys[index]
          tasks.push(
            CompileProperty(
              entries.unwrap()[key],
              "\{path}.\{key}",
              key,
              compiled.properties,
              required,
            ),
          )
        }
      }
      CompileValue(input, path, allow_required, destination) => {
        let entries = as_object(input)
        if entries is None {
          author_error("\{path} must be a value schema object")
        }
        let entries = entries.unwrap()
        if on_walk_path(seen, input) {
          author_error("\{path} is circular")
        }
        seen.push(input)
        let author_keys : Array[String] = []
        for key in annotation_keys {
          author_keys.push(key)
        }
        if allow_required {
          author_keys.push("required")
        }
        let node : Map[String, Json] = Map([])
        assign_compiled_node(destination, Json::object(node))
        tasks.push(CompileLeave(input))

        match entries.get("oneOf") {
          Some(branches_value) => {
            assert_author_keys(
              entries,
              path,
              node_author_keys(author_keys, ["oneOf", "type"]),
            )
            if entries.contains("type") {
              author_error("\{path} cannot declare both type and oneOf")
            }
            let branches = match as_array(branches_value) {
              Some(branches) => branches
              None =>
                author_error(
                  "\{path}.oneOf must be an array of at least two value schemas",
                )
            }
            // Pre-sized so each branch task installs at its own index, which is
            // the order the reverse push below makes them run in.
            let compiled : Array[Json] = []
            let mut placeholder = 0
            while placeholder < branches.length() {
              compiled.push(Json::null())
              placeholder = placeholder + 1
            }
            node["oneOf"] = Json::array(compiled)
            copy_annotations(entries, node)
            for index = branches.length() - 1; index >= 0; index = index - 1 {
              tasks.push(
                CompileValue(
                  branches[index],
                  "\{path}.oneOf[\{index}]",
                  false,
                  OneOfNode(compiled, index),
                ),
              )
            }
          }
          None =>
            match entries.get("type").bind(as_string) {
              Some("json") => {
                assert_author_keys(
                  entries,
                  path,
                  node_author_keys(author_keys, ["type"]),
                )
                copy_annotations(entries, node)
              }
              Some("object") => {
                assert_author_keys(
                  entries,
                  path,
                  node_author_keys(author_keys, [
                    "type", "properties", "additionalProperties",
                  ]),
                )
                let additional = entries.get("additionalProperties")
                if additional is None {
                  author_error(
                    "\{path}.additionalProperties must be explicitly true or false",
                  )
                }
                let additional = additional.unwrap()
                if !(additional is True || additional is False) {
                  author_error(
                    "\{path}.additionalProperties must be explicitly true or false",
                  )
                }
                node["type"] = Json::string("object")
                copy_annotations(entries, node)
                node["additionalProperties"] = additional
                match entries.get("properties") {
                  Some(properties) =>
                    tasks.push(
                      CompilePropertyMap(
                        properties,
                        "\{path}.properties",
                        ObjectPropertyMap(node),
                      ),
                    )
                  None => ()
                }
              }
              Some("array") => {
                assert_author_keys(
                  entries,
                  path,
                  node_author_keys(author_keys, ["type", "items"]),
                )
                node["type"] = Json::string("array")
                copy_annotations(entries, node)
                match entries.get("items") {
                  Some(items) =>
                    tasks.push(
                      CompileValue(
                        items,
                        "\{path}.items",
                        false,
                        ItemNode(node),
                      ),
                    )
                  None => ()
                }
              }
              Some(scalar) =>
                if scalar_author_types.contains(scalar) {
                  assert_author_keys(
                    entries,
                    path,
                    node_author_keys(author_keys, ["type", "enum", "const"]),
                  )
                  node["type"] = Json::string(scalar)
                  copy_annotations(entries, node)
                  match entries.get("enum") {
                    Some(declared) =>
                      match as_array(declared) {
                        Some(values) =>
                          node["enum"] = Json::array(copy_json_array(values))
                        None =>
                          author_error(
                            "\{path}.enum must be a non-empty array of scalar values",
                          )
                      }
                    None => ()
                  }
                  match entries.get("const") {
                    Some(constant) => node["const"] = constant
                    None => ()
                  }
                } else {
                  author_error(
                    "\{path}.type must be string/number/integer/boolean/null/array/object/json, or use oneOf",
                  )
                }
              _ =>
                author_error(
                  "\{path}.type must be string/number/integer/boolean/null/array/object/json, or use oneOf",
                )
            }
        }
      }
    }
  }
}

///|
/// Compile one implicit property map, collecting per-property requiredness.
/// Source: `schema.ts:417` `compilePropertyMap`.
fn compile_property_map(
  input : Json,
  path : String,
) -> CompiledPropertyMap raise JsonSchemaError {
  let holder : PropertyMapHolder = { value: None, }
  run_schema_compiler(CompilePropertyMap(input, path, RootPropertyMap(holder)))
  match holder.value {
    Some(compiled) => compiled
    None => raise JsonSchemaError(["\{path} did not compile"])
  }
}

///|
/// Compile one author node without applying any consumer root restriction.
/// Source: `schema.ts:425` `compileValueSchema`.
fn compile_value_schema(
  input : Json,
  path : String,
) -> Json raise JsonSchemaError {
  let holder : JsonHolder = { value: None, }
  run_schema_compiler(CompileValue(input, path, false, RootNode(holder)))
  match holder.value {
    Some(compiled) => compiled
    None => raise JsonSchemaError(["\{path} did not compile"])
  }
}

///|
/// Project one definition onto the model-facing schema fields, excluding
/// execution and presentation callbacks. This is the single projection path
/// every consumer shares — the registry's `schemas()`, the system-prompt
/// assembly's `wireSchemas`, and the SDK projection all call it.
/// Source: `schema.ts:641` `projectToolSchema` (added upstream `9d0c97b9d2`;
/// in the rc.3 baseline the registry body lived in `index.ts:1288-1298`).
/// `deferLoading` is preserved on every projection (upstream 0.2.1 spreads
/// `deferLoading === true` into the projected schema).
pub fn project_tool_schema(
  definition : ToolDefinition,
  detach_parameters : Bool,
) -> @llm.ToolSchema {
  let detached = if detach_parameters {
    match @util.snapshot_json_value(definition.parameters) {
      Some(detached) => Some(detached)
      None => None
    }
  } else {
    Some(definition.parameters)
  }
  match detached {
    Some(parameters) =>
      {
        name: definition.name,
        description: definition.description,
        parameters,
        defer_loading: definition.defer_loading,
      }
    None =>
      abort(
        "tool \"" +
        definition.name +
        "\" parameters must be lossless JSON before schema projection",
      )
  }
}

///|
/// Compile one author-facing value schema to the enforced raw JSON Schema
/// subset. The author-only `json` node becomes an annotation-only schema.
/// Source: `schema.ts:438` `valueSchemaSpecToJsonSchema`.
pub fn value_schema_spec_to_json_schema(
  spec : Json,
) -> Json raise JsonSchemaError {
  let schema = compile_value_schema(spec, "schema")
  assert_supported_json_schema(schema)
  schema
}

///|
/// Compile the implicit open parameter object into raw JSON Schema.
/// Source: `schema.ts:449` `parameterSchemaSpecToJsonSchema`.
///
/// The `required` key is present only when at least one property declared
/// `required: true`, and the implicit root declares no
/// `additionalProperties` — that is what keeps it open.
pub fn parameter_schema_spec_to_json_schema(
  spec : Json,
) -> Json raise JsonSchemaError {
  let compiled = compile_property_map(spec, "parameters")
  let schema : Map[String, Json] = Map([])
  schema["type"] = Json::string("object")
  schema["properties"] = Json::object(compiled.properties)
  match compiled.required {
    Some(required) => schema["required"] = json_string_array(required)
    None => ()
  }
  let raw = Json::object(schema)
  assert_supported_json_schema(raw)
  raw
}

///|
/// Validate model-generated arguments against an implicit parameter schema.
/// Source: `schema.ts:478` `validateArgs`. The empty root path is the TS
/// call's `''`, which renders the root as `arguments` and a top-level property
/// as its bare key.
pub fn validate_args(
  spec : Json,
  args : Json,
) -> Array[String] raise JsonSchemaError {
  validate_json_schema_value(
    parameter_schema_spec_to_json_schema(spec),
    args,
    path="",
  )
}

///|
/// Options for `define_tool`. Source: `schema.ts:483` `DefineToolOptions`.
///
/// `execute` raises rather than returning a rejecting promise — the port's
/// synchronous stand-in for the TS async body. The three optional callbacks
/// with a signature a UI reads (`isConcurrencySafe`, `presentCall`,
/// `presentResult`) are all present; `finalizeContent` is the one whose
/// signature needs the execution pipeline's vocabulary, and `schema.mbt`'s file
/// header says why it waits for stage 9.
pub(all) struct DefineToolOptions {
  /// Tool name (must be unique).
  name : String
  /// Human-readable description sent to the model.
  description : String
  /// Per-property parameter schema compiled to an implicit open object root.
  parameters : Json
  /// Canonical output schema plus the pure Native and presentation
  /// projections.
  output : ToolOutputDefinition
  /// Optional positive cooperative timeout budget in milliseconds.
  timeout_ms : Int?
  /// Pure classifier for sibling overlap.
  is_concurrency_safe : ((Json) -> Bool)?
  /// Pure pending-state presenter, validated softly.
  /// Source: `schema.ts:538` `presentCall`.
  present_call : ((Json) -> ToolCallView?)?
  /// Pure completed-state presenter, validated softly.
  /// Source: `schema.ts:544` `presentResult`.
  present_result : ((Json, ToolResult) -> ToolResultView?)?
  /// Requests deferred loading of the tool definition until a developer
  /// message names it; `false` is the TS option's absence. Preserved through
  /// every schema projection (`index.ts:1297`).
  /// Source: `schema.ts:500` `DefineToolOptions.deferLoading` (added upstream
  /// in 0.2.1).
  defer_loading : Bool
  /// Synchronous last-mile content transform, snapshotted when the call starts.
  /// Source: `schema.ts:522` `finalizeContent`.
  finalize_content : ContentFinalizer?
  /// Execution-prepared content installed before result policies, snapshotted
  /// when the call starts.
  /// Source: `schema.ts:516` `DefineToolOptions.projectContent` (added upstream
  /// in 0.2.1).
  project_content : ContentProjector?
  /// Execute the tool after argument validation.
  execute : (Json, ToolRunContext) -> Json raise Error
}

///|
/// Define a first-party tool with strict execution validation.
///
/// Source: `schema.ts:545` `defineTool`. Both author schemas are compiled at
/// definition time, so a malformed spec fails here rather than at first
/// dispatch, and the argument validator is closed over the compiled parameter
/// schema rather than recompiling per call.
pub fn define_tool(options : DefineToolOptions) -> ToolDefinition raise Error {
  match options.timeout_ms {
    Some(timeout) =>
      if timeout <= 0 {
        raise InvalidTimeout(
          "defineTool(\{options.name}): timeoutMs must be a positive finite number",
        )
      }
    None => ()
  }
  let parameters = parameter_schema_spec_to_json_schema(options.parameters)
  let output_schema = value_schema_spec_to_json_schema(options.output.schema)
  let user_execute = options.execute
  let execute = fn(args : Json, exec : ToolRunContext) -> Json raise Error {
    let violations = validate_json_schema_value(parameters, args, path="")
    if violations.length() > 0 {
      raise ToolArgsError(violations)
    }
    user_execute(args, exec)
  }
  let is_concurrency_safe = match options.is_concurrency_safe {
    Some(user) =>
      Some(fn(args : Json) -> Bool {
        if validate_json_schema_value(parameters, args, path="").length() > 0 {
          false
        } else {
          user(args)
        }
      })
    None => None
  }
  {
    name: options.name,
    description: options.description,
    parameters,
    defer_loading: options.defer_loading,
    output: {
      schema: output_schema,
      render: options.output.render,
      presentation_meta: options.output.presentation_meta,
    },
    execute,
    timeout_ms: options.timeout_ms,
    is_concurrency_safe,
    present_call: match options.present_call {
      Some(user) =>
        Some(fn(args : Json) -> ToolCallView? {
          if validate_json_schema_value(parameters, args, path="").length() > 0 {
            None
          } else {
            user(args)
          }
        })
      None => None
    },
    present_result: match options.present_result {
      Some(user) =>
        Some(fn(args : Json, result : ToolResult) -> ToolResultView? {
          if validate_json_schema_value(parameters, args, path="").length() > 0 {
            None
          } else {
            user(args, result)
          }
        })
      None => None
    },
    finalize_content: options.finalize_content,
    project_content: options.project_content,
  }
}
