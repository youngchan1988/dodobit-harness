// Step-time tool admission.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/tools/tests/activation.spec.ts` (upstream
// `9d0c97b9d2`), named with the `it(` line it comes from. The four cases that
// depend on an asynchronous condition or a cancelled step — `:93`, `:104`,
// `:126`, `:141` — are not expressible in the synchronous port and are listed
// in `registry.mbt`'s file header rather than faked here.

///|
/// The step model selection every case resolves under.
/// Source: `activation.spec.ts:14` `TEST_MODEL_SELECTION`.
fn test_model_selection() -> @agent.ModelSelection {
  { provider: "test", model: "test", reasoning_effort: None, }
}

///|
/// The spec's `conditional` tool: counts body invocations, returns `"done"`.
/// Source: `activation.spec.ts:31-35`.
fn conditional_tool(calls : Ref[Int]) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    defer_loading: false,
    name: "conditional",
    description: "A conditional operation.",
    parameters: jobj({}),
    output: text_output(jobj({ "type": jstr("string") })),
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    project_content: None,
    execute: fn(_args, _exec) -> Json raise Error {
      calls.val = calls.val + 1
      Json::string("done")
    },
  })
}

///|
/// One `when` option over a mutable flag.
fn when_flag(enabled : Ref[Bool]) -> @tools.ToolRegistrationOptions {
  @tools.ToolRegistrationOptions::new(when=fn(_context) { enabled.val })
}

///|
/// Resolve the step under the spec's agent and selection.
fn resolve_step(
  runtime : @tools.ToolRuntime[TestService],
  agent : @scope.ScopeKey,
) -> @tools.ResolvedToolSet {
  match runtime.resolve(agent, test_model_selection()) {
    Ok(set) => set
    Err(_) => abort("expected the step to resolve")
  }
}

///|
/// One model-direct call from the spec's agent.
/// Source: `activation.spec.ts:36` `input`.
fn activation_input(agent : @scope.ScopeKey) -> @tools.ToolExecutionInput {
  execute_input("call", "conditional", jobj({}), agent~)
}

///|
test "activates and deactivates a registered tool without allowing historical calls (activation.spec.ts:43)" {
  let (ctx, runtime) = mount()
  let _ = ctx
  let key : @scope.ScopeKey = @scope.ScopeKey::new()
  let calls : Ref[Int] = { val: 0, }
  let enabled : Ref[Bool] = { val: false, }
  let _ = expect_ok(
    runtime.register(conditional_tool(calls), options=when_flag(enabled)),
  )
  let unavailable = resolve_step(runtime, key)
  assert_eq(schema_names(runtime.schemas(scope=key, tool_set=unavailable)), [])

  enabled.val = true
  let input = activation_input(key)
  // A set resolved while disabled never admits the tool later, and a call with
  // no set never runs a conditional registration at all.
  assert_true(
    has_error_info(
      runtime.execute(input, tool_set=unavailable),
      "ToolNotFoundError",
      "UNKNOWN_TOOL",
    ),
  )
  assert_true(
    has_error_info(runtime.execute(input), "ToolNotFoundError", "UNKNOWN_TOOL"),
  )

  let available = resolve_step(runtime, key)
  assert_eq(schema_names(runtime.schemas(scope=key, tool_set=available)), [
    "conditional",
  ])
  assert_false(runtime.execute(input, tool_set=available).is_error())

  enabled.val = false
  let disabled = resolve_step(runtime, key)
  assert_true(
    has_error_info(
      runtime.execute(input, tool_set=disabled),
      "ToolNotFoundError",
      "UNKNOWN_TOOL",
    ),
  )
  assert_eq(calls.val, 1)
}

///|
test "applies a batch admission to the calls its executor runs (activation.spec.ts:61)" {
  let (ctx, runtime) = mount()
  let _ = ctx
  let key : @scope.ScopeKey = @scope.ScopeKey::new()
  let calls : Ref[Int] = { val: 0, }
  let _ = expect_ok(
    runtime.register(
      conditional_tool(calls),
      options=@tools.ToolRegistrationOptions::new(when=fn(_context) { true }),
    ),
  )
  let tool_set = resolve_step(runtime, key)
  let input = activation_input(key)
  // The around-dispatch classifier reads the same admission the dispatch does.
  assert_eq(runtime.execution_mode(input, tool_set~).kind(), "exclusive")
  assert_false(runtime.execute(input, tool_set~).is_error())
  assert_true(
    has_error_info(runtime.execute(input), "ToolNotFoundError", "UNKNOWN_TOOL"),
  )
  assert_eq(calls.val, 1)
}

///|
test "keeps admissions specific to the requesting agent (activation.spec.ts:70)" {
  let (ctx, runtime) = mount()
  let _ = ctx
  let key : @scope.ScopeKey = @scope.ScopeKey::new()
  let calls : Ref[Int] = { val: 0, }
  let _ = expect_ok(
    runtime.register(
      conditional_tool(calls),
      options=@tools.ToolRegistrationOptions::new(when=fn(_context) { true }),
    ),
  )
  let tool_set = resolve_step(runtime, key)
  let other : @scope.ScopeKey = @scope.ScopeKey::new()
  assert_true(
    has_error_info(
      runtime.execute(activation_input(other), tool_set~),
      "ToolNotFoundError",
      "UNKNOWN_TOOL",
    ),
  )
  assert_eq(calls.val, 0)
}

///|
test "applies live restrictions and closes step admission permanently (activation.spec.ts:79)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let calls : Ref[Int] = { val: 0, }
  let _ = expect_ok(
    runtime.register(
      conditional_tool(calls),
      options=@tools.ToolRegistrationOptions::new(when=fn(_context) { true }),
    ),
  )
  let tool_set = resolve_step(runtime, key)
  let input = activation_input(key)
  // A restriction registered after admission takes effect on the next read and
  // its removals are reversed when it is lifted.
  let lift = expect_ok(
    tools_of(scope.ctx()).restrict(
      @tools.ToolRestriction::new(deny=["conditional"]),
    ),
  )
  assert_true(
    has_error_info(
      runtime.execute(input, tool_set~),
      "ToolNotFoundError",
      "UNKNOWN_TOOL",
    ),
  )
  lift()
  assert_false(runtime.execute(input, tool_set~).is_error())

  tool_set.dispose()
  assert_eq(schema_names(runtime.schemas(scope=key, tool_set~)), [])
  assert_true(
    has_error_info(
      runtime.execute(input, tool_set~),
      "ToolNotFoundError",
      "UNKNOWN_TOOL",
    ),
  )
  assert_eq(calls.val, 1)
}

///|
test "does not substitute a same-name registration after admission (activation.spec.ts:115)" {
  let (ctx, runtime) = mount()
  let _ = ctx
  let key : @scope.ScopeKey = @scope.ScopeKey::new()
  let calls : Ref[Int] = { val: 0, }
  let enabled : Ref[Bool] = { val: true, }
  let unregister = expect_ok(
    runtime.register(conditional_tool(calls), options=when_flag(enabled)),
  )
  let old = resolve_step(runtime, key)
  unregister()
  let _ = expect_ok(
    runtime.register(conditional_tool(calls), options=when_flag(enabled)),
  )
  assert_true(
    has_error_info(
      runtime.execute(activation_input(key), tool_set=old),
      "ToolNotFoundError",
      "UNKNOWN_TOOL",
    ),
  )
  assert_false(
    runtime
    .execute(activation_input(key), tool_set=resolve_step(runtime, key))
    .is_error(),
  )
  assert_eq(calls.val, 1)
}

///|
test "reports condition failures without treating them as disabled tools (activation.spec.ts:158)" {
  let (ctx, runtime) = mount()
  let _ = ctx
  let key : @scope.ScopeKey = @scope.ScopeKey::new()
  let calls : Ref[Int] = { val: 0, }
  let _ = expect_ok(
    runtime.register(
      conditional_tool(calls),
      options=@tools.ToolRegistrationOptions::new(when=fn(_context) {
        raise Failure("credential storage unavailable")
      }),
    ),
  )
  match runtime.resolve(key, test_model_selection()) {
    Ok(_) => abort("a raised condition must fail step preparation")
    Err(error) => {
      assert_eq(
        @tools.ToolActivationError::message(error),
        "cannot resolve availability of tool \"conditional\"",
      )
      assert_eq(
        @tools.ToolActivationError::code(error),
        "TOOL_ACTIVATION_FAILED",
      )
      assert_eq(
        @tools.ToolActivationError::cause(error),
        "credential storage unavailable",
      )
    }
  }
  assert_eq(calls.val, 0)
}

///|
test "the resolved set decides the step's declared schemas (index.ts:915)" {
  let (ctx, runtime) = mount()
  let key : @scope.ScopeKey = @scope.ScopeKey::new()
  let calls : Ref[Int] = { val: 0, }
  let enabled : Ref[Bool] = { val: false, }
  let _ = expect_ok(
    runtime.register(conditional_tool(calls), options=when_flag(enabled)),
  )
  let stepped = fn(context : @system_prompt.AssembleContext) {
    expect_ok(prompt_of(ctx).assemble(context~))
  }
  // Without a step provider the assembly declares the registered tool even
  // though its condition says no: registered definitions are inspection, not
  // admission.
  assert_eq(
    schema_names(stepped(@system_prompt.AssembleContext::for_scope(key)).tools),
    ["conditional"],
  )

  let unavailable = resolve_step(runtime, key)
  assert_eq(
    schema_names(
      stepped(
        @system_prompt.AssembleContext::for_scope(key).with_tool_provider(fn() {
          runtime.wire_schemas(scope=key, tool_set=unavailable)
        }),
      ).tools,
    ),
    [],
  )

  enabled.val = true
  let available = resolve_step(runtime, key)
  assert_eq(
    schema_names(
      stepped(
        @system_prompt.AssembleContext::for_scope(key).with_tool_provider(fn() {
          runtime.wire_schemas(scope=key, tool_set=available)
        }),
      ).tools,
    ),
    ["conditional"],
  )
}
