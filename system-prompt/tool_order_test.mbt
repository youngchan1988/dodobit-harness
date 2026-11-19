// Blackbox tests for the configured tool order and its load-time validation.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/system-prompt/tests/tool-order.spec.ts`,
// named with the line it comes from.

///|
test "exports the rest entry as \"<unlisted-tools>\" (tool-order.spec.ts:23)" {
  assert_eq(@system_prompt.tool_order_rest, "<unlisted-tools>")
}

///|
test "assembles tools in lexicographic name order when no toolOrder is configured (tool-order.spec.ts:27)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.tools(schemas_of([tool("charlie"), tool("alpha")]))
  let _ = prompt.tools(schemas_of([tool("bravo")]))
  assert_eq(tool_names(expect_ok(prompt.assemble())), [
    "alpha", "bravo", "charlie",
  ])
}

///|
test "assembles the same order regardless of provider registration order (tool-order.spec.ts:34)" {
  let (_forward_ctx, forward) = mount()
  let _ = forward.tools(schemas_of([tool("alpha")]))
  let _ = forward.tools(schemas_of([tool("zulu")]))
  let (_backward_ctx, backward) = mount()
  let _ = backward.tools(schemas_of([tool("zulu")]))
  let _ = backward.tools(schemas_of([tool("alpha")]))
  assert_eq(tool_names(expect_ok(forward.assemble())), ["alpha", "zulu"])
  assert_eq(tool_names(expect_ok(backward.assemble())), ["alpha", "zulu"])
}

///|
test "applies a configured toolOrder: listed positions, rest lexicographic (tool-order.spec.ts:45)" {
  let config : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some(["todo_write", @system_prompt.tool_order_rest, "bash"]),
  }
  let (_ctx, prompt) = mount(config~)
  let _ = prompt.tools(
    schemas_of([
      tool("bash"),
      tool("echo_b"),
      tool("todo_write"),
      tool("echo_a"),
    ]),
  )
  assert_eq(tool_names(expect_ok(prompt.assemble())), [
    "todo_write", "echo_a", "echo_b", "bash",
  ])
}

///|
test "rejects the assembly when toolOrder names a tool that is not registered (tool-order.spec.ts:51)" {
  let config : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some([
      "todo_write", "ghost", @system_prompt.tool_order_rest, "wraith",
    ]),
  }
  let (_ctx, prompt) = mount(config~)
  let _ = prompt.tools(schemas_of([tool("bash"), tool("todo_write")]))
  assert_eq(
    expect_err(prompt.assemble()),
    "toolOrder lists unregistered tools \"ghost\", \"wraith\"; known tools: bash, todo_write",
  )
}

///|
test "names the single unregistered tool when no tools are registered at all (tool-order.spec.ts:58)" {
  let config : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some(["ghost", @system_prompt.tool_order_rest]),
  }
  let (_ctx, prompt) = mount(config~)
  assert_eq(
    expect_err(prompt.assemble()),
    "toolOrder lists unregistered tool \"ghost\"; known tools: (none)",
  )
}

///|
test "rejects a provider tool named like the reserved rest entry (tool-order.spec.ts:64)" {
  let (_bare_ctx, bare) = mount()
  let _ = bare.tools(schemas_of([tool(@system_prompt.tool_order_rest)]))
  assert_eq(
    expect_err(bare.assemble()),
    "tool provider returned reserved tool name \"<unlisted-tools>\" (reserved for toolOrder's rest entry)",
  )
  let config : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some([@system_prompt.tool_order_rest]),
  }
  let (_configured_ctx, configured) = mount(config~)
  let _ = configured.tools(schemas_of([tool(@system_prompt.tool_order_rest)]))
  assert_eq(
    expect_err(configured.assemble()),
    "tool provider returned reserved tool name \"<unlisted-tools>\" (reserved for toolOrder's rest entry)",
  )
}

///|
test "keeps collection order between tools that share a name (tool-order.spec.ts:74)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.tools(
    schemas_of([
      tool("dup", description="first"),
      tool("anchor"),
      tool("dup", description="second"),
    ]),
  )
  let assembly = expect_ok(prompt.assemble())
  let descriptions : Array[String] = []
  for entry in assembly.tools {
    descriptions.push(entry.description)
  }
  assert_eq(descriptions, ["anchor", "first", "second"])
}

///|
test "keeps ordered provider declarations outside presentation transforms (tool-order.spec.ts:81)" {
  let (ctx, prompt) = mount()
  let _ = prompt.tools(schemas_of([tool("zulu"), tool("alpha")]))
  let saw_sections : Ref[Int] = { val: -1, }
  let _ = prompt.on_assemble(ctx, fn(assembly, _context, next) {
    // The listener receives a `PromptPresentation`: no `tools` field exists, so
    // it cannot observe or contribute declarations (the type is the assertion
    // `expect(assembly).not.toHaveProperty('tools')` makes in TS).
    saw_sections.val = assembly.sections.length()
    let result = next()
    result.sections.push(assembled("from-listener", "listener text"))
    result
  })
  let assembly = expect_ok(prompt.assemble())
  assert_eq(saw_sections.val, 3)
  // A listener's text transform survives; the tool list is still the
  // provider's canonical order, with nothing appended by the waterfall.
  assert_eq(
    assembly.sections[assembly.sections.length() - 1].name,
    "from-listener",
  )
  assert_eq(tool_names(assembly), ["alpha", "zulu"])
}

///|
test "rejects a toolOrder without the rest entry at load (tool-order.spec.ts:101)" {
  let empty : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some([]),
  }
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  assert_eq(
    expect_err(@system_prompt.SystemPrompt::new(ctx, config=empty)),
    "toolOrder must contain the \"<unlisted-tools>\" rest entry (where unlisted tools are inserted)",
  )
  let listed : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some(["bash", "todo_write"]),
  }
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  assert_eq(
    expect_err(@system_prompt.SystemPrompt::new(ctx, config=listed)),
    "toolOrder must contain the \"<unlisted-tools>\" rest entry (where unlisted tools are inserted)",
  )
}

///|
test "rejects a duplicate tool name or rest entry at load (tool-order.spec.ts:105)" {
  let duplicate : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some(["bash", "bash", @system_prompt.tool_order_rest]),
  }
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  assert_eq(
    expect_err(@system_prompt.SystemPrompt::new(ctx, config=duplicate)),
    "toolOrder lists \"bash\" more than once",
  )
  let doubled_rest : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some([
      @system_prompt.tool_order_rest, "bash", @system_prompt.tool_order_rest,
    ]),
  }
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  assert_eq(
    expect_err(@system_prompt.SystemPrompt::new(ctx, config=doubled_rest)),
    "toolOrder lists \"<unlisted-tools>\" more than once",
  )
}
