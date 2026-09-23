// Blackbox tests for the canonical tool-definition fixture.
//
// `testing.ts` carries no spec of its own, and no document in the source tree
// describes it, so the provenance for every case here is the file itself —
// named with the line it comes from. What the fixture promises is one thing:
// a tool definition whose canonical JSON value is the content array it
// renders, with the ordinary parameter and timeout rules still applied.
//
// The content projection itself is the port's own: `testing.ts:36` and `:39`
// reach it with a structural cast, which a closed `ContentBlock` enum cannot
// express. These cases pin that projection instead, which is the closest
// observable equivalent.

///|
/// One text content block.
fn text_block(text : String) -> @llm.ContentBlock {
  @llm.Text({ text, })
}

///|
/// The fixture under test: echo one text block back as its own content.
fn text_fixture() -> @tools.ToolDefinition raise Error {
  @tools.define_content_tool_fixture({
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
      [text_block(path)]
    },
  })
}

///|
test "the fixture declares the array-of-json output contract (testing.ts:9)" {
  // `CONTENT_VALUE_SCHEMA` is `{ type: 'array', items: { type: 'json' } }`, and
  // the compiler turns the author-only `json` node into an annotation-only
  // schema — so the fixture admits any content array whose items are JSON.
  let tool = text_fixture()
  assert_eq(
    tool.output.schema,
    jobj({ "type": jstr("array"), "items": jobj({}) }),
  )
}

///|
test "the canonical value is the rendered content array (testing.ts:38)" {
  // The fixture's execute returns the content blocks *as* the canonical value,
  // so the value carries one entry per block with its `type` tag.
  let tool = text_fixture()
  assert_eq(
    (tool.execute)(jobj({ "path": jstr("/a") }), run_context()),
    jarr([jobj({ "type": jstr("text"), "text": jstr("/a") })]),
  )
}

///|
test "render reads the canonical value back as content blocks (testing.ts:36)" {
  // The other half of the cast: the projection the fixture declares renders
  // exactly the blocks its body produced.
  let tool = text_fixture()
  let value = (tool.execute)(jobj({ "path": jstr("/a") }), run_context())
  assert_eq((tool.output.render)(jobj({ "path": jstr("/a") }), value), [
    text_block("/a"),
  ])
}

///|
test "every modeled block kind survives the fixture's content projection (testing.ts:36)" {
  // The projection is total over `ContentBlock`, so a fixture that returns one
  // of each kind gets all of them back. Two properties are worth pinning here:
  // `offloaded` and `isError` are optional in the TS wire shape and are written
  // only in the true case, and the nested tool-result content is recursive.
  let blocks : Array[@llm.ContentBlock] = [
    text_block("t"),
    @llm.Reasoning({ text: "r", }),
    @llm.Image({
      attachment: {
        attachment_id: "sha256-1",
        media_type: @llm.Png,
        bytes: 10,
        width: 2,
        height: 3,
        name: Some("a.png"),
      },
      offloaded: true,
    }),
    @llm.File({
      attachment: { attachment_id: "sha256-2", name: "a.txt", bytes: 3, },
    }),
    @llm.ToolCall({ id: @llm.tool_call_id("c1"), name: "t", arguments: "{}", }),
    @llm.ToolResult({
      tool_call_id: @llm.tool_call_id("c1"),
      content: [text_block("inner")],
      is_error: true,
    }),
  ]
  let tool = @tools.define_content_tool_fixture({
    name: "all-kinds",
    description: "every block kind",
    parameters: jobj({}),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { blocks },
  })
  let value = (tool.execute)(jobj({}), run_context())
  assert_eq((tool.output.render)(jobj({}), value), blocks)
}

///|
test "every image media type survives the fixture's content projection (testing.ts:36)" {
  // The projection writes the media type through `image_media_type_name` and
  // reads it back by matching that MIME rendering, so each member needs a turn.
  for media_type in [@llm.Png, @llm.Jpeg, @llm.Webp, @llm.Gif] {
    let blocks : Array[@llm.ContentBlock] = [
      @llm.Image({
        attachment: {
          attachment_id: "sha256-1",
          media_type,
          bytes: 1,
          width: 1,
          height: 1,
          name: None,
        },
        offloaded: false,
      }),
    ]
    let tool = @tools.define_content_tool_fixture({
      name: "media",
      description: "media",
      parameters: jobj({}),
      timeout_ms: None,
      is_concurrency_safe: None,
      present_call: None,
      present_result: None,
      finalize_content: None,
      execute: fn(_args, _exec) { blocks },
    })
    let value = (tool.execute)(jobj({}), run_context())
    assert_eq(
      value,
      jarr([
        jobj({
          "type": jstr("image"),
          "attachment": jobj({
            "attachment_id": jstr("sha256-1"),
            "media_type": jstr(@llm.image_media_type_name(media_type)),
            "bytes": jnum(1.0),
            "width": jnum(1.0),
            "height": jnum(1.0),
          }),
        }),
      ]),
    )
    assert_eq((tool.output.render)(jobj({}), value), blocks)
  }
}

///|
test "render falls back to no content for a value the projection did not produce (testing.ts:36)" {
  // `render` is a total pure function over arbitrary JSON — the registry hands
  // it whatever is in the log on replay — so a shape this projection does not
  // produce yields no blocks rather than a crash.
  let tool = text_fixture()
  for
    value in [
      Json::null(),
      jstr("x"),
      jobj({}),
      jarr([jstr("not a block")]),
      jarr([jobj({ "type": jstr("unknown"), "text": jstr("x") })]),
      jarr([jobj({ "type": jstr("text") })]),
      jarr([jobj({ "type": jstr("tool-result"), "toolCallId": jstr("c1") })]),
    ] {
    assert_eq((tool.output.render)(jobj({}), value), [])
  }
}

///|
test "the fixture keeps defineTool's parameter validation (testing.ts:32)" {
  // `defineContentToolFixture` spreads `options` into `defineTool`, so the
  // invalid-argument rejection is the ordinary one.
  let tool = text_fixture()
  let raised = try {
    let _ = (tool.execute)(jobj({}), run_context())
    None
  } catch {
    @tools.ToolArgsError(violations) => Some(violations)
    _ => abort("expected a ToolArgsError")
  }
  assert_eq(raised, Some(["missing required property \"path\""]))
}

///|
test "the fixture passes its timeout budget through (testing.ts:33)" {
  let tool = @tools.define_content_tool_fixture({
    name: "timed",
    description: "timed",
    parameters: jobj({}),
    timeout_ms: Some(1500),
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { [] },
  })
  assert_eq(tool.timeout_ms, Some(1500))
  assert_eq(text_fixture().timeout_ms, None)
}

///|
test "the fixture closes an empty content array over the array schema (testing.ts:38)" {
  // The body's `[]` becomes the canonical empty array, which the output schema
  // admits and `render` reads back as no blocks.
  let tool = @tools.define_content_tool_fixture({
    name: "empty",
    description: "empty",
    parameters: jobj({}),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_args, _exec) { [] },
  })
  let value = (tool.execute)(jobj({}), run_context())
  assert_eq(value, jarr([]))
  assert_eq((tool.output.render)(jobj({}), value), [])
}
