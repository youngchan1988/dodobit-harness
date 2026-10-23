// Blackbox tests for the service handle: how a context reaches the registry,
// and the two placement lookups the registry owns.
//
// These pin the port's stand-in for Cordis's tracker (`vendor/cordis/src/
// service.ts:42-59`), which TS needs because `ctx.systemPrompt` rebinds the
// instance's `ctx` on each read.

///|
test "the service resolves through a descendant context and rebinds to it (index.ts:423)" {
  let (ctx, prompt) = mount()
  assert_eq(prompt.accessor().same_scope(ctx, "systemPrompt"), true)
  let scope = mint_scope(ctx)
  let scoped = prompt_of(scope.ctx())
  // The rebinding is what makes a scoped registration land in that scope.
  assert_eq(scoped.accessor().same_scope(scope.ctx(), "systemPrompt"), true)
  let _ = scoped.section(section_of("scoped", 0.0, "scoped only"))
  assert_false(rendered(prompt).contains("scoped only"))
}

///|
test "an unrelated context resolves no systemPrompt service (index.ts:423)" {
  let bare : @cordis.Context[TestService] = @cordis.Context::new()
  assert_true(
    @system_prompt.SystemPrompt::from_context(bare, unwrap_prompt) is None,
  )
}

///|
test "a context whose systemPrompt value is not a registry reports nothing (index.ts:423)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let _ = ctx.provide(@system_prompt.system_prompt_service, Other)
  assert_true(
    @system_prompt.SystemPrompt::from_context(ctx, unwrap_prompt) is None,
  )
}

///|
test "resolves the centrally owned placements, and nothing for an unknown name (index.ts:471)" {
  let (_ctx, prompt) = mount()
  assert_eq(prompt.get_section_order("HARNESS_IDENTITY"), Some(-1000.0))
  assert_eq(
    prompt.get_section_order("DEPLOYMENT_PERSONA_SUFFIX"),
    Some(10200.0),
  )
  assert_eq(prompt.get_section_order("NOT_A_PLACEMENT"), None)
  assert_eq(prompt.get_context_order("SANDBOX_POLICY"), Some(110.0))
  assert_eq(prompt.get_context_order("NOT_A_PLACEMENT"), None)
}

///|
test "rejects tool parameters that are not lossless JSON (index.ts:590)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.tools(
    schemas_of([
      {
        defer_loading: false,
        name: "bad",
        description: "bad",
        parameters: Json::number(@double.infinity),
      },
    ]),
  )
  assert_eq(
    expect_err(prompt.assemble()),
    "tool \"bad\" parameters are not lossless JSON, so they cannot be detached for one assembly",
  )
}
