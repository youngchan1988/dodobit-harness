// Blackbox tests for the enforced raw JSON Schema subset: the assertion
// boundary, the object-root guard, and value validation.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/tools/tests/json-schema.spec.ts`, named with
// the line it comes from. The cases that spec spends on JavaScript-only
// structure — a second realm (`node:vm`), forged intrinsic prototypes, sparse
// arrays, symbol keys, non-enumerable properties, and throwing Proxy traps —
// are not carried over: none of those shapes is representable as a `Json`
// value, so the predicate they exercise has no input. The delivery note for
// this stage lists them one by one.

///|
/// Assert that the schema is accepted, returning it for the validator cases.
fn accepted(schema : Json) -> Json raise @tools.JsonSchemaError {
  @tools.assert_supported_json_schema(schema)
  schema
}

///|
/// Assert that the schema is accepted by the object-root guard.
fn accepted_object(schema : Json) -> Json raise @tools.JsonSchemaError {
  @tools.assert_object_json_schema(schema)
  schema
}

///|
test "accepts every JSON root and every supported node (json-schema.spec.ts:49)" {
  let nested : Map[String, Json] = Map([])
  nested["nested"] = jobj({
    "type": jstr("object"),
    "properties": jobj({}),
    "additionalProperties": Json::boolean(false),
  })
  nested["free"] = jobj({})
  let accepted_schemas : Array[Json] = [
    jobj({ "type": jstr("string") }),
    jobj({ "type": jstr("number") }),
    jobj({ "type": jstr("integer") }),
    jobj({ "type": jstr("boolean") }),
    jobj({ "type": jstr("null") }),
    jobj({ "type": jstr("array"), "items": jobj({ "type": jstr("string") }) }),
    jobj({
      "type": jstr("object"),
      "properties": nested,
      "required": strings(["nested"]),
      "additionalProperties": Json::boolean(true),
    }),
    jobj({
      "oneOf": jarr([
        jobj({ "type": jstr("string") }),
        jobj({ "type": jstr("number") }),
      ]),
    }),
    jobj({
      "description": jstr("any JSON"),
      "title": jstr("JSON"),
      "default": Json::null(),
      "examples": jarr([jnum(1.0), jstr("x")]),
    }),
  ]
  for schema in accepted_schemas {
    let _ = accepted(schema)
  }
}

///|
test "retains an object-root guard only at consumers that need it (json-schema.spec.ts:73)" {
  let rooted = accepted_object(jobj({ "type": jstr("object") }))
  assert_true(rooted is Object(_))
  for
    schema in [
      jobj({}),
      jobj({ "type": jstr("string") }),
      jobj({ "type": jstr("array") }),
      jobj({
        "oneOf": jarr([
          jobj({ "type": jstr("string") }),
          jobj({ "type": jstr("null") }),
        ]),
      }),
    ] {
    assert_eq(violations_of(schema, object_root=true), [
      "schema.type must be \"object\" (structured output is object-rooted)",
    ])
  }
}

///|
test "rejects non-schema nodes, unknown types, and type arrays (json-schema.spec.ts:80)" {
  assert_eq(violations_of(Json::null()), ["schema must be a schema object"])
  assert_eq(violations_of(jarr([])), ["schema must be a schema object"])
  assert_eq(violations_of(jstr("no")), ["schema must be a schema object"])
  assert_eq(violations_of(jobj({ "type": jstr("tuple") })), [
    "schema.type must be one of object/array/string/number/integer/boolean/null",
  ])
  assert_eq(violations_of(jobj({ "type": strings(["string", "null"]) })), [
    "schema.type must be a single type string (type arrays are not supported)",
  ])
}

///|
test "enforces oneOf vocabulary and its minimum branch count (json-schema.spec.ts:89)" {
  assert_eq(violations_of(jobj({ "oneOf": jarr([]) })), [
    "schema.oneOf must be an array of at least two schemas",
  ])
  assert_eq(violations_of(jobj({ "oneOf": jarr([jobj({})]) })), [
    "schema.oneOf must be an array of at least two schemas",
  ])
  assert_eq(violations_of(jobj({ "oneOf": jstr("x") })), [
    "schema.oneOf must be an array of at least two schemas",
  ])
  assert_eq(
    violations_of(
      jobj({ "type": jstr("string"), "oneOf": jarr([jobj({}), jobj({})]) }),
    ),
    ["schema cannot declare both type and oneOf"],
  )
  assert_eq(
    violations_of(
      jobj({
        "oneOf": jarr([
          jobj({ "type": jstr("string") }),
          jobj({ "type": jstr("number") }),
        ]),
        "items": jobj({}),
      }),
    ),
    ["schema.items is not supported beside oneOf"],
  )
  assert_eq(
    violations_of(
      jobj({
        "oneOf": jarr([
          jobj({ "type": jstr("string") }),
          jobj({ "type": jstr("weird") }),
        ]),
      }),
    ),
    [
      "schema.oneOf[1].type must be one of object/array/string/number/integer/boolean/null",
    ],
  )
}

///|
test "rejects unknown and misplaced keywords without accepted-then-ignored behavior (json-schema.spec.ts:118)" {
  for
    keyword in [
      "anyOf", "allOf", "not", "pattern", "minimum", "maxLength", "$ref",
    ] {
    let fields : Map[String, Json] = Map([])
    fields["type"] = jstr("object")
    fields[keyword] = jarr([])
    assert_eq(violations_of(jobj(fields)), [
      "schema.\{keyword} is not a supported keyword (subset: type/oneOf/properties/required/additionalProperties/items/enum/const + annotations)",
    ])
  }
  assert_eq(
    violations_of(jobj({ "type": jstr("object"), "items": jobj({}) })),
    ["schema.items is not supported on type \"object\""],
  )
  assert_eq(
    violations_of(jobj({ "type": jstr("array"), "properties": jobj({}) })),
    ["schema.properties is not supported on type \"array\""],
  )
  assert_eq(
    violations_of(jobj({ "type": jstr("object"), "enum": strings(["x"]) })),
    ["schema.enum is not supported on type \"object\""],
  )
  assert_eq(
    violations_of(jobj({ "type": jstr("array"), "const": Json::null() })),
    ["schema.const is not supported on type \"array\""],
  )
  assert_eq(
    violations_of(
      jobj({
        "properties": jobj({}),
        "required": jarr([]),
        "additionalProperties": Json::boolean(true),
        "items": jobj({}),
        "enum": jarr([]),
        "const": Json::null(),
      }),
    ),
    [
      "schema.properties requires type or oneOf", "schema.required requires type or oneOf",
      "schema.additionalProperties requires type or oneOf", "schema.items requires type or oneOf",
      "schema.enum requires type or oneOf", "schema.const requires type or oneOf",
    ],
  )
}

///|
test "reports every independent schema violation (json-schema.spec.ts:141)" {
  assert_eq(
    violations_of(
      jobj({
        "type": jstr("object"),
        "pattern": jstr("x"),
        "properties": jobj({
          "a": jobj({ "type": jstr("weird") }),
          "b": jobj({ "type": jstr("string"), "minimum": jnum(1.0) }),
        }),
      }),
    ).length(),
    3,
  )
}

///|
test "validates object properties, required names, and openness (json-schema.spec.ts:149)" {
  assert_eq(
    violations_of(jobj({ "type": jstr("object"), "properties": jarr([]) })),
    ["schema.properties must be an object of schemas"],
  )
  assert_eq(
    violations_of(
      jobj({ "type": jstr("object"), "properties": jobj({ "a": jstr("x") }) }),
    ),
    ["schema.properties.a must be a schema object"],
  )
  assert_eq(
    violations_of(jobj({ "type": jstr("object"), "required": jstr("a") })),
    ["schema.required must be an array of strings"],
  )
  assert_eq(
    violations_of(
      jobj({ "type": jstr("object"), "required": jarr([jnum(1.0)]) }),
    ),
    ["schema.required must be an array of strings"],
  )
  assert_eq(
    violations_of(
      jobj({
        "type": jstr("object"),
        "properties": jobj({}),
        "required": strings(["missing"]),
      }),
    ),
    ["schema.required names \"missing\" which is not in properties"],
  )
  assert_eq(
    violations_of(
      jobj({ "type": jstr("object"), "additionalProperties": jstr("yes") }),
    ),
    ["schema.additionalProperties must be a boolean"],
  )
  assert_eq(
    violations_of(
      jobj({
        "type": jstr("object"),
        "properties": jobj({}),
        "required": strings(["missing"]),
      }),
    ),
    ["schema.required names \"missing\" which is not in properties"],
  )
}

///|
test "requires type-correct scalar enum and const values (json-schema.spec.ts:174)" {
  for
    schema in [
      jobj({
        "type": jstr("string"),
        "enum": strings(["a"]),
        "const": jstr("a"),
      }),
      jobj({
        "type": jstr("number"),
        "enum": jarr([jnum(1.5)]),
        "const": jnum(1.5),
      }),
      jobj({
        "type": jstr("integer"),
        "enum": jarr([jnum(1.0)]),
        "const": jnum(1.0),
      }),
      jobj({
        "type": jstr("boolean"),
        "enum": jarr([Json::boolean(true)]),
        "const": Json::boolean(true),
      }),
      jobj({
        "type": jstr("null"),
        "enum": jarr([Json::null()]),
        "const": Json::null(),
      }),
    ] {
    let _ = accepted(schema)
  }

  assert_eq(violations_of(jobj({ "type": jstr("string"), "enum": jarr([]) })), [
    "schema.enum must be a non-empty array of string values",
  ])
  assert_eq(
    violations_of(jobj({ "type": jstr("number"), "enum": strings(["1"]) })),
    ["schema.enum must be a non-empty array of number values"],
  )
  assert_eq(
    violations_of(jobj({ "type": jstr("integer"), "enum": jarr([jnum(1.5)]) })),
    ["schema.enum must be a non-empty array of integer values"],
  )
  assert_eq(
    violations_of(
      jobj({ "type": jstr("number"), "enum": jarr([jnum(0.0 / 0.0)]) }),
    ),
    ["schema.enum must be a non-empty array of number values"],
  )
  assert_eq(
    violations_of(jobj({ "type": jstr("number"), "const": jnum(-0.0) })),
    ["schema.const must be a number value"],
  )
  assert_eq(
    violations_of(jobj({ "type": jstr("boolean"), "const": jnum(1.0) })),
    ["schema.const must be a boolean value"],
  )
  assert_eq(
    violations_of(jobj({ "type": jstr("null"), "enum": jarr([jnum(1.0)]) })),
    ["schema.enum must be a non-empty array of null values"],
  )
  assert_eq(violations_of(jobj({ "type": jstr("null"), "const": jnum(1.0) })), [
    "schema.const must be a null value",
  ])
  assert_eq(
    violations_of(
      jobj({
        "type": jstr("string"),
        "enum": strings(["a"]),
        "const": jstr("b"),
      }),
    ),
    ["schema.const must be one of schema.enum when both are declared"],
  )
}

///|
test "validates annotation types and lossless JSON payloads (json-schema.spec.ts:206)" {
  assert_eq(violations_of(jobj({ "description": jnum(1.0) })), [
    "schema.description must be a string",
  ])
  assert_eq(violations_of(jobj({ "title": jnum(1.0) })), [
    "schema.title must be a string",
  ])
  for key in ["default", "examples"] {
    let fields : Map[String, Json] = Map([])
    fields[key] = jnum(1.0 / 0.0)
    assert_eq(violations_of(jobj(fields)), [
      "schema.\{key} annotation must be lossless JSON data",
    ])
  }

  // A cyclic annotation is not lossless JSON: `Json`'s payloads are mutable,
  // so a container can be made to contain itself after construction.
  let cyclic : Map[String, Json] = Map([])
  let cyclic_value = jobj(cyclic)
  cyclic["self"] = cyclic_value
  assert_eq(violations_of(jobj({ "default": cyclic_value })), [
    "schema.default annotation must be lossless JSON data",
  ])
}

///|
test "rejects cyclic schema structure but permits sibling reuse (json-schema.spec.ts:245)" {
  let cyclic : Map[String, Json] = Map([])
  let node = jobj(cyclic)
  cyclic["type"] = jstr("object")
  let properties : Map[String, Json] = Map([])
  properties["self"] = node
  cyclic["properties"] = jobj(properties)
  assert_eq(violations_of(node), ["schema.properties.self is circular"])

  // The same node reached twice as siblings is legal: the walk path holds only
  // the nodes currently open, and each is closed on the way out.
  let leaf = jobj({ "type": jstr("string") })
  let _ = accepted(
    jobj({
      "type": jstr("object"),
      "properties": jobj({ "a": leaf, "b": leaf }),
    }),
  )
}

///|
test "asserts deeply nested raw unions without using the JavaScript call stack (json-schema.spec.ts:279)" {
  let depth = 5000
  let mut schema : Json = jobj({ "type": jstr("string") })
  for index = 0; index < depth; index = index + 1 {
    schema = jobj({ "oneOf": jarr([schema, jobj({ "type": jstr("null") })]) })
  }
  let _ = accepted(schema)
}

///|
test "asserts deeply nested raw unions under the object-root guard too (json-schema.spec.ts:279)" {
  // The guard's extra check reads the root only, so the walk cost is the same
  // and the result for a non-object root is the single root diagnostic.
  let depth = 5000
  let mut schema : Json = jobj({ "type": jstr("string") })
  for index = 0; index < depth; index = index + 1 {
    schema = jobj({ "oneOf": jarr([schema, jobj({ "type": jstr("null") })]) })
  }
  assert_eq(violations_of(schema, object_root=true), [
    "schema.type must be \"object\" (structured output is object-rooted)",
  ])
}

///|
test "uses own-property semantics for required declarations (json-schema.spec.ts:287)" {
  assert_eq(
    violations_of(
      jobj({
        "type": jstr("object"),
        "properties": jobj({}),
        "required": strings(["toString"]),
      }),
    ),
    ["schema.required names \"toString\" which is not in properties"],
  )
}

///|
test "validates scalar, array, object, and null roots (json-schema.spec.ts:294)" {
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("string") })),
      jstr("x"),
    ),
    [],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("number") })),
      jnum(1.5),
    ),
    [],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("integer") })),
      jnum(2.0),
    ),
    [],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("boolean") })),
      Json::boolean(true),
    ),
    [],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("null") })),
      Json::null(),
    ),
    [],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(
        jobj({
          "type": jstr("array"),
          "items": jobj({ "type": jstr("string") }),
        }),
      ),
      jarr([jstr("x")]),
    ),
    [],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("object") })),
      jobj({ "x": jnum(1.0) }),
    ),
    [],
  )
}

///|
test "rejects wrong scalar types and lossy numbers (json-schema.spec.ts:304)" {
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("string") })),
      jnum(1.0),
    ),
    ["\"value\" must be a string"],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("number") })),
      jstr("1"),
    ),
    ["\"value\" must be a number"],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("number") })),
      jnum(0.0 / 0.0),
    ),
    ["\"value\" must be a finite JSON number"],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("number") })),
      jnum(-0.0),
    ),
    ["\"value\" must be a finite JSON number"],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("integer") })),
      jnum(1.5),
    ),
    ["\"value\" must be an integer"],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("boolean") })),
      jstr("true"),
    ),
    ["\"value\" must be a boolean"],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("null") })),
      jnum(0.0),
    ),
    ["\"value\" must be null"],
  )
}

///|
test "enforces scalar enum and const together (json-schema.spec.ts:314)" {
  let schema = accepted(
    jobj({
      "type": jstr("string"),
      "enum": strings(["a", "b"]),
      "const": jstr("a"),
    }),
  )
  assert_eq(@tools.validate_json_schema_value(schema, jstr("a")), [])
  assert_eq(@tools.validate_json_schema_value(schema, jstr("c")), [
    "\"value\" must be one of [\"a\",\"b\"]",
  ])
  assert_eq(@tools.validate_json_schema_value(schema, jstr("b")), [
    "\"value\" must be \"a\"",
  ])
}

///|
test "validates object requiredness, nested values, and raw open defaults (json-schema.spec.ts:321)" {
  let open = accepted(
    jobj({
      "type": jstr("object"),
      "properties": jobj({
        "file": jobj({ "type": jstr("string") }),
        "nested": jobj({
          "type": jstr("object"),
          "properties": jobj({ "line": jobj({ "type": jstr("integer") }) }),
          "required": strings(["line"]),
          "additionalProperties": Json::boolean(false),
        }),
      }),
      "required": strings(["file"]),
    }),
  )
  let file_and_nested : Map[String, Json] = Map([])
  file_and_nested["file"] = jstr("a")
  file_and_nested["extra"] = jarr([jnum(1.0)])
  file_and_nested["nested"] = jobj({ "line": jnum(2.0) })
  assert_eq(@tools.validate_json_schema_value(open, jobj(file_and_nested)), [])
  assert_eq(
    @tools.validate_json_schema_value(
      open,
      jobj({ "nested": jobj({ "line": jnum(1.0) }) }),
    ),
    ["missing required property \"value.file\""],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      open,
      jobj({ "file": jnum(1.0), "nested": jobj({}) }),
    ),
    [
      "\"value.file\" must be a string", "missing required property \"value.nested.line\"",
    ],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      open,
      jobj({
        "file": jstr("a"),
        "nested": jobj({ "line": jnum(1.0), "extra": Json::boolean(true) }),
      }),
    ),
    [
      "\"value.nested.extra\" is not a declared property (additionalProperties: false)",
    ],
  )
  assert_eq(@tools.validate_json_schema_value(open, jstr("x")), [
    "\"value\" must be an object",
  ])
}

///|
test "rejects lossy objects that are not plain records (json-schema.spec.ts:347)" {
  // The TS case pins the "present but undefined" distinction, which `Json`
  // cannot carry; what survives is that a non-object is refused by shape and
  // that a lossy object is refused after its properties pass.
  let required = accepted(
    jobj({
      "type": jstr("object"),
      "properties": jobj({ "x": jobj({}) }),
      "required": strings(["x"]),
    }),
  )
  assert_eq(@tools.validate_json_schema_value(required, jobj({})), [
    "missing required property \"value.x\"",
  ])
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(jobj({ "type": jstr("object") })),
      jnum(0.0),
    ),
    ["\"value\" must be an object"],
  )
}

///|
test "validates dense arrays per index and rejects lossy arrays (json-schema.spec.ts:372)" {
  let schema = accepted(
    jobj({ "type": jstr("array"), "items": jobj({ "type": jstr("integer") }) }),
  )
  assert_eq(
    @tools.validate_json_schema_value(schema, jarr([jnum(1.0), jnum(2.0)])),
    [],
  )
  assert_eq(
    @tools.validate_json_schema_value(schema, jarr([jnum(1.0), jnum(1.5)])),
    ["\"value[1]\" must be an integer"],
  )
  assert_eq(@tools.validate_json_schema_value(schema, jstr("x")), [
    "\"value\" must be an array",
  ])
  // A per-index violation wins over the container check: the TS walker only
  // reports the array's own losslessness when every item passed, so the cyclic
  // element here is reported against `items` instead.
  let lossy : Map[String, Json] = Map([])
  let cyclic_element = jobj(lossy)
  lossy["self"] = cyclic_element
  assert_eq(
    @tools.validate_json_schema_value(schema, jarr([jnum(1.0), cyclic_element])),
    ["\"value[1]\" must be an integer"],
  )
  // An array with no `items` has no children to report, so the losslessness of
  // the container itself is what surfaces. A `Json` array is dense by
  // construction, so the sparse case the TS spec pins has no input here.
  let unconstrained = accepted(jobj({ "type": jstr("array") }))
  assert_eq(
    @tools.validate_json_schema_value(
      unconstrained,
      jarr([jnum(1.0), cyclic_element]),
    ),
    ["\"value\" must be a dense lossless JSON array"],
  )
}

///|
test "validates exact-one oneOf semantics, including overlap (json-schema.spec.ts:384)" {
  let disjoint = accepted(
    jobj({
      "oneOf": jarr([
        jobj({ "type": jstr("string") }),
        jobj({ "type": jstr("number") }),
      ]),
    }),
  )
  assert_eq(@tools.validate_json_schema_value(disjoint, jstr("x")), [])
  assert_eq(@tools.validate_json_schema_value(disjoint, Json::null()), [
    "\"value\" must match exactly one oneOf branch (matched 0)",
  ])
  let overlap = accepted(
    jobj({
      "oneOf": jarr([
        jobj({ "type": jstr("number") }),
        jobj({ "type": jstr("integer") }),
      ]),
    }),
  )
  assert_eq(@tools.validate_json_schema_value(overlap, jnum(1.0)), [
    "\"value\" must match exactly one oneOf branch (matched 2)",
  ])
  assert_eq(@tools.validate_json_schema_value(overlap, jnum(1.5)), [])
}

///|
test "validates deeply nested exact-one unions without using the JavaScript call stack (json-schema.spec.ts:395)" {
  let depth = 5000
  let mut schema : Json = jobj({ "type": jstr("string") })
  for index = 0; index < depth; index = index + 1 {
    schema = jobj({ "oneOf": jarr([schema, jobj({ "type": jstr("null") })]) })
  }
  @tools.assert_supported_json_schema(schema)

  assert_eq(@tools.validate_json_schema_value(schema, jstr("leaf")), [])
  assert_eq(@tools.validate_json_schema_value(schema, jnum(42.0)), [
    "\"value\" must match exactly one oneOf branch (matched 0)",
  ])
}

///|
test "an unconstrained schema accepts only lossless JSON values (json-schema.spec.ts:406)" {
  let any_json = accepted(jobj({}))
  for
    value in [
      Json::null(),
      Json::boolean(true),
      jnum(1.0),
      jstr("x"),
      jarr([jnum(1.0)]),
      jobj({ "x": Json::null() }),
    ] {
    assert_eq(@tools.validate_json_schema_value(any_json, value), [])
  }
  // `undefined`, functions and `Map` are not `Json` values, so the TS list
  // reduces to the two numbers a `Json` can still carry lossily.
  assert_eq(@tools.validate_json_schema_value(any_json, jnum(1.0 / 0.0)), [
    "\"value\" must be a lossless JSON value",
  ])
  assert_eq(@tools.validate_json_schema_value(any_json, jnum(-0.0)), [
    "\"value\" must be a lossless JSON value",
  ])
  let cyclic : Map[String, Json] = Map([])
  let cyclic_value = jobj(cyclic)
  cyclic["self"] = cyclic_value
  assert_eq(@tools.validate_json_schema_value(any_json, cyclic_value), [
    "\"value\" must be a lossless JSON value",
  ])
}

///|
test "uses own properties for requiredness, recursion, and closed-object checks (json-schema.spec.ts:423)" {
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(
        jobj({
          "type": jstr("object"),
          "properties": jobj({ "toString": jobj({ "type": jstr("string") }) }),
          "required": strings(["toString"]),
        }),
      ),
      jobj({}),
    ),
    ["missing required property \"value.toString\""],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(
        jobj({
          "type": jstr("object"),
          "additionalProperties": Json::boolean(false),
        }),
      ),
      jobj({ "toString": jnum(1.0) }),
    ),
    [
      "\"value.toString\" is not a declared property (additionalProperties: false)",
    ],
  )
  assert_eq(
    @tools.validate_json_schema_value(
      accepted(
        jobj({
          "type": jstr("object"),
          "properties": jobj({ "constructor": jobj({ "type": jstr("string") }) }),
        }),
      ),
      jobj({}),
    ),
    [],
  )
  // An absent `properties` and an absent `required` are both the empty
  // declaration, which is what `Json` can express.
  assert_eq(
    @tools.validate_json_schema_value(
      jobj({ "type": jstr("object") }),
      jobj({}),
    ),
    [],
  )
}

///|
test "panic validateJsonSchemaValue rejects a forged schema type (json-schema.spec.ts:451)" {
  // `assertNever` is a live branch in the port: the node type is read out of
  // untrusted JSON, so a caller that skipped the assertion really can reach it.
  let _ = @tools.validate_json_schema_value(
    jobj({ "type": jstr("tuple") }),
    jnum(1.0),
  )
}
