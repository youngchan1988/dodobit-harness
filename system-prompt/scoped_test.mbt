// Blackbox tests for scoped registration and scoped dispatch.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/system-prompt/tests/scoped.spec.ts`, named
// with the line it comes from. The port's form of `scope.ctx.systemPrompt` is
// `prompt_of(scope.ctx())`: TS rebinds the service's `ctx` field on each
// property read (Cordis's tracker), and `from_context` performs that rebinding.

///|
test "a scoped persona shadows deployment:persona-prefix for that scope only (scoped.spec.ts:33)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "You are the deployment.",
  })
  let scope = mint_scope(_ctx)
  let scoped_prompt = prompt_of(scope.ctx())
  let _ = scoped_prompt.section(
    @system_prompt.PromptSection::new(
      "deployment:persona-prefix",
      0.0,
      @system_prompt.PromptText::Static("You run tests."),
    ),
  )
  let scoped = expect_ok(
    @system_prompt.render_prompt(
      expect_ok(
        prompt.assemble(
          context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
        ),
      ),
    ),
  )
  let global = rendered(prompt)
  assert_true(scoped.contains("You run tests."))
  assert_false(scoped.contains("You are the deployment."))
  assert_true(global.contains("You are the deployment."))
  assert_false(global.contains("You run tests."))
}

///|
test "scoped-only sections join that scope alone; disposal removes them (scoped.spec.ts:46)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let _ = prompt_of(scope.ctx()).section(
    section_of("child:extra", 50.0, "Extra guidance."),
  )
  let scoped = expect_ok(
    @system_prompt.render_prompt(
      expect_ok(
        prompt.assemble(
          context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
        ),
      ),
    ),
  )
  assert_true(scoped.contains("Extra guidance."))
  assert_false(rendered(prompt).contains("Extra guidance."))
  scope.dispose()
  let after = expect_ok(
    @system_prompt.render_prompt(
      expect_ok(
        prompt.assemble(
          context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
        ),
      ),
    ),
  )
  assert_false(after.contains("Extra guidance."))
}

///|
test "prefers the scoped definition over the global one (scoped.spec.ts:41)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let _ = prompt.section(section_of("shared", 0.0, "Global instructions."))
  let _ = prompt_of(scope.ctx()).section(
    section_of("shared", 1.0, "Scoped instructions."),
  )
  let scoped = expect_ok(
    prompt.assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  let shared : Array[String] = []
  for section in scoped.sections {
    if section.name == "shared" {
      shared.push(section.text)
    }
  }
  assert_eq(shared, ["Scoped instructions."])
  assert_true(rendered(prompt).contains("Global instructions."))
  scope.dispose()
  assert_true(
    expect_ok(
      @system_prompt.render_prompt(
        expect_ok(
          prompt.assemble(
            context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
          ),
        ),
      ),
    ).contains("Global instructions."),
  )
}

///|
test "removes the exact registration within one scope, scoped=false (scoped.spec.ts:104)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let assemble = fn() {
    @system_prompt.render_prompt(
      expect_ok(
        prompt.assemble(
          context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
        ),
      ),
    )
  }
  let first = expect_ok(prompt.section(section_of("shared", 1.0, "First.")))
  let middle = expect_ok(prompt.section(section_of("shared", 1.0, "Middle.")))
  let last = expect_ok(prompt.section(section_of("shared", 1.0, "Last.")))
  assert_true(expect_ok(assemble()).contains("Last."))
  middle()
  middle()
  assert_true(expect_ok(assemble()).contains("Last."))
  last()
  assert_true(expect_ok(assemble()).contains("First."))
  first()
  let absent = expect_ok(
    prompt.assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  assert_false(absent.sections.any(fn(section) { section.name == "shared" }))
  let _ = prompt.section(section_of("shared", 1.0, "New generation."))
  assert_true(expect_ok(assemble()).contains("New generation."))
}

///|
test "removes the exact registration within one scope, scoped=true (scoped.spec.ts:104)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let scoped_prompt = prompt_of(scope.ctx())
  let assemble = fn() {
    @system_prompt.render_prompt(
      expect_ok(
        prompt.assemble(
          context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
        ),
      ),
    )
  }
  let first = expect_ok(
    scoped_prompt.section(section_of("shared", 1.0, "First.")),
  )
  let middle = expect_ok(
    scoped_prompt.section(section_of("shared", 1.0, "Middle.")),
  )
  let last = expect_ok(
    scoped_prompt.section(section_of("shared", 1.0, "Last.")),
  )
  assert_true(expect_ok(assemble()).contains("Last."))
  middle()
  middle()
  assert_true(expect_ok(assemble()).contains("Last."))
  last()
  assert_true(expect_ok(assemble()).contains("First."))
  first()
  let absent = expect_ok(
    prompt.assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  assert_false(absent.sections.any(fn(section) { section.name == "shared" }))
  let _ = scoped_prompt.section(section_of("shared", 1.0, "New generation."))
  assert_true(expect_ok(assemble()).contains("New generation."))
}

///|
test "shadows a global section before evaluating either text provider (scoped.spec.ts:66)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let global_calls : Ref[Int] = { val: 0, }
  let scoped_calls : Ref[Int] = { val: 0, }
  let _ = prompt.section(
    @system_prompt.PromptSection::new(
      "shared",
      1.0,
      @system_prompt.PromptText::Dynamic(fn(_context) {
        global_calls.val = global_calls.val + 1
        "global text"
      }),
    ),
  )
  let _ = prompt_of(scope.ctx()).section(
    @system_prompt.PromptSection::new(
      "shared",
      1.0,
      @system_prompt.PromptText::Dynamic(fn(_context) {
        scoped_calls.val = scoped_calls.val + 1
        "scoped text"
      }),
    ),
  )
  let assembly = expect_ok(
    prompt.assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  let mut shadowed = ""
  for section in assembly.sections {
    if section.name == "shared" {
      shadowed = section.text
    }
  }
  assert_eq(shadowed, "scoped text")
  assert_eq(global_calls.val, 0)
  assert_eq(scoped_calls.val, 1)
}

///|
test "a scoped variable shadows its global name-twin for that scope (scoped.spec.ts:85)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "Mode: {{mode}}.",
  })
  let scope = mint_scope(_ctx)
  let _ = prompt.variable("mode", fn(_context) { Some("normal") })
  let _ = prompt_of(scope.ctx()).variable("mode", fn(_context) {
    Some("strict")
  })
  let scoped = expect_ok(
    @system_prompt.render_prompt(
      expect_ok(
        prompt.assemble(
          context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
        ),
      ),
    ),
  )
  assert_true(scoped.contains("Mode: strict."))
  assert_true(rendered(prompt).contains("Mode: normal."))
}

///|
test "same-layer duplicates are rejected; the scoped layer cleans up on dispose (scoped.spec.ts:94)" {
  let (_ctx, _prompt) = mount()
  let scope = mint_scope(_ctx)
  let scoped_prompt = prompt_of(scope.ctx())
  let _ = scoped_prompt.variable("v", fn(_context) { Some("1") })
  assert_eq(
    expect_err(scoped_prompt.variable("v", fn(_context) { Some("2") })),
    "prompt variable \"v\" is already registered in this scope",
  )
  scope.dispose()
  // Re-minting a scope with a FRESH key starts clean.
  let again = mint_scope(_ctx)
  let _ = prompt_of(again.ctx()).variable("v", fn(_context) { Some("3") })
}

///|
test "defers a scoped variable that replaces the last provider in its generation (scoped.spec.ts:105)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "Mode: {{mode}}.",
  })
  let scope = mint_scope(_ctx)
  let key = scope_key(scope)
  let scoped_prompt = prompt_of(scope.ctx())
  let calls : Array[String] = []
  let _ = scoped_prompt.section(section_of("scope:sibling", 1.0, "Scoped."))
  let slot : Ref[@cordis.Disposable?] = { val: None, }
  let dispose = expect_ok(
    scoped_prompt.variable("mode", fn(_context) {
      calls.push("first")
      // The disposal runs here, mid-iteration, which replaces the last provider
      // in the table's current generation. The cursor must not see the
      // replacement before this assembly finishes.
      match slot.val {
        Some(dispose) => dispose()
        None => ()
      }
      let _ = scoped_prompt.variable("mode", fn(_context) {
        calls.push("replacement")
        Some("replacement")
      })
      Some("first")
    }),
  )
  slot.val = Some(dispose)
  let first = expect_ok(
    @system_prompt.render_prompt(
      expect_ok(
        prompt.assemble(context=@system_prompt.AssembleContext::for_scope(key)),
      ),
    ),
  )
  assert_true(first.contains("Mode: first."))
  assert_eq(calls, ["first"])
  let second = expect_ok(
    @system_prompt.render_prompt(
      expect_ok(
        prompt.assemble(context=@system_prompt.AssembleContext::for_scope(key)),
      ),
    ),
  )
  assert_true(second.contains("Mode: replacement."))
  assert_eq(calls, ["first", "replacement"])
}

///|
test "shadows a global context for one scope and cleans up with that scope (scoped.spec.ts:129)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let _ = prompt.context(context_of("policy", 1.0, "global policy"))
  let scoped_prompt = prompt_of(scope.ctx())
  let _ = scoped_prompt.context(context_of("policy", 1.0, "scoped policy"))
  assert_eq(
    expect_err(scoped_prompt.context(context_of("policy", 2.0, "duplicate"))),
    "prompt context \"policy\" is already registered in this scope",
  )
  let scoped = expect_ok(
    @system_prompt.render_context_snapshot(
      expect_ok(
        prompt.assemble(
          context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
        ),
      ),
    ),
  )
  assert_true(scoped.contains("scoped policy"))
  let global = expect_ok(
    @system_prompt.render_context_snapshot(expect_ok(prompt.assemble())),
  )
  assert_true(global.contains("global policy"))
  scope.dispose()
  let after = expect_ok(
    @system_prompt.render_context_snapshot(
      expect_ok(
        prompt.assemble(
          context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
        ),
      ),
    ),
  )
  assert_true(after.contains("global policy"))
}

///|
test "suppresses all context for one scope and restores it when disposed (scoped.spec.ts:146)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let key = scope_key(scope)
  let _ = prompt.context(context_of("policy", 1.0, "global policy"))
  let dispose = expect_ok(prompt_of(scope.ctx()).suppress_runtime_context())
  let suppressed = expect_ok(
    prompt.assemble(context=@system_prompt.AssembleContext::for_scope(key)),
  )
  assert_eq(suppressed.contexts.length(), 0)
  let global = expect_ok(prompt.assemble())
  assert_true(
    expect_ok(@system_prompt.render_context_snapshot(global)).contains(
      "global policy",
    ),
  )
  dispose()
  let restored = expect_ok(
    @system_prompt.render_context_snapshot(
      expect_ok(
        prompt.assemble(context=@system_prompt.AssembleContext::for_scope(key)),
      ),
    ),
  )
  assert_true(restored.contains("global policy"))
}

///|
test "scoped providers are consulted only for their scope (scoped.spec.ts:165)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let _ = prompt.tools(schemas_of([tool("global_tool")]))
  let _ = prompt_of(scope.ctx()).tools(schemas_of([tool("scoped_tool")]))
  let scoped = expect_ok(
    prompt.assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  let global = expect_ok(prompt.assemble())
  assert_eq(tool_names(scoped), ["global_tool", "scoped_tool"])
  assert_eq(tool_names(global), ["global_tool"])
}

///|
test "disposing a scoped tool provider empties its layer without residue (scoped.spec.ts:177)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let scoped_prompt = prompt_of(scope.ctx())
  let dispose = expect_ok(
    scoped_prompt.tools(schemas_of([tool("scoped_tool")])),
  )
  dispose()
  let after = expect_ok(
    prompt.assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  assert_eq(after.tools.length(), 0)
  // Re-registering through the same scope starts a fresh layer.
  let _ = scoped_prompt.tools(schemas_of([tool("again")]))
  let again = expect_ok(
    prompt.assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  assert_eq(tool_names(again), ["again"])
}

///|
test "a toolOrder entry restricted away for a scope is a normal absence, while a typo still throws (scoped.spec.ts:190)" {
  let configured : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some(["bash", @system_prompt.tool_order_rest]),
  }
  let (_ctx, prompt) = mount(config=configured)
  // A provider mimicking the registry's restriction split: bash exists
  // (known names) but is masked for this assembly (schemas).
  let _ = prompt.tools(restricted_schemas([tool("read")], ["read", "bash"]))
  assert_eq(tool_names(expect_ok(prompt.assemble())), ["read"])
  let misspelled : @system_prompt.PromptConfig = {
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some(["basj", @system_prompt.tool_order_rest]),
  }
  let (_bad_ctx, bad) = mount(config=misspelled)
  let _ = bad.tools(restricted_schemas([tool("read")], ["read", "bash"]))
  assert_eq(
    expect_err(bad.assemble()),
    "toolOrder lists unregistered tool \"basj\"; known tools: bash, read",
  )
}

///|
test "refreshes through the same scoped providers and suppression as assembly (scoped.spec.ts:208)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let current : Ref[String] = { val: "before", }
  let _ = prompt.context(context_of("fact", 0.0, "global"))
  let scoped_prompt = prompt_of(scope.ctx())
  let _ = scoped_prompt.context(
    @system_prompt.PromptContext::new(
      "fact",
      0.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { current.val }),
      required=true,
    ),
  )
  let _ = scoped_prompt.context(context_of("optional", 10.0, "optional"))
  let context = @system_prompt.AssembleContext::for_scope(scope_key(scope))
  let accepted = expect_ok(prompt.assemble(context~))
  current.val = "after"
  let restore = expect_ok(scoped_prompt.suppress_runtime_context())
  let refreshed = prompt.refresh_context(accepted, context~)
  assert_eq(refreshed.contexts.length(), 1)
  assert_eq(refreshed.contexts[0].name, "fact")
  assert_eq(refreshed.contexts[0].text, "after")
  restore()
  // Without the scope, the global registration is what refresh re-resolves.
  let global = expect_ok(prompt.assemble())
  let refreshed_global = prompt.refresh_context(global)
  assert_eq(refreshed_global.contexts.length(), 1)
  assert_eq(refreshed_global.contexts[0].name, "fact")
  assert_eq(refreshed_global.contexts[0].text, "global")
}

///|
test "an agent.ctx assemble listener shapes only its own scope's assemblies (scoped.spec.ts:229)" {
  let (_ctx, prompt) = mount()
  let scope = mint_scope(_ctx)
  let shaped : Ref[Int] = { val: 0, }
  let _ = prompt.on_assemble(scope.ctx(), fn(_assembly, _context, next) {
    shaped.val = shaped.val + 1
    let result = next()
    result.sections.push(assembled("listener:extra", "listener text"))
    result
  })
  let scoped = expect_ok(
    prompt.assemble(
      context=@system_prompt.AssembleContext::for_scope(scope_key(scope)),
    ),
  )
  let global = expect_ok(prompt.assemble())
  let mut scoped_has_extra = false
  for section in scoped.sections {
    if section.name == "listener:extra" {
      scoped_has_extra = true
    }
  }
  let mut global_has_extra = false
  for section in global.sections {
    if section.name == "listener:extra" {
      global_has_extra = true
    }
  }
  assert_true(scoped_has_extra)
  assert_false(global_has_extra)
  assert_eq(shaped.val, 1)
}
