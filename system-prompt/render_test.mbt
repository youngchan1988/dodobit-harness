// Blackbox tests for rendering: the joined prompt, the runtime-context
// snapshot, and strict `{{variable}}` interpolation.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/system-prompt/tests/system-prompt.spec.ts`,
// named with the line it comes from.

///|
test "filters out empty section text from renderPrompt (system-prompt.spec.ts:429)" {
  let assembly = bare_assembly(
    [assembled("empty", ""), assembled("real", "content")],
    [],
    variables([]),
  )
  assert_eq(render(assembly), "content")
}

///|
test "trims rendered sections and filters whitespace-only text from renderPrompt (system-prompt.spec.ts:652)" {
  let literal = {
    ..assembled("literal", " {{value}} "),
    interpolate: Some(false),
  }
  let retired = { ..assembled("retired", "Retired notice."), retire: true, }
  let assembly = bare_assembly(
    [
      assembled("empty", ""),
      assembled("blank", " \n\t "),
      assembled("real", " \ncontent  inside\n\nnext line\t "),
      assembled("variable", "{{value}}"),
      literal,
      retired,
    ],
    [],
    variables([("value", Some("  interpolated \n"))]),
  )
  assert_eq(
    render(assembly),
    "content  inside\n\nnext line\n\ninterpolated\n\n{{value}}",
  )
}

///|
test "filters empty context, interpolates variables, and returns empty without active context (system-prompt.spec.ts:442)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.context(context_of("empty", 0.0, ""))
  assert_eq(snapshot(expect_ok(prompt.assemble())), "")
  let _ = prompt.variable("mode", fn(_context) { Some("read-only") })
  let _ = prompt.context(context_of("policy", 1.0, "Mode: {{mode}}."))
  assert_eq(
    snapshot(expect_ok(prompt.assemble())),
    "Current runtime context. This snapshot supersedes earlier runtime-context snapshots.\n\nMode: read-only.",
  )
}

///|
test "attributes context interpolation failures to the contributing context (system-prompt.spec.ts:453)" {
  let assembly = bare_assembly(
    [],
    [assembled_context("policy", "Mode: {{missing}}.")],
    variables([]),
  )
  assert_eq(
    expect_err(@system_prompt.render_context_snapshot(assembly)),
    "unknown prompt variable \"{{missing}}\" in context \"policy\"; registered variables: (none)",
  )
}

///|
test "preserves literal context in both the joined snapshot and attributed sections (system-prompt.spec.ts:124)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.variable("project", fn(_context) { Some("expanded") })
  let literal = "/workspace/{{project}}/{{unregistered}}/{{malformed-name}}"
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "literal",
      0.0,
      @system_prompt.PromptText::Static(literal),
      interpolate=false,
    ),
  )
  let _ = prompt.context(
    @system_prompt.PromptContext::new(
      "template",
      1.0,
      @system_prompt.PromptText::Static("{{project}}"),
      interpolate=true,
    ),
  )
  let _ = prompt.context(context_of("default", 2.0, "{{project}}"))
  let assembly = expect_ok(prompt.assemble())
  assert_eq(assembly.contexts.length(), 3)
  assert_eq(assembly.contexts[0].name, "literal")
  assert_eq(assembly.contexts[0].text, literal)
  assert_eq(assembly.contexts[0].interpolate, Some(false))
  assert_eq(assembly.contexts[1].name, "template")
  assert_eq(assembly.contexts[1].text, "{{project}}")
  assert_eq(assembly.contexts[1].interpolate, Some(true))
  assert_eq(assembly.contexts[2].name, "default")
  assert_eq(assembly.contexts[2].text, "{{project}}")
  assert_eq(assembly.contexts[2].interpolate, None)
  let sections = expect_ok(@system_prompt.render_context_sections(assembly))
  assert_eq(sections.length(), 3)
  assert_eq(sections[0].name, "literal")
  assert_eq(sections[0].text, literal)
  assert_eq(sections[1].name, "template")
  assert_eq(sections[1].text, "expanded")
  assert_eq(sections[2].name, "default")
  assert_eq(sections[2].text, "expanded")
  assert_eq(
    snapshot(assembly),
    "Current runtime context. This snapshot supersedes earlier runtime-context snapshots.\n\n" +
    literal +
    "\n\nexpanded\n\nexpanded",
  )
}

///|
test "joinContextSections wraps only a non-empty snapshot (system-prompt.spec.ts:304)" {
  assert_eq(@system_prompt.join_context_sections([]), "")
  assert_eq(
    @system_prompt.join_context_sections([
      { name: "policy", text: "first", },
      { name: "sandbox", text: "second", },
    ]),
    "Current runtime context. This snapshot supersedes earlier runtime-context snapshots.\n\nfirst\n\nsecond",
  )
}

///|
test "renderContextSections keeps one entry per non-empty contribution (system-prompt.spec.ts:319)" {
  let assembly = bare_assembly(
    [],
    [assembled_context("empty", ""), assembled_context("policy", "rule")],
    variables([]),
  )
  let sections = expect_ok(@system_prompt.render_context_sections(assembly))
  assert_eq(sections.length(), 1)
  assert_eq(sections[0].name, "policy")
  assert_eq(sections[0].text, "rule")
}

///|
test "interpolates {{name}} references in section text at render — the persona included (system-prompt.spec.ts:573)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "You run on {{model}} in {{cwd}}.",
  })
  let _ = prompt.variable("model", fn(_context) { Some("deepseek-v4") })
  let _ = prompt.variable("cwd", fn(_context) { Some("/work") })
  assert_eq(
    rendered(prompt),
    "You are an AI agent powered by DeepSeek Harness.\n\nYou run on deepseek-v4 in /work.",
  )
}

///|
test "preserves literal section text with interpolate:false, dynamic and static alike (system-prompt.spec.ts:587)" {
  let text = "{{item}} {{model}} {{ model }} {{nested{{item}}}}"
  for dynamic in [false, true] {
    for complete in [false, true] {
      let (_ctx, prompt) = mount(config={
        ..@system_prompt.PromptConfig::new(),
        include_harness_identity: false,
        persona_prefix: "{{model}}",
      })
      let _ = prompt.variable("model", fn(_context) { Some("actual-model") })
      let body = if dynamic {
        @system_prompt.PromptText::Dynamic(fn(_context) { text })
      } else {
        @system_prompt.PromptText::Static(text)
      }
      let _ = prompt.section(
        @system_prompt.PromptSection::new(
          "literal",
          1.0,
          body,
          interpolate=false,
          complete~,
        ),
      )
      let expected = if complete { text } else { "actual-model\n\n" + text }
      assert_eq(rendered(prompt), expected)
    }
  }
}

///|
test "lets a waterfall listener add or override variables before render (system-prompt.spec.ts:601)" {
  let (ctx, prompt) = mount()
  let _ = prompt.section(section_of("s", 0.0, "{{extra}}"))
  let _ = prompt.on_assemble(ctx, fn(assembly, _context, next) {
    assembly.variables["extra"] = Some("from-waterfall")
    next()
  })
  assert_eq(
    rendered(prompt),
    "You are an AI agent powered by DeepSeek Harness.\n\nfrom-waterfall",
  )
}

///|
test "throws on a reference to an unregistered variable, listing what exists (system-prompt.spec.ts:612)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.section(section_of("persona", 0.0, "on {{modle}}"))
  let _ = prompt.variable("model", fn(_context) { Some("m") })
  let assembly = expect_ok(prompt.assemble())
  assert_eq(
    expect_err(@system_prompt.render_prompt(assembly)),
    "unknown prompt variable \"{{modle}}\" in section \"persona\"; registered variables: model",
  )
}

///|
test "names \"(none)\" when no variables are registered at all (system-prompt.spec.ts:621)" {
  let assembly = bare_assembly([assembled("s", "{{x}}")], [], variables([]))
  assert_eq(
    expect_err(@system_prompt.render_prompt(assembly)),
    "unknown prompt variable \"{{x}}\" in section \"s\"; registered variables: (none)",
  )
}

///|
test "throws when a referenced variable has no value for this assembly (system-prompt.spec.ts:626)" {
  let assembly = bare_assembly(
    [assembled("persona", "in {{cwd}}")],
    [],
    variables([("cwd", None)]),
  )
  assert_eq(
    expect_err(@system_prompt.render_prompt(assembly)),
    "prompt variable \"{{cwd}}\" has no value for this assembly (section \"persona\")",
  )
}

///|
test "throws on a malformed complete reference, e.g. inner spaces (system-prompt.spec.ts:635)" {
  let assembly = bare_assembly(
    [assembled("s", "on {{ model }}")],
    [],
    variables([("model", Some("m"))]),
  )
  assert_eq(
    expect_err(@system_prompt.render_prompt(assembly)),
    "malformed prompt variable reference \"{{ model }}\" in section \"s\" (variable names match /^[a-z][a-z0-9_]*$/)",
  )
}

///|
test "leaves a lone {{ verbatim only when NO }} follows anywhere after it (system-prompt.spec.ts:644)" {
  let assembly = bare_assembly(
    [assembled("s", "shell ${X:-{{fallback} stays")],
    [],
    variables([]),
  )
  assert_eq(render(assembly), "shell ${X:-{{fallback} stays")
}

///|
test "throws on a mangled reference with a }} still following (system-prompt.spec.ts:654)" {
  let extra_braces = bare_assembly(
    [assembled("s", "{{{model}}}")],
    [],
    variables([("model", Some("m"))]),
  )
  assert_true(
    expect_err(@system_prompt.render_prompt(extra_braces)).has_prefix(
      "malformed prompt variable reference at",
    ),
  )
  let nested = bare_assembly(
    [assembled("s", "x {{a{b}} y {{model}}")],
    [],
    variables([("model", Some("m"))]),
  )
  assert_true(
    expect_err(@system_prompt.render_prompt(nested)).has_prefix(
      "malformed prompt variable reference at",
    ),
  )
}

///|
test "rejects an unregistered name even when it is spelled like a prototype property (system-prompt.spec.ts:666)" {
  // `in` would find Object.prototype.constructor in TS and splice function
  // source into the prompt. The port's map has no prototype chain, so this
  // reduces to the plain unregistered-name case — same rejection, same reason.
  let assembly = bare_assembly(
    [assembled("s", "on {{constructor}}")],
    [],
    variables([("model", Some("m"))]),
  )
  assert_true(
    expect_err(@system_prompt.render_prompt(assembly)).has_prefix(
      "unknown prompt variable \"{{constructor}}\"",
    ),
  )
}

///|
test "a variable named like a prototype property works once actually registered (system-prompt.spec.ts:677)" {
  let (_ctx, prompt) = mount()
  let _ = prompt.section(section_of("s", 0.0, "{{constructor}}"))
  let _ = prompt.variable("constructor", fn(_context) { Some("own-value") })
  assert_eq(
    rendered(prompt),
    "You are an AI agent powered by DeepSeek Harness.\n\nown-value",
  )
}

///|
test "never re-scans substituted values (system-prompt.spec.ts:685)" {
  let assembly = bare_assembly(
    [assembled("s", "v = {{model}}!")],
    [],
    variables([("model", Some("literal {{sneaky}} inside"))]),
  )
  assert_eq(render(assembly), "v = literal {{sneaky}} inside!")
}

///|
test "renders the environment after guidance and reports its strict interpolation errors (system-prompt.spec.ts:86)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "Model {{model}}.",
    persona_suffix: "Workspace {{cwd}}.",
  })
  let _ = prompt.variable("model", fn(_context) { Some("m") })
  let _ = prompt.section(section_of("guidance", 100.0, "Use tools."))
  let unresolved = expect_ok(prompt.assemble())
  assert_eq(
    expect_err(@system_prompt.render_prompt(unresolved)),
    "unknown prompt variable \"{{cwd}}\" in section \"deployment:persona-suffix\"; registered variables: model",
  )
  let _ = prompt.variable("cwd", fn(_context) { Some("/work") })
  assert_eq(
    rendered(prompt),
    "You are an AI agent powered by DeepSeek Harness.\n\nModel m.\n\nUse tools.\n\nWorkspace /work.",
  )
}

///|
test "keeps reusable instructions identical across local environments (system-prompt.spec.ts:44)" {
  let (_ctx, prompt) = mount(config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "Model {{model}}.",
    persona_suffix: "In {{cwd}} on {{platform}}.",
  })
  let environment : Ref[Map[String, String]] = {
    val: variables_map([
      ("model", "model-a"),
      ("cwd", "/alice/project"),
      ("platform", "darwin"),
      ("source", "/alice/dsh"),
      ("url", "http://127.0.0.1:3080"),
    ]),
  }
  for key in ["model", "cwd", "platform", "source", "url"] {
    let _ = prompt.variable(key, fn(_context) { environment.val.get(key) })
  }
  // The reusable placements, registered in reverse so the assertion pins the
  // ORDER rather than the registration sequence.
  let reusable : Array[String] = []
  for name in @system_prompt.section_order_names() {
    if ![
        "HARNESS_IDENTITY", "DEPLOYMENT_PERSONA_PREFIX", "HARNESS_SOURCE", "WEB_SURFACE",
        "DEPLOYMENT_PERSONA_SUFFIX",
      ].contains(name) {
      reusable.push(name)
    }
  }
  let mut index = reusable.length() - 1
  while index >= 0 {
    let name = reusable[index]
    let _ = prompt.section(
      section_of(
        name,
        @system_prompt.section_order(name).unwrap().to_double(),
        name,
      ),
    )
    index = index - 1
  }
  let _ = prompt.section(
    @system_prompt.PromptSection::new(
      "source",
      @system_prompt.section_order("HARNESS_SOURCE").unwrap().to_double(),
      @system_prompt.PromptText::Dynamic(fn(_context) {
        environment.val.get("source").unwrap()
      }),
    ),
  )
  let _ = prompt.section(
    @system_prompt.PromptSection::new(
      "web",
      @system_prompt.section_order("WEB_SURFACE").unwrap().to_double(),
      @system_prompt.PromptText::Dynamic(fn(_context) {
        environment.val.get("url").unwrap()
      }),
    ),
  )
  let identity = "You are an AI agent powered by DeepSeek Harness."
  let prefix = identity +
    "\n\nModel model-a.\n\n" +
    reusable.join("\n\n") +
    "\n\n"
  let first = rendered(prompt)
  assert_eq(
    first,
    prefix +
    "/alice/dsh\n\nhttp://127.0.0.1:3080\n\nIn /alice/project on darwin.",
  )
  environment.val = variables_map([
    ("model", "model-a"),
    ("cwd", "C:/bob/project"),
    ("platform", "win32"),
    ("source", "C:/bob/dsh"),
    ("url", "http://127.0.0.1:4080"),
  ])
  let second = rendered(prompt)
  assert_eq(
    second,
    prefix +
    "C:/bob/dsh\n\nhttp://127.0.0.1:4080\n\nIn C:/bob/project on win32.",
  )
  environment.val = variables_map([
    ("model", "model-b"),
    ("cwd", "C:/bob/project"),
    ("platform", "win32"),
    ("source", "C:/bob/dsh"),
    ("url", "http://127.0.0.1:4080"),
  ])
  assert_eq(
    rendered(prompt),
    second.replace(old="Model model-a.", new="Model model-b."),
  )
}
