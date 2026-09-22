// Enforced JSON Schema subset shared by tool outputs, generated PTC mode
// types, subagents, and workflows. The subset accepts any JSON root, an
// annotation-only schema for unconstrained JSON, one scalar `type`, object
// `properties`/`required`/boolean `additionalProperties`, array `items`,
// type-correct scalar `enum`/`const`, and exact-one `oneOf`.
//
// Ported from deepseek-harness `packages/core/tools/src/json-schema.ts` (656
// lines).
//
// Deviations from the TS source, all deliberate:
//
// - The schema a caller hands in is plain `Json`, not a `JsonSchemaNode`. The
//   TS interface describes the *wire* shape, which is untrusted by construction
//   and is precisely what the assertion functions inspect; the port keeps that
//   wire shape as `Json` and validates it in place. The TS `asserts schema is
//   JsonSchemaNode` refinement has no MoonBit counterpart (there are no
//   refinement types), so `assert_supported_json_schema` returns `Unit` and a
//   caller keeps passing the same `Json` on to the validators. `JsonSchemaType`
//   survives as a closed enum for the checks that switch on a validated type.
//   `JsonSchemaScalar` is not ported: every scalar the subset admits is already
//   a case of `Json`.
// - The realm and prototype defences (`json-schema.ts:89-172`:
//   `hasIntrinsicConstructor`, `isIntrinsicObjectPrototype`,
//   `isPlainJsonRecord`, `hasOnlyEnumerableStringKeys`, `isJsonSchemaRecord`,
//   `hasPlainArrayPrototype`, `isPlainJsonArray`) are NOT ported — an explicit
//   stage exclusion. `Json`'s `Object` payload is a `Map[String, Json]` and its
//   `Array` payload an `Array[Json]`: there is no prototype chain to forge, no
//   symbol-keyed or non-enumerable property, no sparse array, and no second
//   realm, so every predicate those helpers exist to compute is structurally
//   true for any object or array a `Json` can hold. What remains of them is the
//   shape test ("is an object" / "is an array"), which the port spells with the
//   `Json` accessors.
// - `safelyIsJsonValue` and the `catches` containment inside `checkValue` are
//   NOT ported. Both exist because a *getter* on a hostile container can throw
//   while the walk reads it, so the TS walker wraps each frame in `try`/`catch`
//   and lets an enclosing frame with a well-formed `type` absorb the failure as
//   a lossless-JSON violation. A `Json` value has no accessors and `is_json_value`
//   cannot throw, so the containment has no reachable input; the port keeps the
//   false branch it guards (`is_json_value(value) ? [] : <violation>`) and drops
//   the `catches` flag, the unwind loop, and the recovery arm.
// - The three deep walkers keep the TS explicit task/frame stacks rather than
//   recursing. (The base-types stage recursed, because the TS walker there is
//   iterative only to survive the JavaScript engine's stack; here the depth the
//   suite pins is 5000 nested unions, and the stacks also keep the visit order —
//   which decides the order of the violation list — visible in one place rather
//   than spread over a call graph.) A MoonBit task stack is a plain `Array`, so
//   the depth bound is heap, not stack.
// - `assertNever` is reached, not dead. The TS `default: assertNever(...)` arms
//   retain compile-time exhaustiveness over a closed union; the port reads the
//   node type out of untrusted JSON, so a forged schema (`{"type":"tuple"}`)
//   really does arrive there. It maps to `@util.assert_never`, which aborts —
//   the same outcome as the TS throw, and the reason the
//   `json-schema.spec.ts:451` case is the port's `panic` case.
// - Absent-versus-`undefined` collapses. TS distinguishes an optional field that
//   is absent from one present with the value `undefined`, and several cases in
//   the suite pin that distinction; `Json` has no `undefined`, so the port's
//   cases are the absent ones. The dropped cases are listed in the delivery
//   note on this stage.
// - `JsonSchemaError extends HarnessError` becomes a `suberror` carrying the
//   violations, with accessors for the message and the `UNSUPPORTED_SCHEMA`
//   code, following `llm/error.mbt`. MoonBit has no subclassing, so
//   `is_harness_error` does not recognise it; match the suberror instead.

///|
/// Single-type keywords accepted by the enforced subset.
/// Source: `json-schema.ts:21` `JsonSchemaType`.
pub(all) enum JsonSchemaType {
  ObjectT
  ArrayT
  StringT
  NumberT
  IntegerT
  BooleanT
  NullT
} derive(Eq, Debug)

///|
/// Thrown when a raw schema falls outside the enforced subset.
///
/// `violations` lists every offending path instead of stopping at the first
/// author error. Source: `json-schema.ts:65` `JsonSchemaError`; the TS class
/// extends `HarnessError` with the `UNSUPPORTED_SCHEMA` code, which the port
/// carries as a constant rather than as a base-class field.
pub(all) suberror JsonSchemaError {
  /// Individual schema violations in walk order.
  JsonSchemaError(Array[String])
}

///|
/// Build one schema rejection. Source: `json-schema.ts:69` `constructor`.
pub fn json_schema_error(violations : Array[String]) -> JsonSchemaError {
  JsonSchemaError(violations)
}

///|
/// The individual violations of one schema rejection, in walk order.
/// Source: `json-schema.ts:67` `violations`.
pub fn JsonSchemaError::violations(self : JsonSchemaError) -> Array[String] {
  match self {
    JsonSchemaError(violations) => violations
  }
}

///|
/// The rendered message of one schema rejection.
/// Source: `json-schema.ts:70` — `unsupported JSON schema: <joined violations>`.
pub fn JsonSchemaError::message(self : JsonSchemaError) -> String {
  "unsupported JSON schema: \{self.violations().join("; ")}"
}

///|
/// Stable machine-routable code of one schema rejection.
/// Source: `json-schema.ts:70` `UNSUPPORTED_SCHEMA`.
pub fn JsonSchemaError::code(_self : JsonSchemaError) -> String {
  "UNSUPPORTED_SCHEMA"
}

///|
/// Source: `json-schema.ts:76` `CONSTRAINT_KEYWORDS`.
let constraint_keywords : Array[String] = [
  "type", "oneOf", "properties", "required", "additionalProperties", "items", "enum",
  "const",
]

///|
/// Source: `json-schema.ts:86` `ANNOTATION_KEYWORDS`.
let annotation_keywords : Array[String] = [
  "description", "title", "default", "examples",
]

///|
/// Keywords that are invalid beside `oneOf`, in the order the TS set lists
/// them. Source: `json-schema.ts:200` `ONE_OF_SIBLING_KEYWORDS`.
let one_of_sibling_keywords : Array[String] = [
  "properties", "required", "additionalProperties", "items", "enum", "const",
]

///|
/// The single scalar types `enum` and `const` are admitted on.
/// Source: `json-schema.ts:315-316` `allowedFor.enum` / `allowedFor.const`.
let scalar_keyword_types : Array[JsonSchemaType] = [
  StringT,
  NumberT,
  IntegerT,
  BooleanT,
  NullT,
]

///|
/// The keyword-to-admitted-types table, in the order the TS object literal
/// lists it — which decides the order of the violations it produces.
/// Source: `json-schema.ts:310-317` `allowedFor`.
let keyword_owners : Array[(String, Array[JsonSchemaType])] = [
  ("properties", [ObjectT]),
  ("required", [ObjectT]),
  ("additionalProperties", [ObjectT]),
  ("items", [ArrayT]),
  ("enum", scalar_keyword_types),
  ("const", scalar_keyword_types),
]

///|
/// The wire name of one admitted schema type.
/// Source: `json-schema.ts:21` `JsonSchemaType` member values.
pub fn json_schema_type_name(schema_type : JsonSchemaType) -> String {
  match schema_type {
    ObjectT => "object"
    ArrayT => "array"
    StringT => "string"
    NumberT => "number"
    IntegerT => "integer"
    BooleanT => "boolean"
    NullT => "null"
  }
}

///|
/// The admitted type list as it appears in the rejection text.
/// Source: `json-schema.ts:306` — `SCHEMA_TYPES.join('/')`.
let schema_types_joined : String = "object/array/string/number/integer/boolean/null"

///|
/// Parse one wire `type` value into the closed type.
///
/// Source: `json-schema.ts:303` — the TS test is
/// `typeof type !== 'string' || !SCHEMA_TYPES.includes(type)`. `None` here
/// covers both halves: a non-string and a string outside the table.
fn json_schema_type_of(value : Json) -> JsonSchemaType? {
  match as_string(value) {
    Some("object") => Some(ObjectT)
    Some("array") => Some(ArrayT)
    Some("string") => Some(StringT)
    Some("number") => Some(NumberT)
    Some("integer") => Some(IntegerT)
    Some("boolean") => Some(BooleanT)
    Some("null") => Some(NullT)
    _ => None
  }
}

///|
/// Whether a number survives a JSON round trip.
///
/// Source: `json-schema.ts:176` `isJsonNumber` —
/// `Number.isFinite(value) && !Object.is(value, -0)`. `NaN` and both
/// infinities stringify to `NaN` / `Infinity` / `-Infinity`, which are not
/// JSON, and negative zero stringifies to `0`, which parses back without the
/// sign. Same test as `util/values.mbt`'s private `lossless_number`.
fn is_lossless_number(value : Double) -> Bool {
  if value.is_nan() || value.is_inf() {
    return false
  }
  // `-0.0 == 0.0` holds in IEEE 754, so the sign is read back from the
  // reciprocal: `1.0 / -0.0` is negative infinity.
  !(value == 0.0 && 1.0 / value < 0.0)
}

///|
/// Whether one JSON value is a lossless JSON number.
/// Source: `json-schema.ts:175` `isJsonNumber`.
fn is_json_number(value : Json) -> Bool {
  match as_number(value) {
    Some(number) => is_lossless_number(number)
    None => false
  }
}

///|
/// Whether a scalar is valid for one declared schema type.
/// Source: `json-schema.ts:180` `scalarMatches`.
fn scalar_matches(schema_type : JsonSchemaType, value : Json) -> Bool {
  match schema_type {
    StringT => value is String(_)
    NumberT => is_json_number(value)
    IntegerT =>
      match as_number(value) {
        // `Number.isInteger`: the value has no fractional part. `% 1.0` is
        // exact for every finite double, including the large ones for which a
        // `to_int` round trip would overflow.
        Some(number) => is_lossless_number(number) && number % 1.0 == 0.0
        None => false
      }
    BooleanT => value is True || value is False
    NullT => value is Null
    ObjectT | ArrayT => false
  }
}

///|
/// The object payload of one JSON value, when it is an object.
///
/// `moonbitlang/core/json`'s `as_object` and its siblings are deprecated
/// in favour of pattern matching; these four keep the call sites reading the
/// way the TS source's `Object.hasOwn` / `typeof` tests do.
fn as_object(value : Json) -> Map[String, Json]? {
  match value {
    Object(entries) => Some(entries)
    _ => None
  }
}

///|
/// The array payload of one JSON value, when it is an array.
fn as_array(value : Json) -> Array[Json]? {
  match value {
    Array(items) => Some(items)
    _ => None
  }
}

///|
/// The string payload of one JSON value, when it is a string.
fn as_string(value : Json) -> String? {
  match value {
    String(text) => Some(text)
    _ => None
  }
}

///|
/// The numeric payload of one JSON value, when it is a number.
fn as_number(value : Json) -> Double? {
  match value {
    Number(number, ..) => Some(number)
    _ => None
  }
}

///|
/// Whether two `Json` values are the same container, not merely equal ones.
///
/// Mirrors `util/values.mbt`'s private helper: `physical_equal` on the boxed
/// `Json` compares the enum representation, which is a fresh value per call,
/// while the payload is what aliases.
fn same_container(left : Json, right : Json) -> Bool {
  match (left, right) {
    (Array(left_items), Array(right_items)) =>
      physical_equal(left_items, right_items)
    (Object(left_entries), Object(right_entries)) =>
      physical_equal(left_entries, right_entries)
    _ => false
  }
}

///|
/// Whether a container is already open on the current walk path, which makes
/// it circular. Source: `json-schema.ts:250` `seen.has(node)`.
fn on_walk_path(seen : Array[Json], node : Json) -> Bool {
  for candidate in seen {
    if same_container(candidate, node) {
      return true
    }
  }
  false
}

///|
/// Close one container on the walk path. Source: `json-schema.ts:231`
/// `seen.delete(task.node)`.
fn close_walk_path(seen : Array[Json], node : Json) -> Unit {
  let mut index = 0
  while index < seen.length() {
    if same_container(seen[index], node) {
      let _ = seen.remove(index)
      return
    }
    index = index + 1
  }
}

///|
/// Deferred work for the stack-safe raw-schema walk.
/// Source: `json-schema.ts:193` `SchemaWalkTask`.
priv enum SchemaWalkTask {
  /// Visit one node at one path.
  Enter(Json, String)
  /// Close one container on the walk path, so sibling reuse stays legal.
  Leave(Json)
  /// Reject `oneOf`-sibling keywords after its branches have been visited.
  OneOfTail(Json, String)
  /// Validate object-only fields after its property schemas have been visited.
  ObjectTail(Json, String, Json?)
}

///|
/// Validate object-only fields after its property schemas have been visited.
/// Source: `json-schema.ts:203` `checkObjectSchemaTail`.
fn check_object_schema_tail(
  node : Json,
  path : String,
  properties : Json?,
  violations : Array[String],
) -> Unit {
  let entries = as_object(node).unwrap()
  match entries.get("required") {
    None => ()
    Some(required) =>
      match as_array(required) {
        None => violations.push("\{path}.required must be an array of strings")
        Some(names) => {
          let all_strings = names.all(fn(entry) { entry is String(_) })
          if !all_strings {
            violations.push("\{path}.required must be an array of strings")
          } else {
            // `isJsonSchemaRecord(properties) ? properties : {}` — a
            // malformed `properties` was already reported by the caller, so
            // the required-name check falls back to "declares nothing".
            let declared : Map[String, Json] = match properties {
              Some(property_map) =>
                match as_object(property_map) {
                  Some(declared_entries) => declared_entries
                  None => Map([])
                }
              None => Map([])
            }
            for name in names {
              match as_string(name) {
                Some(key) =>
                  if !declared.contains(key) {
                    violations.push(
                      "\{path}.required names \"\{key}\" which is not in properties",
                    )
                  }
                None => ()
              }
            }
          }
        }
      }
  }
  match entries.get("additionalProperties") {
    None => ()
    Some(additional) =>
      if !(additional is True || additional is False) {
        violations.push("\{path}.additionalProperties must be a boolean")
      }
  }
}

///|
/// Collect every violation for one raw schema tree without using the MoonBit
/// call stack. Source: `json-schema.ts:227` `checkSchemaNode`.
fn check_schema_node(
  root : Json,
  root_path : String,
  violations : Array[String],
  seen : Array[Json],
) -> Unit {
  let tasks : Array[SchemaWalkTask] = [Enter(root, root_path)]
  while tasks.length() > 0 {
    let task = tasks.pop().unwrap()
    match task {
      Leave(node) => close_walk_path(seen, node)
      OneOfTail(node, path) => {
        let entries = as_object(node).unwrap()
        for key in one_of_sibling_keywords {
          if entries.contains(key) {
            violations.push("\{path}.\{key} is not supported beside oneOf")
          }
        }
      }
      ObjectTail(node, path, properties) =>
        check_object_schema_tail(node, path, properties, violations)
      Enter(node, path) => {
        let entries = match as_object(node) {
          Some(entries) => entries
          None => {
            violations.push("\{path} must be a schema object")
            continue
          }
        }
        if on_walk_path(seen, node) {
          violations.push("\{path} is circular")
          continue
        }
        seen.push(node)
        // Scheduled before this node's children, so it runs after them.
        tasks.push(Leave(node))

        let keys : Array[String] = []
        entries.each(fn(key, _) { keys.push(key) })
        for key in keys {
          if constraint_keywords.contains(key) {
            continue
          }
          if annotation_keywords.contains(key) {
            match entries.get(key) {
              Some(value) =>
                if !@util.is_json_value(value) {
                  violations.push(
                    "\{path}.\{key} annotation must be lossless JSON data",
                  )
                }
              None => ()
            }
            continue
          }
          violations.push(
            "\{path}.\{key} is not a supported keyword (subset: type/oneOf/properties/required/additionalProperties/items/enum/const + annotations)",
          )
        }
        match entries.get("description") {
          Some(value) =>
            if !(value is String(_)) {
              violations.push("\{path}.description must be a string")
            }
          None => ()
        }
        match entries.get("title") {
          Some(value) =>
            if !(value is String(_)) {
              violations.push("\{path}.title must be a string")
            }
          None => ()
        }

        let has_type = entries.contains("type")
        let has_one_of = entries.contains("oneOf")
        if has_type && has_one_of {
          violations.push("\{path} cannot declare both type and oneOf")
          continue
        }
        if !has_type && !has_one_of {
          for key in one_of_sibling_keywords {
            if entries.contains(key) {
              violations.push("\{path}.\{key} requires type or oneOf")
            }
          }
          continue
        }
        if has_one_of {
          tasks.push(OneOfTail(node, path))
          match as_array(entries.get("oneOf").unwrap()) {
            None =>
              violations.push(
                "\{path}.oneOf must be an array of at least two schemas",
              )
            Some(branches) =>
              if branches.length() < 2 {
                violations.push(
                  "\{path}.oneOf must be an array of at least two schemas",
                )
              } else {
                for index = branches.length() - 1; index >= 0; index = index - 1 {
                  tasks.push(Enter(branches[index], "\{path}.oneOf[\{index}]"))
                }
              }
          }
          continue
        }

        let raw_type = entries.get("type").unwrap()
        let schema_type = match json_schema_type_of(raw_type) {
          Some(schema_type) => schema_type
          None => {
            if raw_type is Array(_) {
              violations.push(
                "\{path}.type must be a single type string (type arrays are not supported)",
              )
            } else {
              violations.push(
                "\{path}.type must be one of \{schema_types_joined}",
              )
            }
            continue
          }
        }
        for entry in keyword_owners {
          let (key, admitted) = entry
          if entries.contains(key) && !admitted.contains(schema_type) {
            violations.push(
              "\{path}.\{key} is not supported on type \"\{json_schema_type_name(schema_type)}\"",
            )
          }
        }

        match schema_type {
          ObjectT => {
            let properties = entries.get("properties")
            tasks.push(ObjectTail(node, path, properties))
            match properties {
              None => ()
              Some(property_map) =>
                match as_object(property_map) {
                  None =>
                    violations.push(
                      "\{path}.properties must be an object of schemas",
                    )
                  Some(declared) => {
                    let property_keys : Array[String] = []
                    declared.each(fn(key, _) { property_keys.push(key) })
                    for index = property_keys.length() - 1
                        index >= 0
                        index = index - 1 {
                      let key = property_keys[index]
                      tasks.push(
                        Enter(declared[key], "\{path}.properties.\{key}"),
                      )
                    }
                  }
                }
            }
          }
          ArrayT =>
            match entries.get("items") {
              Some(items) => tasks.push(Enter(items, "\{path}.items"))
              None => ()
            }
          StringT | NumberT | IntegerT | BooleanT | NullT => {
            let allowed = match entries.get("enum") {
              Some(declared) => as_array(declared)
              None => None
            }
            let enum_valid = match allowed {
              Some(values) =>
                values.length() > 0 &&
                values.all(fn(entry) { scalar_matches(schema_type, entry) })
              None => false
            }
            if entries.contains("enum") && !enum_valid {
              violations.push(
                "\{path}.enum must be a non-empty array of \{json_schema_type_name(schema_type)} values",
              )
            }
            match entries.get("const") {
              None => ()
              Some(declared_const) =>
                if !scalar_matches(schema_type, declared_const) {
                  violations.push(
                    "\{path}.const must be a \{json_schema_type_name(schema_type)} value",
                  )
                } else {
                  match allowed {
                    Some(values) =>
                      if !values.contains(declared_const) {
                        violations.push(
                          "\{path}.const must be one of \{path}.enum when both are declared",
                        )
                      }
                    None => ()
                  }
                }
            }
          }
        }
      }
    }
  }
}

///|
/// Assert that an arbitrary raw schema uses only the enforced subset.
///
/// Annotation-only schemas are accepted as the standard unconstrained-JSON
/// form; callers that require an object root use
/// `assert_object_json_schema`. Source: `json-schema.ts:385`
/// `assertSupportedJsonSchema`.
pub fn assert_supported_json_schema(
  schema : Json,
) -> Unit raise JsonSchemaError {
  let violations : Array[String] = []
  check_schema_node(schema, "schema", violations, [])
  if violations.length() > 0 {
    raise JsonSchemaError(violations)
  }
}

///|
/// Assert the enforced subset plus the object-root constraint retained by
/// subagent and workflow structured outputs. Source: `json-schema.ts:397`
/// `assertObjectJsonSchema`.
pub fn assert_object_json_schema(schema : Json) -> Unit raise JsonSchemaError {
  let violations : Array[String] = []
  check_schema_node(schema, "schema", violations, [])
  if violations.length() == 0 {
    let is_object_root = match as_object(schema) {
      Some(entries) =>
        match entries.get("type") {
          Some(raw_type) =>
            match as_string(raw_type) {
              Some("object") => true
              _ => false
            }
          None => false
        }
      None => false
    }
    if !is_object_root {
      violations.push(
        "schema.type must be \"object\" (structured output is object-rooted)",
      )
    }
  }
  if violations.length() > 0 {
    raise JsonSchemaError(violations)
  }
}

///|
/// Root-aware diagnostic path for the parameter validator's empty sentinel.
/// Source: `json-schema.ts:417` `diagnosticPath`.
fn diagnostic_path(path : String) -> String {
  if path == "" {
    "arguments"
  } else {
    path
  }
}

///|
/// Append one object property without a leading dot at an implicit root.
/// Source: `json-schema.ts:422` `propertyPath`.
fn property_path(path : String, key : String) -> String {
  if path == "" {
    key
  } else {
    "\{path}.\{key}"
  }
}

///|
/// The generic exception-containment diagnostic owned by one valid schema
/// node. Source: `json-schema.ts:449` `losslessValueViolation`.
fn lossless_value_violation(path : String) -> Array[String] {
  ["\"\{diagnostic_path(path)}\" must be a lossless JSON value"]
}

///|
/// One child evaluation deferred by a container or exact-one union frame.
/// Source: `json-schema.ts:427` `ValueChild`.
priv struct ValueChild {
  node : Json
  value : Json
  path : String
}

///|
/// Which container a frame is aggregating children for.
/// Source: `json-schema.ts:440` `kind`.
priv enum FrameKind {
  OneOfKind
  ObjectKind
  ArrayKind
}

///|
/// One walk position. Source: `json-schema.ts:439` `phase`.
priv enum FramePhase {
  StartPhase
  ChildrenPhase
}

///|
/// Explicit call frame for stack-safe schema-value validation.
/// Source: `json-schema.ts:434` `ValueFrame`. The `catches` field is absent
/// for the reason given in this file's header.
priv struct ValueFrame {
  node : Json
  value : Json
  path : String
  mut phase : FramePhase
  mut kind : FrameKind?
  mut children : Array[ValueChild]
  mut child_index : Int
  mut violations : Array[String]
  mut tail_violations : Array[String]
  mut matches : Int
}

///|
/// Initialize one validation frame with empty aggregation state.
/// Source: `json-schema.ts:459` `valueFrame`.
fn new_value_frame(node : Json, value : Json, path : String) -> ValueFrame {
  {
    node,
    value,
    path,
    phase: StartPhase,
    kind: None,
    children: [],
    child_index: 0,
    violations: [],
    tail_violations: [],
    matches: 0,
  }
}

///|
/// Holds the result of the root frame, which has no parent to receive it.
/// Source: `json-schema.ts:489` — the closed-over `rootResult`.
priv struct ValueResultHolder {
  mut value : Array[String]?
}

///|
/// Hand one finished frame's result to its parent. Source: `json-schema.ts:491`
/// `receive`.
fn receive_value_result(
  frames : Array[ValueFrame],
  result : Array[String],
  holder : ValueResultHolder,
) -> Unit {
  if frames.length() == 0 {
    holder.value = Some(result)
    return
  }
  let parent = frames[frames.length() - 1]
  match parent.kind {
    Some(OneOfKind) =>
      // A branch that reported nothing is a match; a branch that reported
      // something is not, and its diagnostics are dropped.
      if result.length() == 0 {
        parent.matches = parent.matches + 1
      }
    _ =>
      for violation in result {
        parent.violations.push(violation)
      }
  }
}

///|
/// Pop one finished frame and deliver its result. Source: `json-schema.ts:503`
/// `finish`.
fn finish_value_frame(
  frames : Array[ValueFrame],
  result : Array[String],
  holder : ValueResultHolder,
) -> Unit {
  let _ = frames.pop()
  receive_value_result(frames, result, holder)
}

///|
/// Validate one scalar node after its primitive type check.
/// Source: `json-schema.ts:475` `checkScalarValue`.
fn check_scalar_value(
  node : Json,
  value : Json,
  path : String,
) -> Array[String] {
  let entries = as_object(node).unwrap()
  let allowed = match entries.get("enum") {
    Some(declared) => as_array(declared)
    None => None
  }
  match allowed {
    Some(values) =>
      if !values.contains(value) {
        return [
          "\"\{diagnostic_path(path)}\" must be one of \{Json::array(values).stringify()}",
        ]
      }
    None => ()
  }
  match entries.get("const") {
    Some(constant) =>
      if value != constant {
        return ["\"\{diagnostic_path(path)}\" must be \{constant.stringify()}"]
      }
    None => ()
  }
  []
}

///|
/// Validate one trusted schema/value pair with explicit frames rather than
/// recursive calls. Source: `json-schema.ts:487` `checkValue`.
fn check_value(schema : Json, value : Json, path : String) -> Array[String] {
  let frames : Array[ValueFrame] = [new_value_frame(schema, value, path)]
  let holder : ValueResultHolder = { value: None, }
  while frames.length() > 0 {
    let frame = frames[frames.length() - 1]
    match frame.phase {
      ChildrenPhase =>
        if frame.child_index < frame.children.length() {
          let child = frame.children[frame.child_index]
          frame.child_index = frame.child_index + 1
          frames.push(new_value_frame(child.node, child.value, child.path))
        } else {
          match frame.kind {
            Some(OneOfKind) => {
              let result = if frame.matches == 1 {
                []
              } else {
                [
                  "\"\{diagnostic_path(frame.path)}\" must match exactly one oneOf branch (matched \{frame.matches})",
                ]
              }
              finish_value_frame(frames, result, holder)
            }
            Some(ObjectKind) => {
              for violation in frame.tail_violations {
                frame.violations.push(violation)
              }
              if frame.violations.length() > 0 {
                finish_value_frame(frames, frame.violations, holder)
              } else if @util.is_json_value(frame.value) {
                finish_value_frame(frames, [], holder)
              } else {
                finish_value_frame(
                  frames,
                  [
                    "\"\{diagnostic_path(frame.path)}\" must be a lossless JSON object",
                  ],
                  holder,
                )
              }
            }
            _ => {
              for violation in frame.tail_violations {
                frame.violations.push(violation)
              }
              if frame.violations.length() > 0 {
                finish_value_frame(frames, frame.violations, holder)
              } else if @util.is_json_value(frame.value) {
                finish_value_frame(frames, [], holder)
              } else {
                finish_value_frame(
                  frames,
                  [
                    "\"\{diagnostic_path(frame.path)}\" must be a dense lossless JSON array",
                  ],
                  holder,
                )
              }
            }
          }
        }
      StartPhase => {
        let entries = match as_object(frame.node) {
          // A non-object node has no `type` and no `oneOf`, so it behaves as
          // the unconstrained form — which only the TS `Object.hasOwn` paths
          // can reach on an unasserted schema.
          Some(entries) => entries
          None => Map([])
        }
        match entries.get("oneOf") {
          Some(branches) => {
            let children : Array[ValueChild] = []
            match as_array(branches) {
              Some(items) =>
                for branch in items {
                  children.push({
                    node: branch,
                    value: frame.value,
                    path: frame.path,
                  })
                }
              None => ()
            }
            frame.kind = Some(OneOfKind)
            frame.children = children
            frame.child_index = 0
            frame.matches = 0
            frame.phase = ChildrenPhase
          }
          None =>
            match entries.get("type") {
              None =>
                finish_value_frame(
                  frames,
                  if @util.is_json_value(frame.value) {
                    []
                  } else {
                    lossless_value_violation(frame.path)
                  },
                  holder,
                )
              Some(raw_type) =>
                match json_schema_type_of(raw_type) {
                  None => {
                    // A forged schema: the caller skipped the assertion. The
                    // TS `default: assertNever(nodeType)` throws here.
                    @util.assert_never(raw_type, context="JsonSchemaType")
                    finish_value_frame(frames, [], holder)
                  }
                  Some(schema_type) =>
                    match schema_type {
                      ObjectT =>
                        match as_object(frame.value) {
                          None =>
                            finish_value_frame(
                              frames,
                              [
                                "\"\{diagnostic_path(frame.path)}\" must be an object",
                              ],
                              holder,
                            )
                          Some(value_entries) => {
                            let properties : Map[String, Json] = match
                              entries.get("properties") {
                              Some(declared) =>
                                match as_object(declared) {
                                  Some(declared_entries) => declared_entries
                                  None => Map([])
                                }
                              None => Map([])
                            }
                            let violations : Array[String] = []
                            match entries.get("required") {
                              Some(required) =>
                                match as_array(required) {
                                  Some(names) =>
                                    for name in names {
                                      match as_string(name) {
                                        Some(key) =>
                                          if !value_entries.contains(key) {
                                            violations.push(
                                              "missing required property \"\{property_path(frame.path, key)}\"",
                                            )
                                          }
                                        None => ()
                                      }
                                    }
                                  None => ()
                                }
                              None => ()
                            }
                            let children : Array[ValueChild] = []
                            properties.each(fn(key, child) {
                              match value_entries.get(key) {
                                Some(child_value) =>
                                  children.push({
                                    node: child,
                                    value: child_value,
                                    path: property_path(frame.path, key),
                                  })
                                None => ()
                              }
                            })
                            let tail_violations : Array[String] = []
                            match entries.get("additionalProperties") {
                              Some(False) =>
                                value_entries.each(fn(key, _) {
                                  if !properties.contains(key) {
                                    tail_violations.push(
                                      "\"\{property_path(frame.path, key)}\" is not a declared property (additionalProperties: false)",
                                    )
                                  }
                                })
                              _ => ()
                            }
                            frame.kind = Some(ObjectKind)
                            frame.children = children
                            frame.child_index = 0
                            frame.violations = violations
                            frame.tail_violations = tail_violations
                            frame.phase = ChildrenPhase
                          }
                        }
                      ArrayT =>
                        match as_array(frame.value) {
                          None =>
                            finish_value_frame(
                              frames,
                              [
                                "\"\{diagnostic_path(frame.path)}\" must be an array",
                              ],
                              holder,
                            )
                          Some(items) => {
                            let children : Array[ValueChild] = []
                            match entries.get("items") {
                              Some(item_schema) => {
                                let mut index = 0
                                for entry in items {
                                  children.push({
                                    node: item_schema,
                                    value: entry,
                                    path: "\{frame.path}[\{index}]",
                                  })
                                  index = index + 1
                                }
                              }
                              None => ()
                            }
                            frame.kind = Some(ArrayKind)
                            frame.children = children
                            frame.child_index = 0
                            frame.violations = []
                            frame.phase = ChildrenPhase
                          }
                        }
                      StringT =>
                        finish_value_frame(
                          frames,
                          if frame.value is String(_) {
                            check_scalar_value(
                              frame.node,
                              frame.value,
                              frame.path,
                            )
                          } else {
                            [
                              "\"\{diagnostic_path(frame.path)}\" must be a string",
                            ]
                          },
                          holder,
                        )
                      NumberT =>
                        finish_value_frame(
                          frames,
                          match as_number(frame.value) {
                            None =>
                              [
                                "\"\{diagnostic_path(frame.path)}\" must be a number",
                              ]
                            Some(number) =>
                              if is_lossless_number(number) {
                                check_scalar_value(
                                  frame.node,
                                  frame.value,
                                  frame.path,
                                )
                              } else {
                                [
                                  "\"\{diagnostic_path(frame.path)}\" must be a finite JSON number",
                                ]
                              }
                          },
                          holder,
                        )
                      IntegerT =>
                        finish_value_frame(
                          frames,
                          match as_number(frame.value) {
                            // The TS test is `!isJsonNumber(v) || !Number.isInteger(v)`,
                            // so a non-number, a lossy number, and a fraction all
                            // report the same diagnostic.
                            Some(number) =>
                              if is_lossless_number(number) &&
                                number % 1.0 == 0.0 {
                                check_scalar_value(
                                  frame.node,
                                  frame.value,
                                  frame.path,
                                )
                              } else {
                                [
                                  "\"\{diagnostic_path(frame.path)}\" must be an integer",
                                ]
                              }
                            None =>
                              [
                                "\"\{diagnostic_path(frame.path)}\" must be an integer",
                              ]
                          },
                          holder,
                        )
                      BooleanT =>
                        finish_value_frame(
                          frames,
                          if frame.value is True || frame.value is False {
                            check_scalar_value(
                              frame.node,
                              frame.value,
                              frame.path,
                            )
                          } else {
                            [
                              "\"\{diagnostic_path(frame.path)}\" must be a boolean",
                            ]
                          },
                          holder,
                        )
                      NullT =>
                        finish_value_frame(
                          frames,
                          if frame.value is Null {
                            check_scalar_value(
                              frame.node,
                              frame.value,
                              frame.path,
                            )
                          } else {
                            ["\"\{diagnostic_path(frame.path)}\" must be null"]
                          },
                          holder,
                        )
                    }
                }
            }
        }
      }
    }
  }
  match holder.value {
    Some(result) => result
    None => lossless_value_violation(path)
  }
}

///|
/// Validate a candidate value against an asserted raw schema.
///
/// The function is total for arbitrary *values* and returns path-qualified
/// violations. A *schema* outside the subset is the caller's contract
/// violation: `assert_supported_json_schema` is the boundary that rejects it,
/// and a forged node type reaching here aborts.
/// Source: `json-schema.ts:654` `validateJsonSchemaValue`.
pub fn validate_json_schema_value(
  schema : Json,
  value : Json,
  path? : String = "value",
) -> Array[String] {
  check_value(schema, value, path)
}
