// Blackbox tests for the registry: placement tables, built-in sections,
// ordering, the five registration methods, disposer semantics, the assembly
// waterfall, and the change notification.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/system-prompt/tests/system-prompt.spec.ts`,
// named with the line it comes from.

///|
/// The harness identity text every assembly opens with.
let identity : String = "You are an AI agent powered by DeepSeek Harness."

///|
test "keeps repository section placements unique, integral, and at least ten apart (system-prompt.spec.ts:34)" {
  let orders = section_orders()
  for order in orders {
    assert_true(order == order.floor())
  }
  let sorted = orders.copy()
  sorted.sort_by(fn(left, right) {
    if left < right {
      -1
    } else if left > right {
      1
    } else {
      0
    }
  })
  let mut index = 1
  while index < sorted.length() {
    assert_true(sorted[index] - sorted[index - 1] >= 10.0)
    assert_true(sorted[index] != sorted[index - 1])
    index = index + 1
  }
}

///|
test "keeps repository context placements unique and integral (system-prompt.spec.ts:77)" {
  let orders = context_orders()
  let seen : Map[Double, Unit] = Map([])
  for order in orders {
    assert_true(order == order.floor())
    assert_false(seen.contains(order))
    seen[order] = ()
  }
}

///|
test "registers the harness identity and the configured deployment persona (system-prompt.spec.ts:103)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "You are DeepSeek Harness.",
  })
  let assembly = expect_ok(prompt.assemble())
  assert_eq(section_names(assembly), [
    "harness:identity", "deployment:persona-prefix", "deployment:persona-suffix",
  ])
  assert_eq(rendered(prompt), identity + "\n\nYou are DeepSeek Harness.")
  // The persona names are ordinary logical sources: a second registration
  // replaces the configured one rather than failing.
  // Source: `system-prompt.spec.ts:116` after the 0.2.3-alpha.2 sync.
  let dispose = expect_ok(
    prompt.section(
      @system_prompt.PromptSection::new(
        "deployment:persona-prefix",
        0.0,
        @system_prompt.PromptText::Static("You are the deployment imposter."),
      ),
    ),
  )
  assert_eq(rendered(prompt), identity + "\n\nYou are the deployment imposter.")
  dispose()
  assert_eq(rendered(prompt), identity + "\n\nYou are DeepSeek Harness.")
}

///|
test "renders no persona section for a persona-less deployment (system-prompt.spec.ts:119)" {
  let (_ctx, prompt) = mount()
  assert_eq(rendered(prompt), identity)
}

///|
test "can omit the harness identity for a deployment that owns the complete persona (system-prompt.spec.ts:125)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    include_harness_identity: false,
    persona_prefix: "You are a helpful software engineer assistant.",
  })
  let assembly = expect_ok(prompt.assemble())
  assert_eq(section_names(assembly), [
    "deployment:persona-prefix", "deployment:persona-suffix",
  ])
  assert_eq(rendered(prompt), "You are a helpful software engineer assistant.")
}

///|
test "can suppress runtime context without evaluating providers or accepting waterfall additions (system-prompt.spec.ts:137)" {
  let (ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    include_runtime_context: false,
  })
  let calls : Ref[Int] = { val: 0, }
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "policy",
      0.0,
      @system_prompt.PromptText::Dynamic(fn(_context) {
        calls.val = calls.val + 1
        "policy " + calls.val.to_string()
      }),
    ),
  )
  let _ = prompt.on_assemble(ctx, fn(assembly, _context, next) {
    assembly.contexts.push(assembled_context("late", "late context"))
    next()
  })
  let assembly = expect_ok(prompt.assemble())
  assert_eq(assembly.contexts.length(), 0)
  assert_eq(calls.val, 0)
}

///|
test "retains required user context when optional context is suppressed (system-prompt.spec.ts:36)" {
  let (ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    include_runtime_context: false,
  })
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "directory",
      0.0,
      @system_prompt.PromptText::Static("Directory: /project"),
      required=true,
    ),
  )
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "optional",
      1.0,
      @system_prompt.PromptText::Dynamic(fn(_context) {
        abort("suppressed provider ran")
      }),
    ),
  )
  let _ = prompt.on_assemble(ctx, fn(assembly, _context, next) {
    assembly.contexts.push(
      assembled_context("unregistered", "should stay suppressed"),
    )
    next()
  })
  let assembly = expect_ok(prompt.assemble())
  assert_true(snapshot(assembly).contains("Directory: /project"))
  // The waterfall-added optional context is pruned again after the waterfall.
  assert_eq(assembly.contexts.length(), 1)
  assert_eq(assembly.contexts[0].name, "directory")
  assert_eq(assembly.contexts[0].text, "Directory: /project")
  // A context is a user-role snapshot, never part of the prompt itself.
  assert_false(render(assembly).contains("Directory: /project"))
}

///|
test "refreshes registered context without reassembling accepted sections, schemas, variables, or expert additions (system-prompt.spec.ts:54)" {
  let (ctx, prompt) = mount()
  let current : Ref[String] = { val: "before", }
  let assemblies : Ref[Int] = { val: 0, }
  let tools : Ref[Int] = { val: 0, }
  let variables : Ref[Int] = { val: 0, }
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "live",
      0.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { current.val }),
      interpolate=false,
    ),
  )
  let _ = prompt.variable("fixed", fn(_context) {
    variables.val = variables.val + 1
    Some(current.val)
  })
  let _ = prompt.tools(fn(_context) {
    tools.val = tools.val + 1
    @system_prompt.ToolProviderResult::new([
      {
        defer_loading: true,
        name: "accepted_tool",
        description: current.val,
        parameters: Json::object({}),
      },
    ])
  })
  let _ = prompt.on_assemble(ctx, fn(_assembly, _context, next) {
    assemblies.val = assemblies.val + 1
    let accepted = next()
    accepted.contexts.push(assembled_context("expert", "accepted only"))
    accepted
  })
  let accepted = expect_ok(prompt.assemble())
  current.val = "after"
  let refreshed = prompt.refresh_context(accepted)
  assert_eq(refreshed.contexts.length(), 2)
  assert_eq(refreshed.contexts[0].name, "live")
  assert_eq(refreshed.contexts[0].text, "after")
  assert_eq(refreshed.contexts[0].interpolate, Some(false))
  assert_eq(refreshed.contexts[1].name, "expert")
  assert_eq(refreshed.contexts[1].text, "accepted only")
  // The accepted assembly is untouched — refresh derives a new value.
  assert_eq(accepted.contexts[0].text, "before")
  assert_eq(refreshed.sections.length(), accepted.sections.length())
  assert_eq(refreshed.tools.length(), accepted.tools.length())
  assert_eq(refreshed.tools[0].description, "before")
  assert_true(refreshed.tools[0].defer_loading)
  assert_eq(refreshed.variables.length(), accepted.variables.length())
  // Providers and waterfall did not rerun.
  assert_eq(assemblies.val, 1)
  assert_eq(tools.val, 1)
  assert_eq(variables.val, 1)
}

///|
test "restores missing required contexts with no later registered context (system-prompt.spec.ts:87)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "required",
      0.0,
      @system_prompt.PromptText::Static("fresh"),
      required=true,
    ),
  )
  let _ = prompt.context(context_of("later", 10.0, "last"))
  let accepted = expect_ok(prompt.assemble())
  accepted.contexts.clear()
  let refreshed = prompt.refresh_context(accepted)
  assert_eq(refreshed.contexts.length(), 1)
  assert_eq(refreshed.contexts[0].name, "required")
  assert_eq(refreshed.contexts[0].text, "fresh")
}

///|
test "restores missing required contexts before a later registered context (system-prompt.spec.ts:87)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "required",
      0.0,
      @system_prompt.PromptText::Static("fresh"),
      required=true,
    ),
  )
  let _ = prompt.context(context_of("later", 10.0, "last"))
  let accepted = expect_ok(prompt.assemble())
  accepted.contexts.clear()
  accepted.contexts.push(assembled_context("expert", "extra"))
  accepted.contexts.push({ name: "later", text: "last", interpolate: None, })
  let refreshed = prompt.refresh_context(accepted)
  assert_eq(refreshed.contexts.length(), 3)
  assert_eq(refreshed.contexts[0].name, "expert")
  assert_eq(refreshed.contexts[0].text, "extra")
  assert_eq(refreshed.contexts[1].name, "required")
  assert_eq(refreshed.contexts[1].text, "fresh")
  assert_eq(refreshed.contexts[2].name, "later")
  assert_eq(refreshed.contexts[2].text, "last")
}

///|
test "applies current suppression without evaluating optional providers or keeping expert additions (system-prompt.spec.ts:103)" {
  let (_ctx, prompt) = mount()
  let suppressed : Ref[Bool] = { val: false, }
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "required",
      0.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { "current" }),
      required=true,
    ),
  )
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "optional",
      10.0,
      @system_prompt.PromptText::Dynamic(fn(_context) {
        if suppressed.val {
          abort("suppressed context was evaluated")
        }
        "optional"
      }),
    ),
  )
  let accepted = expect_ok(prompt.assemble())
  accepted.contexts.push(assembled_context("expert", "accepted optional"))
  let restore = expect_ok(prompt.suppress_runtime_context())
  suppressed.val = true
  let refreshed = prompt.refresh_context(accepted)
  assert_eq(refreshed.contexts.length(), 1)
  assert_eq(refreshed.contexts[0].name, "required")
  assert_eq(refreshed.contexts[0].text, "current")
  restore()
}

///|
test "tolerates a direct construction with the default config (system-prompt.spec.ts:156)" {
  // `ctx.plugin` validates + defaults the config first; a direct construction
  // skips that, so `PromptConfig::new()` is the shape the TS `?? ''` narrowing
  // covered.
  let (ctx, _prompt) = mount()
  let service = expect_ok(@system_prompt.SystemPrompt::new(ctx))
  assert_eq(rendered(service), identity)
}

///|
test "assembles sections in order with context-resolved text and collected tools (system-prompt.spec.ts:165)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "You are DeepSeek Harness.",
  })
  let _ = prompt.section(
    @system_prompt.PromptSection::new(
      "cwd",
      20.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { "cwd: /tmp" }),
    ),
  )
  let _ = prompt.section(section_of("rules", 10.0, "Be precise."))
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "later",
      20.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { "context 2" }),
    ),
  )
  let _ = prompt.context(context_of("earlier", 10.0, "context 1"))
  let _ = prompt.tools(
    schemas_of([
      {
        defer_loading: false,
        name: "echo",
        description: "echo back",
        parameters: Json::object({}),
      },
    ]),
  )
  let assembly = expect_ok(prompt.assemble())
  assert_eq(section_names(assembly), [
    "harness:identity", "deployment:persona-prefix", "rules", "cwd", "deployment:persona-suffix",
  ])
  let texts : Array[String] = []
  for section in assembly.sections {
    texts.push(section.text)
  }
  assert_eq(texts, [
    identity, "You are DeepSeek Harness.", "Be precise.", "cwd: /tmp", "",
  ])
  assert_eq(assembly.contexts.length(), 2)
  assert_eq(assembly.contexts[0].name, "earlier")
  assert_eq(assembly.contexts[1].name, "later")
  assert_eq(assembly.tools.length(), 1)
  assert_eq(assembly.tools[0].name, "echo")
  assert_eq(assembly.variables.length(), 0)
  assert_eq(
    rendered(prompt),
    identity + "\n\nYou are DeepSeek Harness.\n\nBe precise.\n\ncwd: /tmp",
  )
  assert_eq(
    snapshot(assembly),
    "Current runtime context. This snapshot supersedes earlier runtime-context snapshots.\n\ncontext 1\n\ncontext 2",
  )
}

///|
test "breaks equal section orders by code-unit name regardless of registration order (system-prompt.spec.ts:188)" {
  for names in [["äther", "zeta"], ["zeta", "äther"]] {
    let (_ctx, prompt) = mount()
    for name in names {
      let _ = prompt.section(section_of(name, 10.0, name))
    }
    let contributed_names : Array[String] = []
    for section in contributed(expect_ok(prompt.assemble())) {
      contributed_names.push(section.name)
    }
    assert_eq(contributed_names, ["zeta", "äther"])
  }
}

///|
test "resolves section text providers against the assemble context, at each assemble call (system-prompt.spec.ts:197)" {
  let (_ctx, prompt) = mount()
  let calls : Ref[Int] = { val: 0, }
  let _ = prompt.section(
    @system_prompt.PromptSection::new(
      "dynamic",
      0.0,
      @system_prompt.PromptText::Dynamic(fn(context) {
        calls.val = calls.val + 1
        let who = match context.string_field("who") {
          Some(who) => who
          None => "nobody"
        }
        "call " + calls.val.to_string() + " for " + who
      }),
    ),
  )
  let alice = @system_prompt.AssembleContext::none().with_field(
    "who",
    Json::string("alice"),
  )
  let first = contributed(expect_ok(prompt.assemble(context=alice)))
  assert_eq(first[0].text, "call 1 for alice")
  let second = contributed(expect_ok(prompt.assemble()))
  assert_eq(second[0].text, "call 2 for nobody")
}

///|
test "removes contributions when the contributing fiber is disposed (system-prompt.spec.ts:213)" {
  let (ctx, prompt) = mount()
  let fiber = mount_plugin(ctx, fn(inner) {
    let scoped = prompt_of(inner)
    let _ = scoped.section(section_of("scoped", 0.0, "scoped section"))
    let _ = scoped.context(context_of("scoped-context", 0.0, "scoped context"))
    let _ = scoped.tools(schemas_of([tool("scoped-tool", description="")]))
    let _ = scoped.variable("scoped_var", fn(_context) { Some("v") })
  })
  let before = expect_ok(prompt.assemble())
  assert_eq(contributed(before).length(), 1)
  assert_eq(before.contexts.length(), 1)
  assert_eq(before.variables.get("scoped_var"), Some(Some("v")))
  fiber.dispose()
  let after = expect_ok(prompt.assemble())
  assert_eq(contributed(after).length(), 0)
  assert_eq(after.contexts.length(), 0)
  // The built-ins belong to the service's own context, so they survive.
  assert_eq(section_names(after), built_in)
  assert_eq(after.tools.length(), 0)
  assert_eq(after.variables.length(), 0)
}

///|
test "uses the latest same-name registration without duplicating its text (system-prompt.spec.ts:371)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.section(section_of("dup", 0.0, "first"))
  let dispose = expect_ok(prompt.section(section_of("dup", 1.0, "second")))
  let texts : Array[String] = []
  for section in contributed(expect_ok(prompt.assemble())) {
    texts.push(section.text)
  }
  assert_eq(texts, ["second"])
  dispose()
  let restored : Array[String] = []
  for section in contributed(expect_ok(prompt.assemble())) {
    restored.push(section.text)
  }
  assert_eq(restored, ["first"])
}

///|
test "rejects a non-finite section order (system-prompt.spec.ts:249)" {
  let (_ctx, prompt) = mount()
  assert_eq(
    expect_err(
      prompt.section(
        @system_prompt.PromptSection::new(
          "bad-order",
          @double.not_a_number,
          @system_prompt.PromptText::Static("x"),
        ),
      ),
    ),
    "prompt section \"bad-order\" order must be a finite number",
  )
  assert_eq(contributed(expect_ok(prompt.assemble())).length(), 0)
}

///|
test "rejects duplicate and non-finite context registrations without leaking (system-prompt.spec.ts:257)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.context(context_of("policy", 1.0, "first"))
  assert_eq(
    expect_err(prompt.context(context_of("policy", 2.0, "second"))),
    "prompt context \"policy\" is already registered (for a per-agent override, register through that agent's `agent.ctx` instead)",
  )
  assert_eq(
    expect_err(
      prompt.context(
        @system_prompt.PromptContext::new(
          "bad",
          @double.not_a_number,
          @system_prompt.PromptText::Static("x"),
        ),
      ),
    ),
    "prompt context \"bad\" order must be a finite number",
  )
  let assembly = expect_ok(prompt.assemble())
  assert_eq(assembly.contexts.length(), 1)
  assert_eq(assembly.contexts[0].name, "policy")
  assert_eq(assembly.contexts[0].text, "first")
}

///|
test "rolls back a section when a system-prompt/change listener rejects the change (system-prompt.spec.ts:268)" {
  let (_ctx, prompt) = mount()
  // Reject the first emit only. The rollback path itself emits
  // system-prompt/change, so a multi-shot guard would also fire on rollback;
  // a single-shot guard isolates the register's own emit.
  let rejected : Ref[Bool] = { val: false, }
  let _ = prompt.on_change(fn() {
    if !rejected.val {
      rejected.val = true
      return Err("boom change listener")
    }
    Ok(())
  })
  assert_eq(
    expect_err(prompt.section(section_of("p", 0.0, "persona"))),
    "boom change listener",
  )
  assert_eq(contributed(expect_ok(prompt.assemble())).length(), 0)
  // Subsequent listener-free register contributes exactly once. (The listener
  // has already spent its one rejection, so the retry goes through.)
  let _ = prompt.section(section_of("p", 0.0, "persona"))
  let names : Array[String] = []
  for section in contributed(expect_ok(prompt.assemble())) {
    names.push(section.name)
  }
  assert_eq(names, ["p"])
}

///|
test "rolls back a tool provider when a system-prompt/change listener rejects the change (system-prompt.spec.ts:289)" {
  let (_ctx, prompt) = mount()
  let rejected : Ref[Bool] = { val: false, }
  let _ = prompt.on_change(fn() {
    if !rejected.val {
      rejected.val = true
      return Err("boom change listener")
    }
    Ok(())
  })
  assert_eq(
    expect_err(prompt.tools(schemas_of([tool("t", description="")]))),
    "boom change listener",
  )
  assert_eq(expect_ok(prompt.assemble()).tools.length(), 0)
  let _ = prompt.tools(schemas_of([tool("t", description="")]))
  assert_eq(tool_names(expect_ok(prompt.assemble())), ["t"])
}

///|
test "rolls back a variable when a system-prompt/change listener rejects the change (system-prompt.spec.ts:324)" {
  let (_ctx, prompt) = mount()
  let rejected : Ref[Bool] = { val: false, }
  let _ = prompt.on_change(fn() {
    if !rejected.val {
      rejected.val = true
      return Err("boom change listener")
    }
    Ok(())
  })
  assert_eq(
    expect_err(prompt.variable("v", fn(_context) { Some("x") })),
    "boom change listener",
  )
  assert_eq(expect_ok(prompt.assemble()).variables.length(), 0)
  let _ = prompt.variable("v", fn(_context) { Some("x") })
  assert_eq(expect_ok(prompt.assemble()).variables.get("v"), Some(Some("x")))
}

///|
test "snapshots tool-provider membership before evaluating an assembly (system-prompt.spec.ts:306)" {
  let (_ctx, prompt) = mount()
  let added : Ref[Bool] = { val: false, }
  let _ = prompt.tools(fn(_context) {
    if !added.val {
      added.val = true
      let _ = prompt.tools(schemas_of([tool("late", description="")]))
    }
    @system_prompt.ToolProviderResult::new([tool("first", description="")])
  })
  assert_eq(tool_names(expect_ok(prompt.assemble())), ["first"])
  assert_eq(tool_names(expect_ok(prompt.assemble())), ["first", "late"])
}

///|
test "composes multiple system-prompt/assemble waterfall listeners in order, with the context (system-prompt.spec.ts:341)" {
  let (ctx, prompt) = mount()
  let _ = prompt.section(section_of("base", 10.0, "base"))
  let seen_scopes : Ref[Int] = { val: 0, }
  let _ = prompt.on_assemble(ctx, fn(assembly, context, next) {
    if context.scope is None {
      seen_scopes.val = seen_scopes.val + 1
    }
    assembly.sections.push(assembled("from-a", "a"))
    next()
  })
  let seen : Array[Array[String]] = []
  let _ = prompt.on_assemble(ctx, fn(assembly, _context, next) {
    // Listener B (registered later, runs after A) sees A's contribution.
    seen.push(presentation_section_names(assembly))
    next()
  })
  let assembly = expect_ok(
    prompt.assemble(context=@system_prompt.AssembleContext::none()),
  )
  assert_eq(seen, [
    [
      "harness:identity", "deployment:persona-prefix", "base", "deployment:persona-suffix",
      "from-a",
    ],
  ])
  assert_eq(section_names(assembly), [
    "harness:identity", "deployment:persona-prefix", "base", "deployment:persona-suffix",
    "from-a",
  ])
  assert_eq(seen_scopes.val, 1)
}

///|
test "lets a waterfall listener short-circuit by not calling next() (system-prompt.spec.ts:367)" {
  let (ctx, prompt) = mount()
  let _ = prompt.section(section_of("real", 0.0, "real"))
  let _ = prompt.on_assemble(ctx, fn(_assembly, _context, _next) {
    @system_prompt.PromptPresentation::empty()
  })
  let assembly = expect_ok(prompt.assemble())
  assert_eq(assembly.sections.length(), 0)
}

///|
test "restores one complete section after the assembly waterfall (system-prompt.spec.ts:380)" {
  let (ctx, prompt) = mount()
  let _ = prompt.section(
    @system_prompt.PromptSection::new(
      "complete",
      10.0,
      @system_prompt.PromptText::Static("Exact prompt."),
      complete=true,
    ),
  )
  let _ = prompt.section(section_of("extra", 20.0, "extra"))
  let saw_complete : Ref[Bool] = { val: false, }
  let _ = prompt.on_assemble(
    ctx,
    fn(assembly, _context, next) {
      for section in assembly.sections {
        if section.name == "complete" {
          saw_complete.val = true
        }
      }
      // The port's `AssembledSection` fields are immutable, so the mutation probe
      // is the additive one the spec also performs: pushing a late section.
      assembly.sections.push(assembled("late", "late"))
      next()
    },
    prepend=true,
  )
  let assembly = expect_ok(prompt.assemble())
  assert_true(saw_complete.val)
  assert_eq(section_names(assembly), ["complete"])
  assert_eq(assembly.sections[0].text, "Exact prompt.")
}

///|
test "rejects multiple effective complete sections (system-prompt.spec.ts:398)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.section(
    @system_prompt.PromptSection::new(
      "first",
      10.0,
      @system_prompt.PromptText::Static("first"),
      complete=true,
    ),
  )
  let _ = prompt.section(
    @system_prompt.PromptSection::new(
      "second",
      20.0,
      @system_prompt.PromptText::Static("second"),
      complete=true,
    ),
  )
  assert_eq(
    expect_err(prompt.assemble()),
    "multiple complete prompt sections are active: \"first\", \"second\"",
  )
}

///|
test "assembles snapshots so one-step mutations do not leak into future assemblies (system-prompt.spec.ts:408)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.section(section_of("base", 10.0, "base"))
  let _ = prompt.tools(schemas_of([tool("t", description="tool")]))
  let first = expect_ok(prompt.assemble())
  first.sections.push(assembled("mutated", "mutated"))
  first.contexts.push(assembled_context("mutated", "mutated"))
  parameters_of(first.tools[0])["leak"] = Json::string("string")
  let second = expect_ok(prompt.assemble())
  assert_eq(section_names(second), [
    "harness:identity", "deployment:persona-prefix", "base", "deployment:persona-suffix",
  ])
  assert_eq(second.sections[0].text, identity)
  assert_eq(second.contexts.length(), 0)
  assert_eq(parameters_of(second.tools[0]).length(), 2)
}

///|
test "emits system-prompt/change when a tool provider is registered and disposed (system-prompt.spec.ts:462)" {
  let (_ctx, prompt) = mount()
  let changes : Ref[Int] = { val: 0, }
  let _ = prompt.on_change(fn() {
    changes.val = changes.val + 1
    Ok(())
  })
  let dispose = expect_ok(prompt.tools(schemas_of([])))
  assert_eq(changes.val, 1)
  dispose()
  assert_eq(changes.val, 2)
}

///|
test "emits system-prompt/change when a context is registered and disposed (system-prompt.spec.ts:478)" {
  let (_ctx, prompt) = mount()
  let changes : Ref[Int] = { val: 0, }
  let _ = prompt.on_change(fn() {
    changes.val = changes.val + 1
    Ok(())
  })
  let dispose = expect_ok(prompt.context(context_of("policy", 0.0, "current")))
  assert_eq(changes.val, 1)
  dispose()
  assert_eq(changes.val, 2)
}

///|
test "cleans up tool providers on fiber dispose (system-prompt.spec.ts:489)" {
  let (ctx, prompt) = mount()
  let fiber = mount_plugin(ctx, fn(inner) {
    let scoped = prompt_of(inner)
    let _ = scoped.tools(schemas_of([tool("fiber-tool", description="")]))
  })
  assert_eq(expect_ok(prompt.assemble()).tools.length(), 1)
  fiber.dispose()
  assert_eq(expect_ok(prompt.assemble()).tools.length(), 0)
}

///|
test "removes a section when the returned disposer is called directly (system-prompt.spec.ts:502)" {
  let (_ctx, prompt) = mount()
  let dispose = expect_ok(
    prompt.section(section_of("direct", 0.0, "direct section")),
  )
  assert_eq(contributed(expect_ok(prompt.assemble())).length(), 1)
  dispose()
  assert_eq(contributed(expect_ok(prompt.assemble())).length(), 0)
}

///|
test "removes a tool provider when the returned disposer is called directly (system-prompt.spec.ts:513)" {
  let (_ctx, prompt) = mount()
  let dispose = expect_ok(
    prompt.tools(schemas_of([tool("direct-tool", description="")])),
  )
  assert_eq(expect_ok(prompt.assemble()).tools.length(), 1)
  dispose()
  assert_eq(expect_ok(prompt.assemble()).tools.length(), 0)
}

///|
test "resolves each variable against the assemble context and emits change on register/unregister (system-prompt.spec.ts:525)" {
  let (_ctx, prompt) = mount()
  let changes : Ref[Int] = { val: 0, }
  let _ = prompt.on_change(fn() {
    changes.val = changes.val + 1
    Ok(())
  })
  let dispose = expect_ok(
    prompt.variable("who", fn(context) { context.string_field("who") }),
  )
  assert_eq(changes.val, 1)
  let alice = @system_prompt.AssembleContext::none().with_field(
    "who",
    Json::string("alice"),
  )
  assert_eq(
    expect_ok(prompt.assemble(context=alice)).variables.get("who"),
    Some(Some("alice")),
  )
  // A provider returning nothing records "registered but no value here".
  assert_eq(expect_ok(prompt.assemble()).variables.get("who"), Some(None))
  dispose()
  assert_eq(changes.val, 2)
  assert_eq(expect_ok(prompt.assemble()).variables.length(), 0)
}

///|
test "live-iterates variables registered by an earlier provider (system-prompt.spec.ts:543)" {
  let (_ctx, prompt) = mount()
  let added : Ref[Bool] = { val: false, }
  let _ = prompt.variable("first", fn(_context) {
    if !added.val {
      added.val = true
      let _ = prompt.variable("late", fn(_context) { Some("second value") })
    }
    Some("first value")
  })
  let assembly = expect_ok(prompt.assemble())
  assert_eq(assembly.variables.get("first"), Some(Some("first value")))
  assert_eq(assembly.variables.get("late"), Some(Some("second value")))
}

///|
test "rejects a duplicate variable name and an unreferenceable name (system-prompt.spec.ts:561)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.variable("model", fn(_context) { Some("m1") })
  assert_eq(
    expect_err(prompt.variable("model", fn(_context) { Some("m2") })),
    "prompt variable \"model\" is already registered (for a per-agent value, register through that agent's `agent.ctx` instead)",
  )
  assert_eq(
    expect_err(prompt.variable("Not Valid", fn(_context) { Some("x") })),
    "invalid prompt variable name \"Not Valid\" (must match /^[a-z][a-z0-9_]*$/)",
  )
  // Neither failed registration leaked.
  let assembly = expect_ok(prompt.assemble())
  assert_eq(assembly.variables.length(), 1)
  assert_eq(assembly.variables.get("model"), Some(Some("m1")))
}
