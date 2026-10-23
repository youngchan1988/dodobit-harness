// Blackbox tests for the author-facing schema DSL: compilation to the enforced
// raw subset, the form rejections, and the `defineTool` helper.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/tools/tests/schema.spec.ts`,
// `tests/properties.spec.ts`, or the schema describes of `tests/tools.spec.ts`,
// named with the line it comes from.
//
// Not carried over:
//
// - The type-level cases: `schema.spec.ts:142` (`InferValue` literals),
//   `:165` (bounded inference depth), `:181` (`InferArgs` key optionality) and
//   `:189` (invalid author forms as compile-time errors). `InferValue` /
//   `InferArgs` are the stage's declared exclusion, and the other two assert
//   on `expectTypeOf` only.
// - `properties.spec.ts` is a `fast-check` suite. The port has no
//   property-testing framework, so each property becomes a hand-written case
//   table below, chosen to exercise the same relation rather than to sample it.
// - The author forms only JavaScript can produce: symbol keys,
//   non-enumerable properties, sparse arrays, an array with extra own
//   properties, and `undefined`-valued fields. A `Json` value cannot carry any
//   of them.

///|
/// The compiled form of one value spec, as the suite compares it.
fn compiled(spec : Json) -> Json raise @tools.JsonSchemaError {
  @tools.value_schema_spec_to_json_schema(spec)
}

///|
/// The compiled form of one parameter spec.
fn compiled_parameters(spec : Json) -> Json raise @tools.JsonSchemaError {
  @tools.parameter_schema_spec_to_json_schema(spec)
}

///|
test "compiles every value root and the author-only json node (schema.spec.ts:14)" {
  assert_eq(
    compiled(
      jobj({
        "type": jstr("string"),
        "enum": strings(["a", "b"]),
        "const": jstr("a"),
      }),
    ),
    jobj({
      "type": jstr("string"),
      "enum": strings(["a", "b"]),
      "const": jstr("a"),
    }),
  )
  assert_eq(
    compiled(jobj({ "type": jstr("number") })),
    jobj({ "type": jstr("number") }),
  )
  assert_eq(
    compiled(jobj({ "type": jstr("integer") })),
    jobj({ "type": jstr("integer") }),
  )
  assert_eq(
    compiled(jobj({ "type": jstr("boolean") })),
    jobj({ "type": jstr("boolean") }),
  )
  assert_eq(
    compiled(jobj({ "type": jstr("null") })),
    jobj({ "type": jstr("null") }),
  )
  // The author-only `json` node becomes an annotation-only schema.
  assert_eq(
    compiled(
      jobj({ "type": jstr("array"), "items": jobj({ "type": jstr("json") }) }),
    ),
    jobj({ "type": jstr("array"), "items": jobj({}) }),
  )
  assert_eq(
    compiled(
      jobj({
        "type": jstr("object"),
        "additionalProperties": Json::boolean(false),
        "properties": jobj({}),
      }),
    ),
    jobj({
      "type": jstr("object"),
      "additionalProperties": Json::boolean(false),
      "properties": jobj({}),
    }),
  )
  assert_eq(
    compiled(
      jobj({
        "type": jstr("json"),
        "description": jstr("anything"),
        "title": jstr("Any JSON"),
        "default": Json::null(),
        "examples": jarr([jobj({ "nested": Json::boolean(true) })]),
      }),
    ),
    jobj({
      "description": jstr("anything"),
      "title": jstr("Any JSON"),
      "default": Json::null(),
      "examples": jarr([jobj({ "nested": Json::boolean(true) })]),
    }),
  )
  assert_eq(
    compiled(
      jobj({
        "oneOf": jarr([
          jobj({ "type": jstr("string") }),
          jobj({ "type": jstr("null") }),
        ]),
      }),
    ),
    jobj({
      "oneOf": jarr([
        jobj({ "type": jstr("string") }),
        jobj({ "type": jstr("null") }),
      ]),
    }),
  )
}

///|
test "keeps the implicit parameter root open while preserving explicit object openness (schema.spec.ts:36)" {
  assert_eq(
    compiled_parameters(
      jobj({
        "closed": jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(false),
          "required": Json::boolean(true),
          "properties": jobj({
            "id": jobj({
              "type": jstr("integer"),
              "required": Json::boolean(true),
            }),
          }),
        }),
        "open": jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(true),
        }),
      }),
    ),
    jobj({
      "type": jstr("object"),
      "properties": jobj({
        "closed": jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(false),
          "properties": jobj({ "id": jobj({ "type": jstr("integer") }) }),
          "required": strings(["id"]),
        }),
        "open": jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(true),
        }),
      }),
      "required": strings(["closed"]),
    }),
  )
}

///|
test "rejects runtime-forged author forms rather than compiling them lossily (schema.spec.ts:60)" {
  // Every form the TS case loops over, minus the four `Json` cannot carry.
  for
    spec in [
      jobj({ "type": jstr("object") }),
      jobj({ "oneOf": jarr([jobj({ "type": jstr("string") })]) }),
      jobj({ "type": jstr("number"), "enum": strings(["1"]) }),
      jobj({
        "type": jstr("string"),
        "enum": strings(["a"]),
        "const": jstr("b"),
      }),
      jobj({ "type": jstr("integer"), "const": jnum(1.5) }),
      jobj({
        "type": jstr("array"),
        "items": jobj({
          "type": jstr("string"),
          "required": Json::boolean(true),
        }),
      }),
      jobj({ "type": jstr("array"), "items": jnum(42.0) }),
      jobj({ "type": jstr("string"), "extra": Json::boolean(true) }),
      jobj({
        "type": jstr("string"),
        "oneOf": jarr([
          jobj({ "type": jstr("string") }),
          jobj({ "type": jstr("null") }),
        ]),
      }),
      jobj({ "oneOf": jstr("not-an-array") }),
      jobj({ "type": jstr("string"), "enum": jstr("a") }),
      jobj({}),
      Json::null(),
    ] {
    assert_eq(schema_rejection(spec) != "accepted", true)
  }
  assert_eq(
    schema_rejection(Json::null()),
    "unsupported JSON schema: schema must be a value schema object",
  )
  assert_eq(
    schema_rejection(
      jobj({ "type": jstr("string"), "extra": Json::boolean(true) }),
    ),
    "unsupported JSON schema: schema.extra is not supported by the value schema DSL",
  )
  assert_eq(
    parameters_rejection(
      jobj({
        "value": jobj({
          "type": jstr("string"),
          "required": Json::boolean(false),
        }),
      }),
    ),
    "unsupported JSON schema: parameters.value.required must be true when present",
  )
  assert_eq(
    parameters_rejection(Json::null()),
    "unsupported JSON schema: parameters must be an object of value schemas",
  )
  assert_eq(
    parameters_rejection(jobj({ "bad": jnum(42.0) })),
    "unsupported JSON schema: parameters.bad must be a value schema object",
  )
}

///|
test "rejects cyclic author schemas (schema.spec.ts:104)" {
  let cyclic : Map[String, Json] = Map([])
  let spec = jobj(cyclic)
  cyclic["type"] = jstr("array")
  cyclic["items"] = spec
  assert_eq(
    schema_rejection(spec),
    "unsupported JSON schema: schema.items is circular",
  )

  let properties : Map[String, Json] = Map([])
  let self_spec : Map[String, Json] = Map([])
  self_spec["type"] = jstr("object")
  self_spec["additionalProperties"] = Json::boolean(true)
  self_spec["properties"] = jobj(properties)
  properties["self"] = jobj(self_spec)
  assert_eq(
    parameters_rejection(jobj(properties)),
    "unsupported JSON schema: parameters.self.properties is circular",
  )
}

///|
test "compiles deeply nested author unions without using the JavaScript call stack (schema.spec.ts:114)" {
  let depth = 5000
  let mut spec : Json = jobj({ "type": jstr("string") })
  for index = 0; index < depth; index = index + 1 {
    spec = jobj({ "oneOf": jarr([spec, jobj({ "type": jstr("null") })]) })
  }

  let compiled_schema = compiled(spec)

  // Walk back down the compiled union and count the layers.
  let mut cursor = compiled_schema
  let mut layers = 0
  while true {
    let branches = match as_object_opt(cursor) {
      Some(fields) =>
        match fields.get("oneOf") {
          Some(value) => as_array_opt(value)
          None => None
        }
      None => None
    }
    match branches {
      Some(items) => {
        cursor = items[0]
        layers = layers + 1
      }
      None => break
    }
  }
  assert_eq(layers, depth)
  assert_eq(cursor, jobj({ "type": jstr("string") }))
}

///|
test "preserves a property literally named __proto__ as schema data (schema.spec.ts:131)" {
  let properties : Map[String, Json] = Map([])
  properties["__proto__"] = jobj({
    "type": jstr("string"),
    "required": Json::boolean(true),
  })

  let schema = compiled_parameters(jobj(properties))

  let fields = match schema {
    Object(entries) => entries
    _ => abort("expected an object schema")
  }
  let compiled_properties = match fields.get("properties") {
    Some(Object(entries)) => entries
    _ => abort("expected a properties object")
  }
  assert_eq(compiled_properties.contains("__proto__"), true)
  assert_eq(
    compiled_properties.get("__proto__"),
    Some(jobj({ "type": jstr("string") })),
  )
  assert_eq(fields.get("required"), Some(strings(["__proto__"])))
}

///|
test "required equals the properties marked required:true at every level (properties.spec.ts:115)" {
  // The property under test is the relation between a spec's `required: true`
  // annotations and the emitted JSON Schema `required` array; the table below
  // is the sampled stand-in for the generated specs.
  let leaf = jobj({ "type": jstr("string"), "required": Json::boolean(true) })
  let optional = jobj({ "type": jstr("number") })
  let nested = jobj({
    "type": jstr("object"),
    "additionalProperties": Json::boolean(true),
    "properties": jobj({
      "host": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
      "port": jobj({ "type": jstr("number") }),
    }),
  })
  let schema = compiled_parameters(
    jobj({ "name": leaf, "size": optional, "config": nested }),
  )
  assert_eq(
    schema,
    jobj({
      "type": jstr("object"),
      "properties": jobj({
        "name": jobj({ "type": jstr("string") }),
        "size": jobj({ "type": jstr("number") }),
        "config": jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(true),
          "properties": jobj({
            "host": jobj({ "type": jstr("string") }),
            "port": jobj({ "type": jstr("number") }),
          }),
          "required": strings(["host"]),
        }),
      }),
      "required": strings(["name"]),
    }),
  )
}

///|
test "conversion is total for any spec the DSL admits (properties.spec.ts:130)" {
  for
    spec in [
      jobj({}),
      jobj({ "a": jobj({ "type": jstr("json") }) }),
      jobj({
        "a": jobj({
          "type": jstr("string"),
          "enum": strings(["x", "y"]),
          "required": Json::boolean(true),
        }),
      }),
      jobj({ "a": jobj({ "type": jstr("array") }) }),
      jobj({
        "a": jobj({
          "type": jstr("array"),
          "items": jobj({ "type": jstr("integer") }),
        }),
      }),
      jobj({
        "a": jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(false),
        }),
      }),
      jobj({
        "a": jobj({
          "oneOf": jarr([
            jobj({ "type": jstr("string") }),
            jobj({ "type": jstr("null") }),
          ]),
        }),
      }),
      jobj({
        "a": jobj({
          "type": jstr("array"),
          "items": jobj({
            "type": jstr("object"),
            "additionalProperties": Json::boolean(true),
            "properties": jobj({
              "host": jobj({
                "type": jstr("string"),
                "required": Json::boolean(true),
              }),
            }),
          }),
        }),
      }),
    ] {
    let _ = compiled_parameters(spec)
  }
}

///|
test "validateArgs is total for any spec the DSL admits and any input (properties.spec.ts:136)" {
  let spec = jobj({
    "path": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
    "limit": jobj({ "type": jstr("number") }),
  })
  for
    args in [
      Json::null(),
      jstr("x"),
      jnum(1.0),
      Json::boolean(true),
      jarr([]),
      jobj({}),
      jobj({ "path": Json::null() }),
    ] {
    let _ = @tools.validate_args(spec, args)
  }
}

///|
test "args satisfying the spec pass validateArgs (properties.spec.ts:142)" {
  let leaf = jobj({ "type": jstr("string"), "required": Json::boolean(true) })
  let spec = jobj({
    "name": leaf,
    "tags": jobj({
      "type": jstr("array"),
      "items": jobj({ "type": jstr("json") }),
    }),
  })
  assert_eq(@tools.validate_args(spec, jobj({ "name": jstr("n") })), [])
  assert_eq(
    @tools.validate_args(
      spec,
      jobj({ "name": jstr("n"), "tags": jarr([jnum(1.0), jstr("x")]) }),
    ),
    [],
  )
}

///|
test "dropping a required key is always rejected (properties.spec.ts:151)" {
  let spec = jobj({
    "name": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
    "size": jobj({ "type": jstr("number") }),
  })
  assert_eq(@tools.validate_args(spec, jobj({ "size": jnum(1.0) })), [
    "missing required property \"name\"",
  ])
}

///|
test "a non-object top level is always rejected (properties.spec.ts:166)" {
  let spec = jobj({
    "name": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
  })
  for
    args in [jstr("x"), jnum(1.0), Json::boolean(true), Json::null(), jarr([])] {
    assert_true(@tools.validate_args(spec, args).length() > 0)
  }
}

///|
test "converts ParameterSchemaSpec to standard JSON Schema with required array (tools.spec.ts:2090)" {
  assert_eq(
    compiled_parameters(
      jobj({
        "path": jobj({
          "type": jstr("string"),
          "required": Json::boolean(true),
          "description": jstr("Absolute path"),
        }),
        "offset": jobj({ "type": jstr("number") }),
        "limit": jobj({
          "type": jstr("number"),
          "description": jstr("Max lines"),
        }),
      }),
    ),
    jobj({
      "type": jstr("object"),
      "properties": jobj({
        "path": jobj({
          "type": jstr("string"),
          "description": jstr("Absolute path"),
        }),
        "offset": jobj({ "type": jstr("number") }),
        "limit": jobj({
          "type": jstr("number"),
          "description": jstr("Max lines"),
        }),
      }),
      "required": strings(["path"]),
    }),
  )
}

///|
test "handles empty spec with no properties and no required (tools.spec.ts:2108)" {
  assert_eq(
    compiled_parameters(jobj({})),
    jobj({ "type": jstr("object"), "properties": jobj({}) }),
  )
}

///|
test "handles nested object spec (tools.spec.ts:2115)" {
  assert_eq(
    compiled_parameters(
      jobj({
        "config": jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(true),
          "required": Json::boolean(true),
          "properties": jobj({
            "host": jobj({
              "type": jstr("string"),
              "required": Json::boolean(true),
            }),
            "port": jobj({ "type": jstr("number") }),
          }),
        }),
      }),
    ),
    jobj({
      "type": jstr("object"),
      "properties": jobj({
        "config": jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(true),
          "properties": jobj({
            "host": jobj({ "type": jstr("string") }),
            "port": jobj({ "type": jstr("number") }),
          }),
          "required": strings(["host"]),
        }),
      }),
      "required": strings(["config"]),
    }),
  )
}

///|
test "emits enum values in the JSON Schema property (tools.spec.ts:2287)" {
  let schema = compiled_parameters(
    jobj({
      "color": jobj({
        "type": jstr("string"),
        "enum": strings(["red", "green", "blue"]),
        "description": jstr("Color choice"),
      }),
    }),
  )
  assert_eq(
    property_of(schema, "color"),
    jobj({
      "type": jstr("string"),
      "enum": strings(["red", "green", "blue"]),
      "description": jstr("Color choice"),
    }),
  )
}

///|
test "emits the default value in the JSON Schema property (tools.spec.ts:2299)" {
  let schema = compiled_parameters(
    jobj({ "limit": jobj({ "type": jstr("number"), "default": jnum(25.0) }) }),
  )
  assert_eq(
    property_of(schema, "limit"),
    jobj({ "type": jstr("number"), "default": jnum(25.0) }),
  )
}

///|
test "handles array items without nested properties (tools.spec.ts:2310)" {
  let schema = compiled_parameters(
    jobj({
      "tags": jobj({
        "type": jstr("array"),
        "items": jobj({ "type": jstr("string") }),
      }),
    }),
  )
  assert_eq(
    property_of(schema, "tags"),
    jobj({ "type": jstr("array"), "items": jobj({ "type": jstr("string") }) }),
  )
}

///|
test "handles enum and default together in one property (tools.spec.ts:2321)" {
  let schema = compiled_parameters(
    jobj({
      "level": jobj({
        "type": jstr("string"),
        "enum": strings(["low", "high"]),
        "default": jstr("low"),
      }),
    }),
  )
  assert_eq(
    property_of(schema, "level"),
    jobj({
      "type": jstr("string"),
      "enum": strings(["low", "high"]),
      "default": jstr("low"),
    }),
  )
}

///|
test "omits description, enum and default keys when not specified (tools.spec.ts:2333)" {
  let schema = compiled_parameters(
    jobj({ "bare": jobj({ "type": jstr("string") }) }),
  )
  assert_eq(property_of(schema, "bare"), jobj({ "type": jstr("string") }))
}

///|
test "handles an array with no items (tools.spec.ts:2345)" {
  let schema = compiled_parameters(
    jobj({ "raw": jobj({ "type": jstr("array") }) }),
  )
  assert_eq(property_of(schema, "raw"), jobj({ "type": jstr("array") }))
}

///|
test "handles a nested object with all-optional properties (tools.spec.ts:2355)" {
  let schema = compiled_parameters(
    jobj({
      "config": jobj({
        "type": jstr("object"),
        "additionalProperties": Json::boolean(true),
        "properties": jobj({
          "host": jobj({ "type": jstr("string") }),
          "port": jobj({ "type": jstr("number") }),
        }),
      }),
    }),
  )
  assert_eq(
    property_of(schema, "config"),
    jobj({
      "type": jstr("object"),
      "additionalProperties": Json::boolean(true),
      "properties": jobj({
        "host": jobj({ "type": jstr("string") }),
        "port": jobj({ "type": jstr("number") }),
      }),
    }),
  )
}

///|
test "runtime JSON Schema matches the array-of-objects inference (tools.spec.ts:2381)" {
  assert_eq(
    compiled_parameters(
      jobj({
        "servers": jobj({
          "type": jstr("array"),
          "items": jobj({
            "type": jstr("object"),
            "additionalProperties": Json::boolean(true),
            "properties": jobj({
              "host": jobj({
                "type": jstr("string"),
                "required": Json::boolean(true),
              }),
              "port": jobj({ "type": jstr("number") }),
            }),
          }),
        }),
      }),
    ),
    jobj({
      "type": jstr("object"),
      "properties": jobj({
        "servers": jobj({
          "type": jstr("array"),
          "items": jobj({
            "type": jstr("object"),
            "additionalProperties": Json::boolean(true),
            "properties": jobj({
              "host": jobj({ "type": jstr("string") }),
              "port": jobj({ "type": jstr("number") }),
            }),
            "required": strings(["host"]),
          }),
        }),
      }),
    }),
  )
}

///|
test "validateArgs returns [] for valid args and is total over malformed input (tools.spec.ts:2510)" {
  let spec = jobj({
    "path": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
    "limit": jobj({ "type": jstr("number") }),
  })
  assert_eq(@tools.validate_args(spec, jobj({ "path": jstr("/tmp") })), [])
  assert_eq(
    @tools.validate_args(
      spec,
      jobj({ "path": jstr("/tmp"), "limit": jnum(5.0) }),
    ),
    [],
  )
  assert_eq(@tools.validate_args(spec, Json::null()).length(), 1)
  assert_eq(@tools.validate_args(spec, jstr("nope")).length(), 1)
  assert_eq(@tools.validate_args(spec, jarr([])).length(), 1)
}

///|
test "validateArgs flags a missing required key (tools.spec.ts:2523)" {
  let spec = jobj({
    "path": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
  })
  assert_eq(@tools.validate_args(spec, jobj({})), [
    "missing required property \"path\"",
  ])
}

///|
test "validateArgs allows extra keys and omitted optionals (tools.spec.ts:2529)" {
  let spec = jobj({
    "path": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
  })
  assert_eq(
    @tools.validate_args(
      spec,
      jobj({ "path": jstr("/tmp"), "extra": jnum(1.0) }),
    ),
    [],
  )
}

///|
test "validateArgs does not apply defaults (tools.spec.ts:2534)" {
  let spec = jobj({
    "limit": jobj({ "type": jstr("number"), "default": jnum(25.0) }),
  })
  assert_eq(@tools.validate_args(spec, jobj({})), [])
}

///|
test "validateArgs type-checks primitives (tools.spec.ts:2540)" {
  let spec = jobj({
    "s": jobj({ "type": jstr("string") }),
    "n": jobj({ "type": jstr("number") }),
    "b": jobj({ "type": jstr("boolean") }),
  })
  assert_eq(@tools.validate_args(spec, jobj({ "s": jnum(1.0) })), [
    "\"s\" must be a string",
  ])
  assert_eq(@tools.validate_args(spec, jobj({ "n": jstr("x") })), [
    "\"n\" must be a number",
  ])
  assert_eq(@tools.validate_args(spec, jobj({ "b": jstr("x") })), [
    "\"b\" must be a boolean",
  ])
}

///|
test "validateArgs checks enum membership (tools.spec.ts:2551)" {
  let spec = jobj({
    "color": jobj({ "type": jstr("string"), "enum": strings(["red", "green"]) }),
  })
  assert_eq(@tools.validate_args(spec, jobj({ "color": jstr("red") })), [])
  assert_eq(@tools.validate_args(spec, jobj({ "color": jstr("blue") })), [
    "\"color\" must be one of [\"red\",\"green\"]",
  ])
}

///|
test "validateArgs enforces type-correct scalar enum declarations (tools.spec.ts:2557)" {
  let spec = jobj({
    "n": jobj({ "type": jstr("number"), "enum": jarr([jnum(1.0), jnum(2.0)]) }),
  })
  assert_eq(@tools.validate_args(spec, jobj({ "n": jnum(1.0) })), [])
  assert_eq(@tools.validate_args(spec, jobj({ "n": jnum(3.0) })), [
    "\"n\" must be one of [1,2]",
  ])
  let invalid = jobj({
    "n": jobj({ "type": jstr("number"), "enum": strings(["1", "2"]) }),
  })
  assert_eq(
    args_rejection(invalid, jobj({ "n": jnum(1.0) })),
    "unsupported JSON schema: schema.properties.n.enum must be a non-empty array of number values",
  )
}

///|
test "rejects an unknown schema type at the author boundary (tools.spec.ts:2565)" {
  let spec = jobj({ "x": jobj({ "type": jstr("weird") }) })
  assert_eq(
    args_rejection(spec, jobj({ "x": jnum(1.0) })),
    "unsupported JSON schema: parameters.x.type must be string/number/integer/boolean/null/array/object/json, or use oneOf",
  )
}

///|
test "validateArgs recurses into nested objects (tools.spec.ts:2570)" {
  let spec = jobj({
    "config": jobj({
      "type": jstr("object"),
      "additionalProperties": Json::boolean(true),
      "required": Json::boolean(true),
      "properties": jobj({
        "host": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
        "port": jobj({ "type": jstr("number") }),
      }),
    }),
    "bag": jobj({
      "type": jstr("object"),
      "additionalProperties": Json::boolean(true),
    }),
  })
  assert_eq(
    @tools.validate_args(
      spec,
      jobj({
        "config": jobj({ "host": jstr("h") }),
        "bag": jobj({ "anything": Json::boolean(true) }),
      }),
    ),
    [],
  )
  assert_eq(
    @tools.validate_args(
      spec,
      jobj({ "config": jobj({ "port": jnum(9.0) }), "bag": jnum(5.0) }),
    ),
    ["missing required property \"config.host\"", "\"bag\" must be an object"],
  )
}

///|
test "validateArgs recurses into array items (tools.spec.ts:2587)" {
  let spec = jobj({
    "tags": jobj({
      "type": jstr("array"),
      "items": jobj({ "type": jstr("string") }),
    }),
    "raw": jobj({ "type": jstr("array") }),
  })
  assert_eq(
    @tools.validate_args(
      spec,
      jobj({
        "tags": jarr([jstr("a"), jstr("b")]),
        "raw": jarr([jnum(1.0), jobj({}), jstr("x")]),
      }),
    ),
    [],
  )
  assert_eq(
    @tools.validate_args(spec, jobj({ "tags": jarr([jstr("a"), jnum(2.0)]) })),
    ["\"tags[1]\" must be a string"],
  )
  assert_eq(@tools.validate_args(spec, jobj({ "tags": jstr("nope") })), [
    "\"tags\" must be an array",
  ])
}

///|
test "validateArgs validates arrays of objects element-wise (tools.spec.ts:2598)" {
  let spec = jobj({
    "servers": jobj({
      "type": jstr("array"),
      "items": jobj({
        "type": jstr("object"),
        "additionalProperties": Json::boolean(true),
        "properties": jobj({
          "host": jobj({
            "type": jstr("string"),
            "required": Json::boolean(true),
          }),
        }),
      }),
    }),
  })
  assert_eq(
    @tools.validate_args(
      spec,
      jobj({ "servers": jarr([jobj({ "host": jstr("a") }), jobj({})]) }),
    ),
    ["missing required property \"servers[1].host\""],
  )
}

///|
test "defineTool compiles both schemas and wraps execute with argument validation (tools.spec.ts:2145)" {
  let tool = @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name: "typed-echo",
    description: "A typed echo tool",
    parameters: jobj({
      "text": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
      "uppercase": jobj({ "type": jstr("boolean") }),
    }),
    output: {
      schema: jobj({ "type": jstr("string") }),
      render: fn(_args, value) { [@llm.Text({ text: value.stringify(), })] },
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(args, _exec) {
      let fields = match args {
        Object(entries) => entries
        _ => abort("expected an object")
      }
      let text = match fields.get("text") {
        Some(String(value)) => value
        _ => abort("expected a string")
      }
      let uppercase = fields.get("uppercase") == Some(Json::boolean(true))
      Json::string(if uppercase { text.to_upper() } else { text })
    },
  })

  // The definition carries the compiled parameter schema, not the author spec.
  assert_eq(
    tool.parameters,
    jobj({
      "type": jstr("object"),
      "properties": jobj({
        "text": jobj({ "type": jstr("string") }),
        "uppercase": jobj({ "type": jstr("boolean") }),
      }),
      "required": strings(["text"]),
    }),
  )
  assert_eq(tool.output.schema, jobj({ "type": jstr("string") }))
  assert_eq(
    (tool.execute)(
      jobj({ "text": jstr("hello"), "uppercase": Json::boolean(true) }),
      run_context(),
    ),
    jstr("HELLO"),
  )
  assert_eq(
    (tool.output.render)(jobj({ "text": jstr("hello") }), jstr("HELLO")),
    [@llm.Text({ text: "\"HELLO\"", })],
  )
}

///|
test "defineTool refuses model arguments that violate the parameter schema (tools.spec.ts:2613)" {
  let tool = @tools.define_content_tool_fixture({
    name: "reader",
    description: "reads a path",
    parameters: jobj({
      "path": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
    }),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(args, _exec) {
      let path = match args {
        Object(entries) =>
          match entries.get("path") {
            Some(String(value)) => value
            _ => abort("expected a string")
          }
        _ => abort("expected an object")
      }
      [@llm.Text({ text: path, })]
    },
  })
  // The invalid call never reaches the body; the rejection names every
  // violation, and the error carries the stable code.
  let raised = try {
    let _ = (tool.execute)(jobj({}), run_context())
    None
  } catch {
    @tools.ToolArgsError(violations) => Some(violations)
    _ => abort("expected a ToolArgsError")
  }
  assert_eq(raised, Some(["missing required property \"path\""]))

  assert_eq(
    (tool.execute)(jobj({ "path": jstr("/x") }), run_context()),
    jarr([jobj({ "type": jstr("text"), "text": jstr("/x") })]),
  )
}

///|
test "ToolArgsError carries a stable code and the violation list (tools.spec.ts:2659)" {
  let error = @tools.tool_args_error([
    "missing required property \"a\"", "\"b\" must be a number",
  ])
  assert_eq(error.code(), "INVALID_ARGS")
  assert_eq(error.violations(), [
    "missing required property \"a\"", "\"b\" must be a number",
  ])
  assert_eq(
    error.message(),
    "invalid arguments: missing required property \"a\"; \"b\" must be a number",
  )
}

///|
test "JsonSchemaError carries a stable code and the violation list (schema.spec.ts:60)" {
  let raised = try {
    let _ = compiled(jobj({}))
    None
  } catch {
    @tools.JsonSchemaError(violations) => Some(violations)
  }
  assert_eq(
    raised,
    Some([
      "schema.type must be string/number/integer/boolean/null/array/object/json, or use oneOf",
    ]),
  )
  let error = @tools.json_schema_error([
    "schema.a is not supported by the value schema DSL",
  ])
  assert_eq(error.code(), "UNSUPPORTED_SCHEMA")
  assert_eq(
    error.message(),
    "unsupported JSON schema: schema.a is not supported by the value schema DSL",
  )
}

///|
test "attaches a positive-finite timeoutMs to the definition (tools.spec.ts:2317)" {
  let tool = timeout_fixture(Some(30000))
  assert_eq(tool.timeout_ms, Some(30000))
  assert_eq(timeout_fixture(None).timeout_ms, None)
}

///|
test "refuses a timeoutMs that is not a positive finite number (tools.spec.ts:2344)" {
  assert_eq(
    timeout_rejection(0),
    "defineTool(x): timeoutMs must be a positive finite number",
  )
  assert_eq(
    timeout_rejection(-5),
    "defineTool(x): timeoutMs must be a positive finite number",
  )
}

///|
/// The rejection message of one refused timeout budget.
///
/// `defineTool` raises either a schema rejection or the plain-error timeout
/// rejection (`schema.ts:564`); the TS case asserts on the text of the second.
fn timeout_rejection(timeout_ms : Int) -> String {
  try {
    let _ = timeout_fixture(Some(timeout_ms))
    "accepted"
  } catch {
    @tools.InvalidTimeout(message) => message
    error => error.to_string()
  }
}

///|
test "defineTool does not consult isConcurrencySafe on invalid arguments (tools.spec.ts:2760 soft validation)" {
  // The TS presentation and concurrency callbacks share one rule: display runs
  // on REPLAY of arbitrary logged arguments, so a mismatch falls back rather
  // than raising the way `execute` does. Only `isConcurrencySafe` is ported in
  // this stage — see `schema.mbt`'s header.
  let seen : Array[Json] = []
  let tool = @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name: "classifier",
    description: "classifies",
    parameters: jobj({
      "path": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
    }),
    output: text_output(jobj({ "type": jstr("null") })),
    timeout_ms: None,
    is_concurrency_safe: Some(fn(args) {
      seen.push(args)
      true
    }),
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { Json::null() },
  })
  let classify = match tool.is_concurrency_safe {
    Some(classify) => classify
    None => abort("expected a classifier")
  }
  assert_eq(classify(jobj({ "path": jstr("/a") })), true)
  // Malformed arguments fall back to the exclusive default without reaching
  // the tool's own classifier.
  assert_eq(classify(jobj({})), false)
  assert_eq(seen.length(), 1)
}

///|
test "defineTool without an isConcurrencySafe callback leaves it absent (tools.spec.ts:2707)" {
  let tool = @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name: "plain",
    description: "plain",
    parameters: jobj({
      "x": jobj({ "type": jstr("string"), "required": Json::boolean(true) }),
    }),
    output: text_output(jobj({ "type": jstr("null") })),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { Json::null() },
  })
  assert_true(tool.is_concurrency_safe is None)
}

///|
/// A minimal fixture with one declared timeout, for the timeout cases.
fn timeout_fixture(timeout_ms : Int?) -> @tools.ToolDefinition raise Error {
  @tools.define_content_tool_fixture({
    name: "x",
    description: "d",
    parameters: jobj({}),
    timeout_ms,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { [@llm.Text({ text: "ok", })] },
  })
}

///|
/// The `properties.<key>` entry of one compiled parameter schema.
fn property_of(schema : Json, key : String) -> Json {
  let fields = match schema {
    Object(entries) => entries
    _ => abort("expected an object schema")
  }
  let properties = match fields.get("properties") {
    Some(Object(entries)) => entries
    _ => abort("expected a properties object")
  }
  match properties.get(key) {
    Some(value) => value
    None => abort("expected the declared property")
  }
}

///|
/// The object payload of one JSON value, when it is an object.
fn as_object_opt(value : Json) -> Map[String, Json]? {
  match value {
    Object(entries) => Some(entries)
    _ => None
  }
}

///|
/// The array payload of one JSON value, when it is an array.
fn as_array_opt(value : Json) -> Array[Json]? {
  match value {
    Array(items) => Some(items)
    _ => None
  }
}
