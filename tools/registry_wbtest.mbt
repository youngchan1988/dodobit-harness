// Whitebox tests for the registry's internals: the layer traversal `view`
// performs, the compiled restriction, the change fan-out, and the mutable state
// `at` shares. Each case pins an invariant the blackbox suite observes only
// through a resolved view.

///|
/// The host value type for the whitebox mount.
enum WbService {
  WbPrompt(@system_prompt.SystemPrompt[WbService])
  WbTools(ToolRuntime[WbService])
}

///|
/// Unwrap a registration the test expects to succeed.
fn[V] wb_ok(result : Result[V, String]) -> V {
  match result {
    Ok(value) => value
    Err(message) => {
      println("unexpected rejection: \{message}")
      abort("expected the call to succeed")
    }
  }
}

///|
/// Unwrap a service registration the test expects to succeed.
fn wb_registered(
  result : Result[@cordis.Disposable, @cordis.RegistryError],
) -> @cordis.Disposable {
  match result {
    Ok(dispose) => dispose
    Err(_) => abort("expected the service to register")
  }
}

///|
/// One layer's tools table as `(name, description)` pairs, in insertion order.
fn wb_names(layer : ToolLayer) -> Array[String] {
  let names : Array[String] = []
  for entry in layer.tools.entries().to_array() {
    names.push(entry.0)
  }
  names
}

///|
/// One object-parameter tool.
fn wb_tool(name : String) -> ToolDefinition {
  {
    name,
    description: name,
    parameters: Json::object({
      "type": Json::string("object"),
      "properties": Json::object({}),
    }),
    // `deferLoading?: true` is absent, which is `false` on this projection.
    defer_loading: false,
    output: {
      // `register` validates the output schema, so the fixture declares a
      // supported one. Source: `index.ts:1051` `assertSupportedJsonSchema`.
      schema: Json::object({ "type": Json::string("null") }),
      render: fn(_args, _value) { [] },
      presentation_meta: None,
    },
    project_content: None,
    finalize_content: None,
    execute: fn(_args, _exec) { Json::null() },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
  }
}

///|
test "a compiled restriction intersects every filter on its layer (index.ts:740)" {
  let layer = ToolLayer::new(None)
  let _ = layer.restrictions.append(compile_restriction(Some(["a", "b"]), None))
  let _ = layer.restrictions.append(compile_restriction(None, Some(["b"])))
  // The allow-list admits `a` and `b`; the deny-list removes `b`; the
  // intersection is `a`, and it has to hold for every filter on the layer.
  assert_true(layer.admits("a"))
  assert_false(layer.admits("b"))
  assert_false(layer.admits("c"))
}

///|
test "a compiled restriction snapshots the caller's name lists (index.ts:1095)" {
  let allow : Array[String] = ["a"]
  let deny : Array[String] = ["b"]
  let compiled = compile_restriction(Some(allow), Some(deny))
  allow.push("c")
  deny.push("d")
  // The set is built at registration in TS; the port's snapshot is what makes
  // a later push on the caller's array unable to change a live filter.
  assert_true(compiled.admits("a"))
  assert_false(compiled.admits("c"))
  assert_false(compiled.admits("d"))
  // The caller's array did change, so the two answers really are different
  // filters and not one shared list.
  let later = compile_restriction(Some(allow), Some(deny))
  assert_true(later.admits("c"))
  assert_false(later.admits("d"))
}

///|
test "a layer is empty only when tools, filters, guards and the declared mode are all absent (index.ts:734)" {
  let layer = ToolLayer::new(None)
  assert_true(@scope.ScopeLayer::is_empty(layer))
  let dispose = match
    layer.tools.insert("x", { definition: wb_tool("x"), when: None, id: 0, }) {
    Ok(dispose) => dispose
    Err(_) => abort("a fresh layer admits a name")
  }
  assert_false(@scope.ScopeLayer::is_empty(layer))
  dispose()
  assert_true(@scope.ScopeLayer::is_empty(layer))
  // The declared mode is part of the aggregate: a layer that holds nothing but
  // a presentation is still contributing.
  layer.declared_mode = Some(Ptc)
  assert_false(@scope.ScopeLayer::is_empty(layer))
  layer.declared_mode = None
  assert_true(@scope.ScopeLayer::is_empty(layer))
}

///|
test "a layer's guard chain is first-denial-wins and cannot re-allow (index.ts:748)" {
  let layer = ToolLayer::new(None)
  let seen : Array[String] = []
  let _ = layer.guards.append(fn(_exec) {
    seen.push("abstain")
    None
  })
  let _ = layer.guards.append(fn(_exec) {
    seen.push("deny")
    Some(tool_guard_denial("denied by the second guard"))
  })
  let _ = layer.guards.append(fn(_exec) {
    seen.push("never reached")
    None
  })
  let exec : ToolExecution = {
    call_id: @llm.tool_call_id("c1"),
    root_call_id: @llm.tool_call_id("c1"),
    name: "x",
    schema: None,
    arguments: Json::null(),
    agent: None,
    parent: None,
    token: tool_execution_token("t1"),
  }
  assert_eq(
    layer.guard_reason(exec),
    Some(tool_guard_denial("denied by the second guard")),
  )
  // A later guard never runs once one denied: no guard can turn a denial back
  // into permission.
  assert_eq(seen, ["abstain", "deny"])
}

///|
test "the change fan-out stops at the first rejection and dispenses per registration (index.ts:815)" {
  let bus = ToolChangeBus::new()
  let seen : Array[String] = []
  let _ = bus.on(fn() {
    seen.push("first")
    Ok(())
  })
  let drop_second = bus.on(fn() {
    seen.push("second")
    Err("refused")
  })
  let _ = bus.on(fn() {
    seen.push("third")
    Ok(())
  })
  assert_eq(bus.emit(), Err("refused"))
  assert_eq(seen, ["first", "second"])
  drop_second()
  // The disposer names its own registration: the survivors still run, and the
  // refusing one no longer does.
  seen.clear()
  assert_eq(bus.emit(), Ok(()))
  assert_eq(seen, ["first", "third"])
}

///|
test "the global layer's own guard runs before any scope layer's (index.ts:1125)" {
  let global = ToolLayer::new(None)
  let _ = global.guards.append(fn(_exec) {
    Some(tool_guard_denial("global denial"))
  })
  let scoped = ToolLayer::new(Some(@scope.ScopeKey::new()))
  let _ = scoped.guards.append(fn(_exec) {
    Some(tool_guard_denial("scoped denial"))
  })
  let exec : ToolExecution = {
    call_id: @llm.tool_call_id("c1"),
    root_call_id: @llm.tool_call_id("c1"),
    name: "x",
    schema: None,
    arguments: Json::null(),
    agent: None,
    parent: None,
    token: tool_execution_token("t2"),
  }
  assert_eq(global.guard_reason(exec), Some(tool_guard_denial("global denial")))
  assert_eq(scoped.guard_reason(exec), Some(tool_guard_denial("scoped denial")))
}

///|
test "requirePtcRuntime names the mode, then the missing renderer (index.ts:1026)" {
  let ctx : @cordis.Context[WbService] = @cordis.Context::new()
  let prompt = wb_ok(@system_prompt.SystemPrompt::new(ctx))
  let _ = wb_registered(prompt.register(fn(prompt) { WbPrompt(prompt) }))
  let runtime = wb_ok(
    ToolRuntime::new(ctx, fn(ctx) {
      @system_prompt.SystemPrompt::from_context(ctx, fn(service) {
        match service {
          WbPrompt(prompt) => Some(prompt)
          WbTools(_) => None
        }
      })
    }),
  )
  let _ = wb_registered(
    runtime.register_service(fn(runtime) { WbTools(runtime) }),
  )
  // No runtime mounted: the deployment default is native, so nothing rejects
  // until a non-native mode asks.
  assert_eq(runtime.mode_for(), Native)
  // Upstream 0.2.1 removed the `both` member, so the mode this rejection can
  // still name is `ptc`.
  assert_eq(
    wb_err(runtime.require_ptc_runtime(Ptc)),
    "dsh-tools: mode \"ptc\" requires a PTC runtime — load a ctx.ptcRuntime implementation (e.g. @deepseek-ai/dsh-ptc-runtime-node) or set tools mode to \"native\"",
  )
  runtime.mount_ptc_runtime(Some(ptc_runtime_seam(language="ruby")))
  // The known-language list is the renderer table's membership, which is
  // process-global and deployment-populated, so the FORMAT is pinned and the
  // entries this test registers are required present.
  assert_true(
    wb_err(runtime.require_ptc_runtime(Ptc)).contains(
      "no SDK renderer registered for runtime language \"ruby\" (known: ",
    ),
  )
  register_sdk_renderer("python", fn(_schemas, _format) { "py" })
  assert_true(wb_err(runtime.require_ptc_runtime(Ptc)).contains("\"python\""))
}

///|
/// The rejection message of one refused PTC runtime resolution.
fn wb_err(result : Result[PtcRuntimeSeam, String]) -> String {
  match result {
    Err(message) => message
    Ok(_) => abort("expected the runtime resolution to be rejected")
  }
}

///|
test "view keeps the exact scope's own registrations out of the inherited set (index.ts:1152)" {
  let ctx : @cordis.Context[WbService] = @cordis.Context::new()
  let prompt = wb_ok(@system_prompt.SystemPrompt::new(ctx))
  let _ = wb_registered(prompt.register(fn(prompt) { WbPrompt(prompt) }))
  let runtime = wb_ok(
    ToolRuntime::new(ctx, fn(ctx) {
      @system_prompt.SystemPrompt::from_context(ctx, fn(service) {
        match service {
          WbPrompt(prompt) => Some(prompt)
          WbTools(_) => None
        }
      })
    }),
  )
  let _ = wb_registered(
    runtime.register_service(fn(runtime) { WbTools(runtime) }),
  )
  let _ = wb_ok(runtime.register(wb_tool("global")))
  let scope = match @scope.create_scope(ctx, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_) => abort("expected the scope to mount")
  }
  let key = match @scope.scope_of(scope.ctx()) {
    Some(key) => key
    None => abort("a minted scope carries its key")
  }
  let scoped = ToolRuntime::from_context(scope.ctx(), fn(service) {
    match service {
      WbTools(runtime) => Some(runtime)
      WbPrompt(_) => None
    }
  })
  let scoped = match scoped {
    Some(runtime) => runtime
    None => abort("the scope resolves the tools service")
  }
  let _ = wb_ok(scoped.register(wb_tool("mine")))

  let view = runtime.view(scope=key)
  // `knownNames` keeps both, because prompt-order validation counts the scope's
  // own registrations too; `restrictableNames` keeps only the inherited one,
  // because a scope's own tools are exempt from its own filter.
  assert_eq(view.known_names, ["global", "mine"])
  assert_eq(view.restrictable_names, ["global"])
  assert_eq(wb_names_of(view.visible), ["global", "mine"])
  // The scope's own layer, peeked directly, holds exactly its own registration.
  match runtime.layers.peek(Some(key)) {
    Some(layer) => assert_eq(wb_names(layer), ["mine"])
    None => abort("the scope registered a tool, so its layer exists")
  }
}

///|
/// One visible map's names, in insertion order.
fn wb_names_of(visible : Map[String, ToolDefinition]) -> Array[String] {
  let names : Array[String] = []
  for entry in visible {
    names.push(entry.0)
  }
  names
}

///|
test "modeFor reads the nearest declaring scope on the chain (index.ts:902)" {
  let ctx : @cordis.Context[WbService] = @cordis.Context::new()
  let prompt = wb_ok(@system_prompt.SystemPrompt::new(ctx))
  let _ = wb_registered(prompt.register(fn(prompt) { WbPrompt(prompt) }))
  let runtime = wb_ok(
    ToolRuntime::new(ctx, fn(ctx) {
      @system_prompt.SystemPrompt::from_context(ctx, fn(service) {
        match service {
          WbPrompt(prompt) => Some(prompt)
          WbTools(_) => None
        }
      })
    }),
  )
  let _ = wb_registered(
    runtime.register_service(fn(runtime) { WbTools(runtime) }),
  )
  let wb_tools_of = fn(ctx : @cordis.Context[WbService]) {
    match
      ToolRuntime::from_context(ctx, fn(service) {
        match service {
          WbTools(runtime) => Some(runtime)
          WbPrompt(_) => None
        }
      }) {
      Some(runtime) => runtime
      None => abort("the scope resolves the tools service")
    }
  }
  let preset = match @scope.create_scope(ctx, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_) => abort("expected the preset scope to mount")
  }
  let preset_key = match @scope.scope_of(preset.ctx()) {
    Some(key) => key
    None => abort("a minted scope carries its key")
  }
  let _ = wb_ok(wb_tools_of(preset.ctx()).present_as(Ptc))
  let agent = match
    @scope.create_scope(ctx, @scope.ScopeKey::new(), parent=preset_key) {
    Ok(scope) => scope
    Err(_) => abort("expected the agent scope to mount")
  }
  let agent_key = match @scope.scope_of(agent.ctx()) {
    Some(key) => key
    None => abort("a minted scope carries its key")
  }
  let sibling = match @scope.create_scope(ctx, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_) => abort("expected the sibling scope to mount")
  }
  let sibling_key = match @scope.scope_of(sibling.ctx()) {
    Some(key) => key
    None => abort("a minted scope carries its key")
  }

  // A preset's standing declaration covers every agent joined under it, the
  // deployment default covers everything else, and a nearer scope's own
  // declaration would win over the ancestor's.
  assert_eq(runtime.mode_for(scope=agent_key), Ptc)
  assert_eq(runtime.mode_for(scope=sibling_key), Native)
  assert_eq(runtime.mode_for(), Native)
  let _ = wb_ok(wb_tools_of(agent.ctx()).present_as(Native))
  assert_eq(runtime.mode_for(scope=agent_key), Native)
}

///|
test "every view of one registry shares its mutable state (index.ts:789)" {
  let ctx : @cordis.Context[WbService] = @cordis.Context::new()
  let prompt = wb_ok(@system_prompt.SystemPrompt::new(ctx))
  let _ = wb_registered(prompt.register(fn(prompt) { WbPrompt(prompt) }))
  let runtime = wb_ok(
    ToolRuntime::new(ctx, fn(ctx) {
      @system_prompt.SystemPrompt::from_context(ctx, fn(service) {
        match service {
          WbPrompt(prompt) => Some(prompt)
          WbTools(_) => None
        }
      })
    }),
  )
  let _ = wb_registered(
    runtime.register_service(fn(runtime) { WbTools(runtime) }),
  )
  let scope = match @scope.create_scope(ctx, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_) => abort("expected the scope to mount")
  }
  let view = match
    ToolRuntime::from_context(scope.ctx(), fn(service) {
      match service {
        WbTools(runtime) => Some(runtime)
        WbPrompt(_) => None
      }
    }) {
    Some(runtime) => runtime
    None => abort("the scope resolves the tools service")
  }
  // `at` rebuilds the immutable half; the mutable half is the SAME object, so a
  // mount through one view is a mount through all of them.
  assert_eq(runtime.state.next_token_id, 0)
  let _ = view.mint_token()
  assert_eq(runtime.state.next_token_id, 1)
  assert_true(view.state.ptc_runtime is None)
  runtime.mount_ptc_runtime(Some(ptc_runtime_seam(language="typescript")))
  assert_true(view.state.ptc_runtime is Some(_))
  // The renderer table is module-global, exactly as `SDK_RENDERERS` is, so a
  // test that asks for a resolved runtime registers the language it names.
  register_sdk_renderer("typescript", fn(_schemas, _format) { "ts" })
  assert_eq(
    runtime.require_ptc_runtime(Native).map(fn(seam) { seam.language }),
    Ok("typescript"),
  )
}
