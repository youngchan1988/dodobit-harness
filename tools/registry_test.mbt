// Blackbox tests for the tool registry: scoped registration and resolution,
// restrictions, the presentation modes and the prompt contributions they
// generate, and the fail-closed scheduling classifier.
//
// Every case mirrors one in `deepseek-harness/packages/core/tools/tests/`,
// named with the file and line it comes from. The port's form of
// `scope.ctx.tools` is `tools_of(scope.ctx())`: TS rebinds the service's `ctx`
// field on each property read (Cordis's tracker), and `from_context` performs
// that rebinding.
//
// Cases the port cannot carry are not silently dropped: the file header of
// `registry.mbt` and the delivery note list them, and the two inline notes
// below name the ones local to their source.

///|
test "registry notifications stay synchronous (scoped.spec.ts:62)" {
  let (ctx, runtime) = mount()
  let seen : Array[String] = []
  let _ = runtime.on_change(fn() {
    seen.push("changed")
    Ok(())
  })
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  // The notification is an `emit`, not a scheduled callback: by the time the
  // registration returned, every listener has run.
  assert_eq(seen, ["changed"])
  let _ = ctx
}

///|
test "a scoped tool is visible for that scope only (scoped.spec.ts:70)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let scoped = tools_of(scope.ctx())
  let other = mint_scope(ctx)
  let _ = expect_ok(runtime.register(plain_tool("shared")))
  let _ = expect_ok(scoped.register(plain_tool("mine")))

  assert_eq(
    sorted_schema_names(tools_of(scope.ctx()), scope=scope_key(scope)),
    ["mine", "shared"],
  )
  assert_eq(sorted_schema_names(runtime), ["shared"])
  assert_eq(
    sorted_schema_names(tools_of(other.ctx()), scope=scope_key(other)),
    ["shared"],
  )
}

///|
test "scoped shadows global on a name conflict, in either registration order (scoped.spec.ts:87)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let scoped = tools_of(scope.ctx())
  let key = scope_key(scope)
  // scoped-then-global
  let _ = expect_ok(
    scoped.register(plain_tool("bash", description="restricted-bash")),
  )
  let _ = expect_ok(
    runtime.register(plain_tool("bash", description="global-bash")),
  )
  match tools_of(scope.ctx()).get("bash", scope=key) {
    Some(tool) => assert_eq(tool.description, "restricted-bash")
    None => abort("the scoped tool must resolve")
  }
  match runtime.get("bash") {
    Some(tool) => assert_eq(tool.description, "global-bash")
    None => abort("the global tool must resolve")
  }
  // Exactly one 'bash' in the scope's schema view (the shadow, not a double).
  assert_eq(sorted_schema_names(runtime, scope=key), ["bash"])
}

///|
test "a duplicate name is rejected per layer, naming agent.ctx for the global case (scoped.spec.ts:100)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let _ = expect_ok(runtime.register(plain_tool("x")))
  assert_true(
    expect_err(runtime.register(plain_tool("x"))).contains("agent.ctx"),
  )
  let scoped = tools_of(scope.ctx())
  let _ = expect_ok(scoped.register(plain_tool("y")))
  assert_true(
    expect_err(scoped.register(plain_tool("y"))).contains(
      "already registered in this scope",
    ),
  )
}

///|
test "disposing the scope unwinds its registrations and leaves no residue (scoped.spec.ts:109)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let _ = expect_ok(tools_of(scope.ctx()).register(plain_tool("mine")))
  assert_true(runtime.get("mine", scope=key) is Some(_))
  scope.dispose()
  assert_true(runtime.get("mine", scope=key) is None)
  assert_eq(runtime.schemas(scope=key).length(), 0)
}

///|
test "restrict() masks global tools, merges scope-local tools afterward (scoped.spec.ts:121)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let scoped = tools_of(scope.ctx())
  let _ = expect_ok(runtime.register(plain_tool("read")))
  let _ = expect_ok(runtime.register(plain_tool("bash")))
  let _ = expect_ok(scoped.register(plain_tool("capture")))
  let _ = expect_ok(
    scoped.restrict(@tools.ToolRestriction::new(allow=["read"])),
  )

  // The scope-local registration survives the allow-list; the unlisted global
  // is gone.
  assert_eq(sorted_schema_names(runtime, scope=key), ["capture", "read"])
  assert_true(runtime.get("bash", scope=key) is None)
  assert_true(runtime.get("read", scope=key) is Some(_))
  assert_true(runtime.get("capture", scope=key) is Some(_))
  // Other scopes and the global view are untouched.
  assert_eq(sorted_schema_names(runtime), ["bash", "read"])
}

///|
test "restrict() snapshot filters the live global registry, then merges later scope-local tools (scoped.spec.ts:138)" {
  let (ctx, runtime) = mount()
  let denied_scope = mint_scope(ctx)
  let denied = tools_of(denied_scope.ctx())
  let allowed_scope = mint_scope(ctx)
  let allowed = tools_of(allowed_scope.ctx())
  let _ = expect_ok(runtime.register(plain_tool("read")))
  let _ = expect_ok(runtime.register(plain_tool("bash")))
  let _ = expect_ok(denied.restrict(@tools.ToolRestriction::new(deny=["bash"])))
  let _ = expect_ok(
    allowed.restrict(@tools.ToolRestriction::new(allow=["read"])),
  )

  let _ = expect_ok(runtime.register(plain_tool("web")))
  let _ = expect_ok(denied.register(plain_tool("denied-local")))
  let _ = expect_ok(allowed.register(plain_tool("allowed-local")))

  assert_eq(sorted_schema_names(runtime, scope=scope_key(denied_scope)), [
    "denied-local", "read", "web",
  ])
  assert_eq(sorted_schema_names(runtime, scope=scope_key(allowed_scope)), [
    "allowed-local", "read",
  ])
  assert_true(runtime.get("web", scope=scope_key(denied_scope)) is Some(_))
  assert_true(runtime.get("web", scope=scope_key(allowed_scope)) is None)
}

///|
test "multiple restrictions compose by intersection and lift independently (scoped.spec.ts:161)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let scoped = tools_of(scope.ctx())
  for name in ["a", "b", "c"] {
    let _ = expect_ok(runtime.register(plain_tool(name)))
  }
  let lift_allow = expect_ok(
    scoped.restrict(@tools.ToolRestriction::new(allow=["a", "b"])),
  )
  let _ = expect_ok(scoped.restrict(@tools.ToolRestriction::new(deny=["b"])))
  assert_eq(sorted_schema_names(runtime, scope=key), ["a"])
  lift_allow()
  // The deny remains after the allow-list is lifted.
  assert_eq(sorted_schema_names(runtime, scope=key), ["a", "c"])
}

///|
test "restrict() compiles the filter values at registration (scoped.spec.ts:173)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let scoped = tools_of(scope.ctx())
  let _ = expect_ok(runtime.register(plain_tool("a")))
  let _ = expect_ok(runtime.register(plain_tool("b")))
  let deny : Array[String] = ["a"]
  let _ = expect_ok(scoped.restrict(@tools.ToolRestriction::new(deny~)))
  // Mutating the array the caller passed must not change the live filter.
  deny.push("b")
  assert_eq(sorted_schema_names(runtime, scope=key), ["b"])
}

///|
test "restrict() fails loud on an unscoped call, an empty filter, and names it does not inherit (scoped.spec.ts:184)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let scoped = tools_of(scope.ctx())
  let _ = expect_ok(runtime.register(plain_tool("real")))
  let _ = expect_ok(scoped.register(plain_tool("local")))
  assert_true(
    expect_err(runtime.restrict(@tools.ToolRestriction::new(deny=["real"]))).contains(
      "requires a scoped context",
    ),
  )
  assert_true(
    expect_err(scoped.restrict(@tools.ToolRestriction::new())).contains("no-op"),
  )
  // A scope's own registration is exempt from its own filter, so naming it is a
  // caller error rather than a silent no-op.
  assert_true(
    expect_err(scoped.restrict(@tools.ToolRestriction::new(allow=["local"]))).contains(
      "unknown global tool \"local\"",
    ),
  )
  let message = expect_err(
    scoped.restrict(@tools.ToolRestriction::new(allow=["reall"])),
  )
  assert_true(message.contains("unknown global tool \"reall\""))
  assert_true(message.contains("known global tools: real"))
  assert_true(
    expect_err(
      scoped.restrict(@tools.ToolRestriction::new(deny=["ghost", "wraith"])),
    ).contains("unknown global tools \"ghost\", \"wraith\""),
  )

  let (empty_ctx, _empty_runtime) = mount()
  let empty_scope = mint_scope(empty_ctx)
  assert_true(
    expect_err(
      tools_of(empty_scope.ctx()).restrict(
        @tools.ToolRestriction::new(deny=["ghost"]),
      ),
    ).contains("known global tools: (none)"),
  )
}

///|
test "restrict() filters tools a child inherits from an ancestor scope, not only global ones (scoped.spec.ts:215)" {
  let (ctx, runtime) = mount()
  let parent = mint_scope(ctx)
  let parent_tools = tools_of(parent.ctx())
  let _ = expect_ok(parent_tools.register(plain_tool("bash")))
  let _ = expect_ok(parent_tools.register(plain_tool("read")))
  let child = mint_child_scope(ctx, scope_key(parent))
  let child_tools = tools_of(child.ctx())

  assert_eq(sorted_schema_names(runtime, scope=scope_key(child)), [
    "bash", "read",
  ])
  let _ = expect_ok(
    child_tools.restrict(@tools.ToolRestriction::new(deny=["bash"])),
  )

  // Reading the exempt set as "the global layer" left this unfiltered, and the
  // name unrestrictable in the first place.
  assert_eq(sorted_schema_names(runtime, scope=scope_key(child)), ["read"])
  assert_true(runtime.get("bash", scope=scope_key(child)) is None)
  // The ancestor keeps its whole surface: a child's filter is its own.
  assert_eq(sorted_schema_names(runtime, scope=scope_key(parent)), [
    "bash", "read",
  ])
}

///|
test "a child's own registrations stay outside its own filter (scoped.spec.ts:235)" {
  let (ctx, runtime) = mount()
  let parent = mint_scope(ctx)
  let parent_tools = tools_of(parent.ctx())
  let _ = expect_ok(parent_tools.register(plain_tool("bash")))
  let _ = expect_ok(parent_tools.register(plain_tool("read")))
  let child = mint_child_scope(ctx, scope_key(parent))
  let child_tools = tools_of(child.ctx())
  let _ = expect_ok(child_tools.register(plain_tool("report")))

  let _ = expect_ok(
    child_tools.restrict(@tools.ToolRestriction::new(allow=["read"])),
  )

  assert_eq(sorted_schema_names(runtime, scope=scope_key(child)), [
    "read", "report",
  ])
}

///|
test "an ancestor's restriction reaches every scope nested inside it (scoped.spec.ts:252)" {
  let (ctx, runtime) = mount()
  let _ = expect_ok(runtime.register(plain_tool("web")))
  let parent = mint_scope(ctx)
  let _ = expect_ok(tools_of(parent.ctx()).register(plain_tool("bash")))
  let child = mint_child_scope(ctx, scope_key(parent))
  let _ = expect_ok(
    tools_of(parent.ctx()).restrict(@tools.ToolRestriction::new(deny=["web"])),
  )

  assert_eq(sorted_schema_names(runtime, scope=scope_key(child)), ["bash"])
  assert_eq(sorted_schema_names(runtime, scope=scope_key(parent)), ["bash"])
}

///|
test "executionMode returns parallel only for an explicit true classifier (execution-mode.spec.ts:28)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(
    runtime.register(plain_tool("safe", is_concurrency_safe=fn(_args) { true })),
  )
  assert_eq(
    runtime.execution_mode(call_input("safe", jobj({}))),
    @tools.ToolExecutionMode::Parallel,
  )
}

///|
test "executionMode defaults to exclusive for a tool with no classifier (execution-mode.spec.ts:40)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(runtime.register(plain_tool("plain")))
  assert_eq(
    runtime.execution_mode(call_input("plain", jobj({}))),
    @tools.ToolExecutionMode::Exclusive,
  )
}

///|
test "executionMode returns exclusive for an unknown tool (execution-mode.spec.ts:51)" {
  let (_ctx, runtime) = mount()
  assert_eq(
    runtime.execution_mode(call_input("nonexistent", jobj({}))),
    @tools.ToolExecutionMode::Exclusive,
  )
}

///|
test "executionMode returns exclusive when the classifier is false for these args (execution-mode.spec.ts:56)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "rw",
        description: "read or write",
        parameters: jobj({
          "mode": jobj({
            "type": jstr("string"),
            "required": Json::boolean(true),
          }),
        }),
        output: text_output(jobj({ "type": jstr("null") })),
        timeout_ms: None,
        is_concurrency_safe: Some(fn(args) {
          match args {
            Object(fields) =>
              match fields.get("mode") {
                Some(String(value)) => value == "read"
                _ => false
              }
            _ => false
          }
        }),
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) { Json::null() },
      }),
    ),
  )
  assert_eq(
    runtime.execution_mode(call_input("rw", jobj({ "mode": jstr("read") }))),
    @tools.ToolExecutionMode::Parallel,
  )
  assert_eq(
    runtime.execution_mode(call_input("rw", jobj({ "mode": jstr("write") }))),
    @tools.ToolExecutionMode::Exclusive,
  )
}

///|
test "executionMode classifies invalid defineTool arguments as exclusive without throwing (execution-mode.spec.ts:69)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "needs-mode",
        description: "requires mode",
        parameters: jobj({
          "mode": jobj({
            "type": jstr("string"),
            "required": Json::boolean(true),
          }),
        }),
        output: text_output(jobj({ "type": jstr("null") })),
        timeout_ms: None,
        is_concurrency_safe: Some(fn(_args) { true }),
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) { Json::null() },
      }),
    ),
  )
  // The classifier never sees the mismatched arguments: `define_tool`'s soft
  // validation already answered `false`.
  assert_eq(
    runtime.execution_mode(call_input("needs-mode", jobj({}))),
    @tools.ToolExecutionMode::Exclusive,
  )
}

// `execution-mode.spec.ts:81` (a throwing classifier) and `:95` (a truthy
// non-boolean classifier result) have no port: `is_concurrency_safe` is a
// `(Json) -> Bool` closure here, so neither a raised error nor a non-boolean
// value can reach `execution_mode`. The fail-closed outcome survives both:
// `define_tool` answers `false` for arguments the classifier is not allowed to
// see, and `exclusive` is the branch every other path already takes.

///|
test "executionMode sees a tool hidden behind a restriction as unknown (execution-mode.spec.ts:51)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let _ = expect_ok(
    runtime.register(plain_tool("safe", is_concurrency_safe=fn(_args) { true })),
  )
  let _ = expect_ok(
    tools_of(scope.ctx()).restrict(@tools.ToolRestriction::new(deny=["safe"])),
  )
  assert_eq(
    runtime.execution_mode(call_input("safe", jobj({}))),
    @tools.ToolExecutionMode::Parallel,
  )
  let input = @tools.tool_execution_input(
    call_id=@llm.tool_call_id("c1"),
    name="safe",
    arguments=jobj({}),
    agent=scope_key(scope),
  )
  assert_eq(runtime.execution_mode(input), @tools.ToolExecutionMode::Exclusive)
}

///|
test "isConcurrencySafe never reaches the model-facing schemas() projection (execution-mode.spec.ts:124)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(
    runtime.register(plain_tool("safe", is_concurrency_safe=fn(_args) { true })),
  )
  let schemas = runtime.schemas()
  assert_eq(schemas.length(), 1)
  // `ToolSchema` is the allowlist: name, description, parameters, and nothing
  // else, so the classifier and the output declaration cannot be projected.
  assert_eq(schemas[0].name, "safe")
  assert_eq(
    schemas[0].parameters,
    jobj({ "type": jstr("object"), "properties": jobj({}) }),
  )
}

///|
test "preserves deferred loading through registry and prompt schema projection (tools.spec.ts:55)" {
  let (ctx, runtime) = mount()
  let _ = expect_ok(
    runtime.register(plain_tool("deferred", defer_loading=true)),
  )
  let _ = expect_ok(runtime.register(plain_tool("eager")))
  // The wire projection keeps the flag: a schema the model is told to search
  // for is exactly what `deferLoading` tells the provider.
  assert_eq(runtime.schemas()[0].defer_loading, true)
  assert_eq(runtime.schemas()[1].defer_loading, false)
  let assembly = expect_ok(prompt_of(ctx).assemble())
  assert_eq(assembly.tools.length(), 2)
  assert_eq(assembly.tools[0].name, "deferred")
  assert_eq(assembly.tools[0].defer_loading, true)
  assert_eq(assembly.tools[1].defer_loading, false)
}

///|
test "schemas() excludes the timeout budget — it must never reach the model (tools.spec.ts:79)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(
    runtime.register(
      @tools.define_content_tool_fixture({
        name: "timed",
        description: "timed",
        parameters: jobj({}),
        timeout_ms: Some(1500),
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) { [] },
      }),
    ),
  )
  let _ = expect_ok(runtime.register(plain_tool("untimed")))
  let timed = runtime.schemas()[0]
  let untimed = runtime.schemas()[1]
  assert_eq(timed.name, "timed")
  assert_eq(timed.description, "timed")
  assert_eq(timed.parameters, untimed.parameters)
}

///|
test "schemas() detaches parameters, so the registry does not alias a live definition (tools.spec.ts:59)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(
    runtime.register(
      @tools.define_tool({
        defer_loading: false,
        project_content: None,
        name: "echo",
        description: "echo arguments back",
        parameters: jobj({ "text": jobj({ "type": jstr("string") }) }),
        output: text_output(jobj({ "type": jstr("string") })),
        timeout_ms: None,
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_args, _exec) { Json::null() },
      }),
    ),
  )
  let first = runtime.schemas()[0]
  assert_eq(first.name, "echo")
  assert_eq(first.description, "echo arguments back")
  assert_eq(
    first.parameters,
    jobj({
      "type": jstr("object"),
      "properties": jobj({ "text": jobj({ "type": jstr("string") }) }),
    }),
  )
  // `parameters` is recompiled per definition here, so the detach is proved by
  // value: a second read returns an equal, independent value.
  assert_eq(runtime.schemas()[0].parameters, first.parameters)
}

///|
test "register() rejects an unsupported output schema (index.ts:1051)" {
  let (_ctx, runtime) = mount()
  let message = expect_err(
    runtime.register(raw_tool("bad", jobj({ "type": jstr("nonsense") }))),
  )
  assert_true(message.contains("unsupported"))
  assert_true(runtime.get("bad") is None)
}

///|
test "register() rejects a non-positive timeout budget (index.ts:1056)" {
  let (_ctx, runtime) = mount()
  let message = expect_err(
    runtime.register(
      raw_tool("stalled", jobj({ "type": jstr("null") }), timeout_ms=0),
    ),
  )
  assert_eq(
    message, "tool \"stalled\" timeoutMs must be a positive finite number",
  )
  assert_true(runtime.get("stalled") is None)
  // A raw definition with a valid budget still registers, so the guard is the
  // budget and not the raw path.
  let _ = expect_ok(
    runtime.register(
      raw_tool("patient", jobj({ "type": jstr("null") }), timeout_ms=1500),
    ),
  )
  assert_true(runtime.get("patient") is Some(_))
}

///|
test "maxParallelSubCalls resolves at the config boundary (index.ts:775)" {
  assert_eq(@tools.resolve_max_parallel_sub_calls(None), Ok(10))
  assert_eq(@tools.resolve_max_parallel_sub_calls(Some(3)), Ok(3))
  assert_eq(
    @tools.resolve_max_parallel_sub_calls(Some(0)),
    Err("maxParallelSubCalls must be a positive integer"),
  )
  assert_eq(
    @tools.resolve_max_parallel_sub_calls(Some(-1)),
    Err("maxParallelSubCalls must be a positive integer"),
  )
  // The boundary is real: a registry built with a bad cap never mounts.
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let prompt = expect_ok(@system_prompt.SystemPrompt::new(ctx))
  let _ = expect_registered(prompt.register(fn(prompt) { Prompt(prompt) }))
  let message = expect_err(
    @tools.ToolRuntime::new(ctx, prompt_of_ctx, config={
      ..@tools.ToolConfig::new(),
      max_parallel_sub_calls: 0,
    }),
  )
  assert_eq(message, "maxParallelSubCalls must be a positive integer")
}

///|
test "get() returns the registered definition, and none for an unknown name (tools.spec.ts:2495)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  match runtime.get("echo") {
    Some(tool) => assert_eq(tool.name, "echo")
    None => abort("the registered tool must resolve")
  }
  assert_true(runtime.get("nope") is None)
}

///|
test "rejects an unsupported presentation mode in configuration (ptc.spec.ts:176)" {
  // TS accepts a string here and rejects `{ mode: 'both' }` at config
  // construction. MoonBit types the field as the enum, so the removed `both`
  // member has no spelling to reject at runtime: the rejection happens in the
  // compiler, and a value carrying it cannot be built. What remains testable is
  // that the config surface is closed over exactly the two shipped modes and
  // that neither echoes the removed one.
  assert_eq(@tools.ToolPresentationMode::Native.name(), "native")
  assert_eq(@tools.ToolPresentationMode::Ptc.name(), "ptc")
  assert_eq(@tools.ToolConfig::new().mode, @tools.ToolPresentationMode::Native)
  let (ctx, runtime) = mount()
  assert_eq(runtime.mode_for(), @tools.ToolPresentationMode::Native)
  // A native deployment contributes every registered schema and no `run_code`,
  // which is the difference the removed `both` used to blur: `both` offered the
  // transport AND every native schema at once.
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  assert_eq(sorted_schema_names(runtime), ["echo"])
  let assembly = expect_ok(prompt_of(ctx).assemble())
  assert_eq(tool_names(assembly), ["echo"])
}

///|
test "mode 'native' contributes every schema, no run_code, no SDK section, and needs no runtime (ptc.spec.ts:161)" {
  let (ctx, runtime) = mount()
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let assembly = expect_ok(prompt_of(ctx).assemble())
  assert_eq(tool_names(assembly), ["echo"])
  assert_false(section_names(assembly).contains(@tools.sdk_section_name))
  assert_eq(runtime.mode_for(), @tools.ToolPresentationMode::Native)
}

///|
test "mode 'ptc' contributes exactly [run_code] plus the SDK section declaring the other tools (ptc.spec.ts:168)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let assembly = expect_ok(prompt_of(ctx).assemble())
  assert_eq(tool_names(assembly), [@tools.RUN_CODE_NAME])
  let sdk = section_text(assembly, @tools.sdk_section_name)
  assert_true(sdk.contains("declare const tools: {"))
  assert_true(sdk.contains("echo: unknown;"))
  assert_false(sdk.contains("run_code: unknown;"))
}

///|
test "mode 'ptc' states the run_code-only rule BEFORE the per-tool guidance that names each tool (ptc.spec.ts:178)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  // Stand in for a real tool's guidance section, which names its tool without
  // saying how it is reached.
  let _ = expect_ok(
    prompt_of(ctx).section(
      @system_prompt.PromptSection::new(
        "tool:echo",
        prompt_of(ctx).get_section_order("TOOL_READ").unwrap_or(0.0),
        @system_prompt.PromptText::Static("Use the echo tool."),
      ),
    ),
  )

  let assembly = expect_ok(prompt_of(ctx).assemble())
  let names = section_names(assembly)
  assert_true(
    section_text(assembly, @tools.ptc_only_section_name).contains(
      "is the only tool you can call directly",
    ),
  )
  // The rule is worthless after the guidance it qualifies.
  let rule = index_of_name(names, @tools.ptc_only_section_name)
  assert_true(rule < index_of_name(names, "tool:echo"))
  assert_true(rule < index_of_name(names, @tools.sdk_section_name))
}

///|
test "one scope can shadow the default SDK section (ptc.spec.ts:232)" {
  install_stub_renderers()
  let (ctx, _runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  let scope = mint_scope(ctx)
  let _ = expect_ok(tools_of(scope.ctx()).register(plain_tool("echo")))
  tools_of(scope.ctx()).mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(
    prompt_of(scope.ctx()).section(
      @system_prompt.PromptSection::new(
        @tools.sdk_section_name,
        prompt_of(scope.ctx()).get_section_order("TOOLS_SDK").unwrap_or(0.0),
        @system_prompt.PromptText::Static("SCOPED SDK"),
      ),
    ),
  )

  let scoped = assembly_of(ctx, scope=scope_key(scope))
  let global = assembly_of(ctx)
  assert_eq(section_text(scoped, @tools.sdk_section_name), "SCOPED SDK")
  assert_true(
    section_text(global, @tools.sdk_section_name).contains(
      "declare const tools:",
    ),
  )
}

///|
test "the run_code transport stays outside scoped allow-list filtering (ptc.spec.ts:255)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let _ = expect_ok(runtime.register(plain_tool("hidden")))
  let _ = expect_ok(
    tools_of(scope.ctx()).restrict(@tools.ToolRestriction::new(allow=["echo"])),
  )
  // The runtime the scope resolves is the one the deployment mounted.
  let _ = @tools.ToolRuntime::from_context(scope.ctx(), unwrap_tools)
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))

  let assembly = assembly_of(ctx, scope=key)
  assert_eq(tool_names(assembly), [@tools.RUN_CODE_NAME])
  let sdk = section_text(assembly, @tools.sdk_section_name)
  assert_true(sdk.contains("echo: unknown;"))
  assert_false(sdk.contains("hidden:"))
  // The transport is in this scope's visible set — restrictions cannot mask it.
  assert_true(
    tools_of(scope.ctx()).get(@tools.RUN_CODE_NAME, scope=key) is Some(_),
  )
}

///|
test "the run_code transport stays outside scoped deny-list filtering (ptc.spec.ts:281)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let _ = expect_ok(runtime.register(plain_tool("denied")))
  let _ = expect_ok(runtime.register(plain_tool("kept")))
  let _ = expect_ok(
    tools_of(scope.ctx()).restrict(@tools.ToolRestriction::new(deny=["denied"])),
  )

  let assembly = assembly_of(ctx, scope=key)
  assert_eq(tool_names(assembly), [@tools.RUN_CODE_NAME])
  let sdk = section_text(assembly, @tools.sdk_section_name)
  assert_false(sdk.contains("denied:"))
  assert_true(sdk.contains("kept: unknown;"))
}

///|
test "run_code is reserved against scoped shadows and explicit restrictions (ptc.spec.ts:301)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let scope = mint_scope(ctx)
  let scoped = tools_of(scope.ctx())

  let message = expect_err(scoped.register(plain_tool(@tools.RUN_CODE_NAME)))
  assert_true(
    message.contains("reserved for the PTC mode presentation transport"),
  )
  assert_true(
    expect_err(runtime.register(plain_tool(@tools.RUN_CODE_NAME))).contains(
      "reserved for the PTC mode presentation transport",
    ),
  )
  assert_true(
    expect_err(
      scoped.restrict(@tools.ToolRestriction::new(allow=[@tools.RUN_CODE_NAME])),
    ).contains("cannot name reserved PTC mode presentation transport"),
  )
  assert_true(
    expect_err(
      scoped.restrict(@tools.ToolRestriction::new(deny=[@tools.RUN_CODE_NAME])),
    ).contains("cannot name reserved PTC mode presentation transport"),
  )
  let _ = expect_ok(scoped.register(plain_tool("scoped_safe")))
  // One transport, not two: the reserved name is inserted once even though a
  // scoped registration sits beside it.
  let transports : Array[String] = []
  for schema in runtime.schemas(scope=scope_key(scope)) {
    if schema.name == @tools.RUN_CODE_NAME {
      transports.push(schema.name)
    }
  }
  assert_eq(transports.length(), 1)
}

///|
test "run_code stays in the toolOrder universe without becoming a restriction target (ptc.spec.ts:333)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let scope = mint_scope(ctx)
  let key = scope_key(scope)

  // `knownNames` carries the transport, so prompt-order validation counts it;
  // `restrictableNames` does not, so a restriction cannot name it.
  let result = runtime.wire_schemas(scope=key)
  assert_true(result.known_names.unwrap_or([]).contains(@tools.RUN_CODE_NAME))
  assert_true(
    expect_err(
      tools_of(scope.ctx()).restrict(
        @tools.ToolRestriction::new(allow=[@tools.RUN_CODE_NAME]),
      ),
    ).contains("cannot name reserved PTC mode presentation transport"),
  )
}

///|
test "the SDK section is byte-identical across consecutive assemblies of an unchanged tool set (ptc.spec.ts:370)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let first = section_text(
    expect_ok(prompt_of(ctx).assemble()),
    @tools.sdk_section_name,
  )
  let second = section_text(
    expect_ok(prompt_of(ctx).assemble()),
    @tools.sdk_section_name,
  )
  assert_eq(first, second)
  assert_true(first.length() > 0)
}

///|
test "the SDK section is registered with interpolation off (ptc.spec.ts:130)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(
    prompt_of(ctx).variable("model", fn(_context) { Some("actual-model") }),
  )
  let _ = expect_ok(
    runtime.register(
      plain_tool("template", description="Expand {{model}} with {{ model }}."),
    ),
  )

  let assembly = expect_ok(prompt_of(ctx).assemble())
  let prompt = expect_ok(@system_prompt.render_prompt(assembly))
  // The section body is generated code, not a template: its braces stay
  // literal and the registered variable never substitutes into it.
  assert_true(
    section_text(assembly, @tools.sdk_section_name).contains(
      "declare const tools:",
    ),
  )
  assert_false(prompt.contains("actual-model"))
}

///|
test "threads the runtime's program format into the SDK renderer (ptc.spec.ts:505)" {
  // `ts-types.ts` / `py-types.ts` are not ported (see the registry file
  // header), so a `function-body` SDK and a REPL SDK have no text here to
  // compare. What the port does own is the SEAM: the runtime's `programFormat`
  // must reach the renderer, so the module that does render one can switch its
  // output instructions. A renderer that recorded `function-body` for every
  // runtime would silently give REPL models `return`-based instructions.
  install_stub_renderers()
  let seen : Array[@tools.PtcProgramFormat] = []
  @tools.register_sdk_renderer("typescript", fn(schemas, format) {
    seen.push(format)
    stub_sdk_renderer(schemas, format)
  })
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(
    Some(
      @tools.ptc_runtime_seam(
        language="typescript",
        program_format=@tools.PtcProgramFormat::Repl,
      ),
    ),
  )
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let sdk = section_text(
    expect_ok(prompt_of(ctx).assemble()),
    @tools.sdk_section_name,
  )
  // Restore the plain stub before asserting, so a failed expectation cannot
  // leave a recording renderer behind for the cases that follow.
  install_stub_renderers()
  assert_true(sdk.contains("echo: unknown;"))
  assert_eq(seen, [@tools.PtcProgramFormat::Repl])
}

///|
test "a non-native mode with no mounted runtime rejects the assembly (ptc.spec.ts:379)" {
  install_stub_renderers()
  let (ctx, _runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  let message = expect_err(prompt_of(ctx).assemble())
  assert_true(message.contains("requires a PTC runtime"))
}

///|
test "a runtime language with no registered renderer rejects the assembly (ptc.spec.ts:384)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("ruby")))
  let message = expect_err(prompt_of(ctx).assemble())
  assert_true(
    message.contains("no SDK renderer registered for runtime language \"ruby\""),
  )
  // The registered languages are listed, in registration order.
  // The known-language list is the renderer TABLE's membership, and the table
  // is deployment-populated (this stage ships no renderers of its own), so the
  // format is pinned and the shipped pair is required present — a fixed total
  // membership would be an assertion about other tests' registrations.
  assert_true(message.contains("(known: "))
  assert_true(message.contains("\"typescript\""))
  assert_true(message.contains("\"python\""))
}

///|
test "the runtime language is validated before any schema is projected (ptc.spec.ts:384)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("ruby")))
  let result = runtime.wire_schemas()
  assert_eq(result.schemas.length(), 0)
  assert_true(
    result.failure
    .unwrap_or("")
    .contains("no SDK renderer registered for runtime language \"ruby\""),
  )
  let _ = ctx
}

///|
test "toolOrder naming a native tool that mode 'ptc' no longer contributes rejects the assembly (ptc.spec.ts:427)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  let _ = ctx
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  // `wire_schemas` reports `run_code` alone as the contribution, so the prompt
  // registry's own order validator rejects the native name.
  let result = runtime.wire_schemas()
  let names : Array[String] = []
  for schema in result.schemas {
    names.push(schema.name)
  }
  assert_eq(names, [@tools.RUN_CODE_NAME])
  assert_eq(result.known_names, Some([@tools.RUN_CODE_NAME]))
}

///|
test "one agent gets PTC mode while the deployment stays native (ptc.spec.ts:1970)" {
  install_stub_renderers()
  let (ctx, runtime) = mount()
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let scope = mint_scope(ctx)
  let key = scope_key(scope)

  let _ = expect_ok(
    tools_of(scope.ctx()).present_as(@tools.ToolPresentationMode::Ptc),
  )

  let coded = assembly_of(ctx, scope=key)
  assert_eq(tool_names(coded), [@tools.RUN_CODE_NAME])
  assert_true(section_text(coded, @tools.sdk_section_name).contains("echo"))
  // The deployment default is untouched: an agent that declared nothing — and
  // the global view behind it — still sees the native catalog.
  let native = assembly_of(ctx)
  assert_eq(tool_names(native), ["echo"])
  assert_false(section_names(native).contains(@tools.sdk_section_name))
}

///|
test "a STANDING preset scope's mode is inherited down the chain, agents beside it unaffected (ptc.spec.ts:2003)" {
  install_stub_renderers()
  let (ctx, runtime) = mount()
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  // The preset's standing scope declares once; the agent only PARENTS to it.
  let standing = mint_scope(ctx)
  let _ = expect_ok(
    tools_of(standing.ctx()).present_as(@tools.ToolPresentationMode::Ptc),
  )
  let joined = mint_child_scope(ctx, scope_key(standing))
  let loner = mint_scope(ctx)

  assert_true(
    runtime.get(@tools.RUN_CODE_NAME, scope=scope_key(joined)) is Some(_),
  )
  let coded = assembly_of(ctx, scope=scope_key(joined))
  assert_eq(tool_names(coded), [@tools.RUN_CODE_NAME])
  // A sibling that never parented stays native, as does the global view.
  assert_true(runtime.get(@tools.RUN_CODE_NAME, scope=scope_key(loner)) is None)
  let native = assembly_of(ctx, scope=scope_key(loner))
  assert_eq(tool_names(native), ["echo"])
}

///|
test "the collapse predicate reads the scope's own mode, not the deployment default (ptc.spec.ts:2003)" {
  install_stub_renderers()
  let (ctx, runtime) = mount()
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let standing = mint_scope(ctx)
  let _ = expect_ok(
    tools_of(standing.ctx()).present_as(@tools.ToolPresentationMode::Ptc),
  )
  let joined = mint_child_scope(ctx, scope_key(standing))

  let key = scope_key(joined)
  // Announced surface and callable surface must agree for THIS agent, whose
  // mode is its own rather than the deployment's. A model-direct call under
  // `ptc` may only name the transport.
  assert_true(runtime.resolve_execution("echo", scope=key, false) is None)
  assert_true(runtime.resolve_execution("echo", scope=key, true) is Some(_))
  assert_true(runtime.get("echo", scope=key) is Some(_))
}

///|
test "run_code stays out of a native agent's dispatch table (ptc.spec.ts:2059)" {
  install_stub_renderers()
  let (ctx, runtime) = mount()
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let coded = mint_scope(ctx)
  let plain = mint_scope(ctx)
  let _ = expect_ok(
    tools_of(coded.ctx()).present_as(@tools.ToolPresentationMode::Ptc),
  )

  // Not merely hidden from the prompt: the transport one agent presents must
  // not be resolvable by another that never presented it.
  assert_true(
    runtime.get(@tools.RUN_CODE_NAME, scope=scope_key(coded)) is Some(_),
  )
  assert_true(runtime.get(@tools.RUN_CODE_NAME, scope=scope_key(plain)) is None)
  assert_true(runtime.get(@tools.RUN_CODE_NAME) is None)
}

///|
test "an agent can opt out of a PTC mode deployment (ptc.spec.ts:2074)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let scope = mint_scope(ctx)

  let _ = expect_ok(
    tools_of(scope.ctx()).present_as(@tools.ToolPresentationMode::Native),
  )

  let assembly = assembly_of(ctx, scope=scope_key(scope))
  assert_eq(tool_names(assembly), ["echo"])
  // The deployment's global section still reaches this scope; rendering it
  // empty is what keeps the opted-out agent's prompt free of an SDK.
  assert_eq(section_text(assembly, @tools.sdk_section_name), "")
}

///|
test "the deployment default is restored when the agent unloads (ptc.spec.ts:2088)" {
  install_stub_renderers()
  let (ctx, runtime) = mount()
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let dispose = expect_ok(
    tools_of(scope.ctx()).present_as(@tools.ToolPresentationMode::Ptc),
  )
  assert_eq(tool_names(assembly_of(ctx, scope=key)), [@tools.RUN_CODE_NAME])

  dispose()

  let assembly = assembly_of(ctx, scope=key)
  assert_eq(tool_names(assembly), ["echo"])
  assert_false(section_names(assembly).contains(@tools.sdk_section_name))
  assert_eq(
    tools_of(scope.ctx()).mode_for(scope=key),
    @tools.ToolPresentationMode::Native,
  )
}

///|
test "a second declaration for the same agent is refused (ptc.spec.ts:2100)" {
  install_stub_renderers()
  let (ctx, _runtime) = mount()
  let scope = mint_scope(ctx)
  let _ = expect_ok(
    tools_of(scope.ctx()).present_as(@tools.ToolPresentationMode::Ptc),
  )
  // Two answers to "which form does the model see" is a contradiction, and
  // silently keeping either one would make the composition unreadable.
  assert_eq(
    expect_err(
      tools_of(scope.ctx()).present_as(@tools.ToolPresentationMode::Native),
    ),
    "tools.presentAs(\"native\") conflicts with \"ptc\" already declared for this scope; one composition selects one presentation",
  )
}

///|
test "an unscoped declaration is refused (ptc.spec.ts:2110)" {
  let (_ctx, runtime) = mount()
  assert_true(
    expect_err(runtime.present_as(@tools.ToolPresentationMode::Ptc)).contains(
      "requires a scoped context",
    ),
  )
}

///|
test "run_code is reserved even where no agent presents it (ptc.spec.ts:2117)" {
  let (_ctx, runtime) = mount()
  // The name must stay free under a native deployment too: an agent preset
  // mounting later would otherwise collide with whatever took it.
  assert_true(
    expect_err(runtime.register(plain_tool(@tools.RUN_CODE_NAME))).contains(
      "is reserved",
    ),
  )
}

///|
test "the missing runtime is reported against the agent's own mode (ptc.spec.ts:2125)" {
  install_stub_renderers()
  let (ctx, _runtime) = mount()
  let scope = mint_scope(ctx)
  let _ = expect_ok(
    tools_of(scope.ctx()).present_as(@tools.ToolPresentationMode::Ptc),
  )
  let message = expect_err(
    prompt_of(ctx).assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  assert_true(message.contains("mode \"ptc\" requires a PTC runtime"))
}

///|
test "a change listener that rejects fails the registration that emitted it (index.ts:815)" {
  let (_ctx, runtime) = mount()
  let _ = runtime.on_change(fn() { Err("the change was refused") })
  assert_eq(
    expect_err(runtime.register(plain_tool("refused"))),
    "the change was refused",
  )
  assert_true(runtime.get("refused") is None)
}

///|
test "the caller's call description is never mutated by the registry (execution-signal-types.spec.ts:12)" {
  let (_ctx, runtime) = mount()
  let _ = expect_ok(
    runtime.register(plain_tool("safe", is_concurrency_safe=fn(_args) { true })),
  )
  let arguments = jobj({ "anything": jnum(1.0) })
  let input = @tools.tool_execution_input(
    call_id=@llm.tool_call_id("c1"),
    name="safe",
    arguments~,
  )
  let mode = runtime.execution_mode(input)
  assert_eq(mode, @tools.ToolExecutionMode::Parallel)
  // Every view the classifier reads is a value: the input the caller handed in
  // is unchanged, and `ToolExecutionInput` carries no cancellation signal to
  // replace (see the registry file header).
  assert_eq(input.arguments, jobj({ "anything": jnum(1.0) }))
  assert_eq(input.name, "safe")
  assert_true(input.parent is None)
  let rebuilt = @tools.tool_execution_input(
    call_id=@llm.tool_call_id("c1"),
    name="safe",
    arguments~,
  )
  assert_eq(rebuilt.name, input.name)
  assert_eq(rebuilt.arguments, input.arguments)
  assert_eq(rebuilt.call_id, input.call_id)
  assert_true(rebuilt.parent is None)
}

///|
test "the token minted per call is distinct (index.ts:302)" {
  let (_ctx, runtime) = mount()
  let first = runtime.mint_token()
  let second = runtime.mint_token()
  assert_false(first.value == second.value)
  assert_false(first.value == runtime.mint_token().value)
  // Two views of one registry mint from the same sequence: the counter lives in
  // the shared state, so neither can hand out the other's token.
  let scope = mint_scope(_ctx)
  let scoped = tools_of(scope.ctx())
  assert_false(first.value == scoped.mint_token().value)
}

///|
/// Where `name` sits in an array, aborting when absent.
fn index_of_name(names : Array[String], name : String) -> Int {
  for index, candidate in names {
    if candidate == name {
      return index
    }
  }
  abort("the assembly must carry that section")
}

///|
test "the tools service resolves by value, not by name alone (cordis/context_test.mbt:30)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let _ = ctx.set(@tools.tools_service, Other)
  assert_true(@tools.ToolRuntime::from_context(ctx, unwrap_tools) is None)
  assert_true(prompt_of_ctx(ctx) is None)
}

///|
test "every presentation mode round-trips its config spelling (index.ts:653)" {
  assert_eq(@tools.ToolPresentationMode::Native.name(), "native")
  assert_eq(@tools.ToolPresentationMode::Ptc.name(), "ptc")
}

///|
test "every scheduling mode round-trips its wire tag (index.ts:341)" {
  assert_eq(@tools.ToolExecutionMode::Parallel.kind(), "parallel")
  assert_eq(@tools.ToolExecutionMode::Exclusive.kind(), "exclusive")
}

///|
test "an execution reads back as the caller description it was built from (index.ts:376)" {
  let token = @tools.tool_execution_token("t1")
  let exec : @tools.ToolExecution = {
    call_id: @llm.tool_call_id("c1"),
    root_call_id: @llm.tool_call_id("c9"),
    name: "x",
    schema: None,
    arguments: jobj({ "a": jnum(1.0) }),
    agent: None,
    parent: Some(token),
    token,
  }
  let input = exec.input()
  assert_eq(input.call_id, @llm.tool_call_id("c1"))
  assert_eq(input.root_call_id, Some(@llm.tool_call_id("c9")))
  assert_eq(input.name, "x")
  assert_eq(input.arguments, jobj({ "a": jnum(1.0) }))
  assert_eq(input.parent, Some(token))
}

///|
test "the resolved handle carries the context it was read through (index.ts:789)" {
  let (ctx, runtime) = mount()
  let scope = mint_scope(ctx)
  let scoped = tools_of(scope.ctx())
  assert_true(@scope.scope_of(runtime.accessor()) is None)
  assert_eq(@scope.scope_of(scoped.accessor()), Some(scope_key(scope)))
}

///|
test "a service under the tools name that is not a registry reads as absent (index.ts:789)" {
  let (ctx, _runtime) = mount()
  assert_true(
    @tools.ToolRuntime::from_context(ctx, fn(_service) { None }) is None,
  )
}

///|
test "the run_code transport delegates to the installed dispatch seam (ptc.spec.ts:168)" {
  install_stub_renderers()
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  // No bridge yet: the body reports the missing half rather than inventing an
  // outcome.
  match runtime.get(@tools.RUN_CODE_NAME) {
    None => abort("the transport must resolve under ptc")
    Some(transport) => {
      let message = try {
        let _ = (transport.execute)(jobj({}), run_context())
        "no error"
      } catch {
        error => @llm.error_chain(error)
      }
      assert_true(message.contains("dispatch bridge is not mounted"))
    }
  }
  runtime.install_ptc_dispatch(
    @tools.ptc_dispatch_seam(fn(args, _exec) { args }),
  )
  // Installing a bridge rebuilds the transport, so the definition that is read
  // next runs the seam.
  match runtime.get(@tools.RUN_CODE_NAME) {
    None => abort("the transport must resolve under ptc")
    Some(transport) =>
      assert_eq(
        (transport.execute)(
          jobj({ "program": jstr("return 1") }),
          run_context(),
        ),
        jobj({ "program": jstr("return 1") }),
      )
  }
  let _ = ctx
}

///|
test "the transport is not dispatchable outside a non-native scope (ptc.spec.ts:2059)" {
  install_stub_renderers()
  let (_ctx, runtime) = mount()
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  // Native mode: no transport is minted at all, so nothing stale can be
  // dispatched after a mode change.
  assert_true(runtime.get(@tools.RUN_CODE_NAME) is None)
}

///|
test "a refused section registration unwinds the presentation it was part of (ptc.spec.ts:2100)" {
  install_stub_renderers()
  let (ctx, runtime) = mount()
  runtime.mount_ptc_runtime(Some(runtime_seam("typescript")))
  let _ = expect_ok(runtime.register(plain_tool("echo")))
  let scope = mint_scope(ctx)
  let key = scope_key(scope)
  let scoped_prompt = prompt_of(scope.ctx())
  // Refuse the SECOND section the composite registers, so its first section and
  // the declared mode must both unwind. A duplicate name no longer refuses a
  // section (the latest same-name registration supersedes it), so the rollback
  // is driven by the change notification instead.
  let registrations : Ref[Int] = { val: 0, }
  let _ = scoped_prompt.on_change(fn() {
    registrations.val = registrations.val + 1
    if registrations.val >= 2 {
      Err("section registration refused")
    } else {
      Ok(())
    }
  })
  let message = expect_err(
    tools_of(scope.ctx()).present_as(@tools.ToolPresentationMode::Ptc),
  )
  assert_true(message.contains("section registration refused"))
  assert_eq(
    tools_of(scope.ctx()).mode_for(scope=key),
    @tools.ToolPresentationMode::Native,
  )
  let assembly = assembly_of(ctx, scope=key)
  assert_eq(tool_names(assembly), ["echo"])
  assert_eq(section_text(assembly, @tools.sdk_section_name), "")
  assert_eq(section_text(assembly, @tools.ptc_only_section_name), "")
}

///|
test "a renderer for a language the run_code flavor table does not know rejects the assembly (ptc.spec.ts:384)" {
  let (ctx, runtime) = mount(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.ToolPresentationMode::Ptc,
  })
  // The renderer table is open by design — this stage ships no renderers, so a
  // deployment supplies them — while `run_code`'s flavor table is pinned to
  // `PtcSdkLanguage`. A language on the first table but not the second is
  // therefore reachable, and it is the one state where the reserved transport
  // cannot be built at all.
  @tools.register_sdk_renderer("ruby", stub_sdk_renderer)
  runtime.mount_ptc_runtime(Some(runtime_seam("ruby")))

  // The view cannot carry a transport, and says why.
  assert_true(runtime.get(@tools.RUN_CODE_NAME) is None)
  let result = runtime.wire_schemas()
  assert_eq(result.schemas.length(), 0)
  assert_true(
    result.failure
    .unwrap_or("")
    .contains(
      "no run_code schema flavor registered for runtime language \"ruby\"",
    ),
  )
  // The assembly REJECTS. Without the view's failure being reported, `ptc` mode
  // would assemble a prompt whose schema list is empty while `tools:ptc-only`
  // still stated the run_code-only rule — a self-contradicting prompt that no
  // tool can satisfy, reported as success.
  let message = expect_err(prompt_of(ctx).assemble())
  assert_true(
    message.contains(
      "no run_code schema flavor registered for runtime language \"ruby\"",
    ),
  )
}
