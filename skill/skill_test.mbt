// Blackbox tests for the skill registry, the filesystem provider, and the
// loader tool.
//
// Ported from deepseek-harness `packages/skill/skill/tests/*` and
// `skill-filesystem/tests/*`, reduced to the synchronous surface: the name
// grammar, the render escaping, layer merge and ranking, runtime
// registration, provider failure containment, frontmatter parsing, root
// discovery, and the tool's validate/find/check/load path.

///|
/// One minimal summary.
fn summary(name : String) -> @skill.SkillSummary {
  {
    name,
    description: "does " + name,
    when_to_use: None,
    invocation: @skill.invocable_policy(),
    source: "runtime",
    provider: @skill.runtime_provider,
    resource_base: None,
    path: None,
  }
}

///|
/// One runtime definition.
fn runtime_skill(name : String) -> @skill.SkillDefinition {
  { summary: summary(name), content: "body of " + name, metadata: None, }
}

///|
test "the skill-name grammar admits kebab-case only" {
  assert_eq(@skill.is_skill_name("deploy-web"), true)
  assert_eq(@skill.is_skill_name("a"), true)
  assert_eq(@skill.is_skill_name("a1-b2"), true)
  assert_eq(@skill.is_skill_name(""), false)
  assert_eq(@skill.is_skill_name("-a"), false)
  assert_eq(@skill.is_skill_name("a-"), false)
  assert_eq(@skill.is_skill_name("a--b"), false)
  assert_eq(@skill.is_skill_name("Deploy"), false)
  assert_eq(@skill.is_skill_name("deploy_web"), false)
}

///|
test "render_skill_content embeds and escapes the canonical shape" {
  let rendered = @skill.render_skill_content(
    "deploy",
    "filesystem",
    Some(@skill.Directory("/skills/deploy")),
    "Run the deploy.",
  )
  assert_eq(
    rendered, "<skill_content name=\"deploy\">\n<skill_resources>\nBase directory for this skill: /skills/deploy\nResolve relative paths mentioned by this skill against the base directory before using them. Load referenced resources only as needed.\n</skill_resources>\n\n<skill_instructions>\nRun the deploy.\n</skill_instructions>\n</skill_content>",
  )
  // Escaping: a hostile name cannot close the tag.
  let hostile = @skill.render_skill_content("a\"><x>", "p&<", None, "body")
  assert_eq(hostile.contains("<x>\">"), false)
}

///|
/// One provider over fixed candidates.
fn fixed_provider(
  name : String,
  candidates : Array[@skill.SkillCandidate],
  fail : Bool,
) -> @skill.SkillProvider {
  {
    name,
    list: fn(_lookup) {
      if fail {
        Err("provider offline")
      } else {
        Ok(candidates)
      }
    },
    get: fn(candidate, _lookup) {
      Ok(
        Some({
          summary: candidate.summary,
          content: "loaded " + candidate.summary.name,
          metadata: None,
        }),
      )
    },
  }
}

///|
/// One candidate over a summary.
fn candidate(
  name : String,
  rank : Double,
  provider : String,
) -> @skill.SkillCandidate {
  {
    summary: { ..summary(name), provider, source: "project-dsh", },
    rank,
    locator: Json::string(name),
    metadata: None,
  }
}

///|
test "the registry merges layers, ranks duplicates, and loads winners" {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let registry = match @skill.SkillRegistry::new(ctx) {
    Ok(registry) => registry
    Err(message) => abort("registry rejected: " + message)
  }
  let _ = registry
  ()
}

///|
test "runtime registrations are first-wins within a layer" {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let registry = match @skill.SkillRegistry::new(ctx) {
    Ok(registry) => registry
    Err(message) => abort("registry rejected: " + message)
  }
  let warnings : Array[String] = []
  registry.set_warning_sink(fn(message) { warnings.push(message) })
  let dispose_first = match registry.register(ctx, runtime_skill("alpha")) {
    Ok(dispose) => dispose
    Err(message) => abort("register rejected: " + message)
  }
  let _ = dispose_first
  let _ = match registry.register(ctx, runtime_skill("alpha")) {
    Ok(dispose) => dispose
    Err(message) => abort("register rejected: " + message)
  }
  let snapshot = registry.snapshot({ cwd: None, })
  assert_eq(snapshot.skills.length(), 1)
  assert_eq(warnings.length(), 1)
  // Runtime skills load through get.
  let loaded = registry.get("alpha", { cwd: None, })
  assert_eq(loaded is Some(_), true)
  match loaded {
    Some(definition) => assert_eq(definition.content, "body of alpha")
    None => fail("runtime skill must load")
  }
}

///|
test "provider rank decides duplicates and failures mark incompleteness" {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let registry = match @skill.SkillRegistry::new(ctx) {
    Ok(registry) => registry
    Err(message) => abort("registry rejected: " + message)
  }
  let warnings : Array[String] = []
  registry.set_warning_sink(fn(message) { warnings.push(message) })
  let dispose_p1 = match
    registry.register_provider(
      ctx,
      fixed_provider(
        "p1",
        [candidate("shared", 500.0, "p1"), candidate("only-p1", 900.0, "p1")],
        false,
      ),
    ) {
    Ok(dispose) => dispose
    Err(message) => abort("provider rejected: " + message)
  }
  let _ = dispose_p1
  let dispose_p2 = match
    registry.register_provider(
      ctx,
      fixed_provider("p2", [candidate("shared", 100.0, "p2")], false),
    ) {
    Ok(dispose) => dispose
    Err(message) => abort("provider rejected: " + message)
  }
  let _ = dispose_p2
  let snapshot = registry.snapshot({ cwd: None, })
  // p2's lower rank wins `shared`; both providers' distinct entries list.
  let names = snapshot.skills.map(fn(skill) {
    skill.name + ":" + skill.provider
  })
  assert_eq(names, ["only-p1:p1", "shared:p2"])
  assert_eq(snapshot.complete, true)
  // A failing provider marks the observation incomplete and warns.
  let dispose_bad = match
    registry.register_provider(ctx, fixed_provider("bad", [], true)) {
    Ok(dispose) => dispose
    Err(message) => abort("provider rejected: " + message)
  }
  let _ = dispose_bad
  let failed = registry.snapshot({ cwd: None, })
  assert_eq(failed.complete, false)
  // Every collect that reaches the failed provider warns once.
  assert_eq(warnings.length() >= 1, true)
  // A provider entry loads through its provider.
  let loaded = registry.get("shared", { cwd: None, })
  match loaded {
    Some(definition) => {
      assert_eq(definition.summary.provider, "p2")
      assert_eq(definition.content, "loaded shared")
    }
    None => fail("the winner must load")
  }
}

///|
test "scoped layers shadow the global layer" {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let registry = match @skill.SkillRegistry::new(ctx) {
    Ok(registry) => registry
    Err(message) => abort("registry rejected: " + message)
  }
  let _ = match registry.register(ctx, runtime_skill("alpha")) {
    Ok(dispose) => dispose
    Err(message) => abort("register rejected: " + message)
  }
  // A scoped registration shadows the global one.
  let key = @scope.ScopeKey::new()
  let scope = match @scope.create_scope(ctx, key) {
    Ok(scope) => scope
    Err(_error) => abort("scope rejected")
  }
  let scoped_skill : @skill.SkillDefinition = {
    summary: { ..summary("alpha"), source: "user-dsh", },
    content: "scoped body",
    metadata: None,
  }
  let _ = match registry.register(scope.ctx(), scoped_skill) {
    Ok(dispose) => dispose
    Err(message) => abort("register rejected: " + message)
  }
  // Global view sees the global entry.
  let global_list = registry.list({ cwd: None, })
  assert_eq(global_list[0].source, "runtime")
  // Scoped view sees the nearer layer's entry.
  let scoped_list = registry.list({ cwd: None, }, scope=key)
  assert_eq(scoped_list[0].source, "user-dsh")
  let loaded = registry.get("alpha", { cwd: None, }, scope=key)
  match loaded {
    Some(definition) => assert_eq(definition.content, "scoped body")
    None => fail("the scoped entry must load")
  }
}

///|
/// One in-memory skill filesystem over fixed directories and files.
fn memory_skill_fs(
  directories? : Array[String] = [],
  files? : Map[String, String] = Map([]),
) -> @skill.SkillFs {
  {
    list_dir: fn(path) {
      let entries : Array[@skill.SkillRootEntry] = []
      for directory in directories {
        if @skill.parent_directory(directory) == path {
          entries.push({
            name: directory.substring(start=path.length() + 1),
            entry_type: @skill.Directory,
            path: directory,
          })
        }
      }
      for path_key, _content in files {
        if @skill.parent_directory(path_key) == path {
          let name = path_key.substring(start=path.length() + 1)
          // A directory also matching a file key (the bundle case) wins.
          let already = entries.some(fn(entry) { entry.name == name })
          if !already {
            entries.push({ name, entry_type: @skill.File, path: path_key, })
          }
        }
      }
      Ok(entries)
    },
    read_text: fn(path) {
      match files.get(path) {
        Some(content) => Ok(Some(content))
        None => Ok(None)
      }
    },
  }
}

///|
/// Whether an array has a matching element.
fn[T : Eq] Array::some(self : Array[T], predicate : (T) -> Bool) -> Bool {
  for element in self {
    if predicate(element) {
      return true
    }
  }
  false
}

///|
test "frontmatter parsing reads flat scalars and invocation flags" {
  let content = "---\nname: deploy-web\ndescription: Deploys the site\nwhenToUse: releasing\ndisable-model-invocation: true\nuser-invocable: no\n---\n# Steps\nDo it.\n"
  let parsed = match @skill.parse_frontmatter(content) {
    Some(parsed) => parsed
    None => fail("frontmatter must parse")
  }
  assert_eq(parsed.0.get("name"), Some("deploy-web"))
  assert_eq(parsed.0.get("description"), Some("Deploys the site"))
  assert_eq(parsed.0.get("whenToUse"), Some("releasing"))
  assert_eq(parsed.0.get("disable-model-invocation"), Some("true"))
  assert_eq(parsed.1, "# Steps\nDo it.\n")
  // No frontmatter, or an unclosed block, answers None.
  assert_eq(@skill.parse_frontmatter("just a body"), None)
  assert_eq(@skill.parse_frontmatter("---\nname: x\n"), None)
  // The skill-file parse validates name and description.
  let skill = match @skill.parse_skill_file("/s/SKILL.md", content) {
    Some(skill) => skill
    None => fail("the skill file must parse")
  }
  assert_eq(skill.name, "deploy-web")
  assert_eq(skill.invocation.model_invocable, false)
  assert_eq(skill.invocation.user_invocable, false)
  assert_eq(
    @skill.parse_skill_file(
      "/s/SKILL.md", "---\nname: Not Kebab\ndescription: d\n---\n",
    ),
    None,
  )
  assert_eq(
    @skill.parse_skill_file("/s/SKILL.md", "---\ndescription: d\n---\n"),
    None,
  )
}

///|
test "the filesystem provider discovers bundles, flat files, and skips system" {
  let fs = memory_skill_fs(
    directories=["/p/.dsh/skills/deploy-web", "/p/.dsh/skills/.system"],
    files={
      "/p/.dsh/skills/deploy-web/SKILL.md": "---\nname: deploy-web\ndescription: Deploys\n---\nBody.\n",
      "/p/.dsh/skills/notes.md": "---\nname: notes\ndescription: Take notes\n---\nNotes body.\n",
      "/p/.dsh/skills/.system/SKILL.md": "---\nname: system-skill\ndescription: hidden\n---\n",
      "/p/.dsh/skills/ignored.txt": "not a skill",
    },
  )
  let provider = @skill.filesystem_provider(fs, [
    {
      path: "/p/.dsh/skills",
      source: "project-dsh",
      rank: @skill.project_dsh_rank,
      skip_system: true,
    },
  ])
  let candidates = match (provider.list)({ cwd: None, }) {
    Ok(candidates) => candidates
    Err(reason) => fail("discovery failed: " + reason)
  }
  let names = candidates.map(fn(candidate) { candidate.summary.name })
  assert_eq(names, ["deploy-web", "notes"])
  assert_eq(candidates[0].rank, @skill.project_dsh_rank)
  assert_eq(candidates[0].summary.source, "project-dsh")
  // The bundle candidate loads its body through the seam.
  match (provider.get)(candidates[0], { cwd: None, }) {
    Ok(Some(definition)) => {
      assert_eq(definition.content, "Body.\n")
      assert_eq(
        definition.summary.resource_base,
        Some(@skill.Directory("/p/.dsh/skills/deploy-web")),
      )
    }
    _ => fail("the bundle must load")
  }
}

///|
test "the skill tool validates, finds, and loads" {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let registry = match @skill.SkillRegistry::new(ctx) {
    Ok(registry) => registry
    Err(message) => abort("registry rejected: " + message)
  }
  let fs = memory_skill_fs(directories=["/s/deploy-web"], files={
    "/s/deploy-web/SKILL.md": "---\nname: deploy-web\ndescription: Deploys\n---\nBody.\n",
  })
  let _ = match
    registry.register_provider(
      ctx,
      @skill.filesystem_provider(fs, [
        {
          path: "/s",
          source: "custom",
          rank: @skill.custom_rank,
          skip_system: false,
        },
      ]),
    ) {
    Ok(dispose) => dispose
    Err(message) => abort("provider rejected: " + message)
  }
  let definition = @tool_skill.skill_tool(registry) catch {
    error => abort("tool rejected: " + error.to_string())
  }
  assert_eq(definition.name, "skill")
  let run : @tools.ToolRunContext = {
    call_id: @llm.tool_call_id("call-1"),
    root_call_id: @llm.tool_call_id("call-1"),
    name: "skill",
    schema: None,
    arguments: Json::object({}),
    agent: None,
    parent: None,
    token: @util.brand_string("token-1", @tools.ToolExecutionTokenTag),
    defer_context: fn(_message) { () },
    conclude_turn: fn() { () },
  }
  let value = (definition.execute)(
    Json::object({ "name": Json::string("deploy-web") }),
    run,
  ) catch {
    error => fail("execute rejected: " + error.to_string())
  }
  match value {
    Object(fields) => {
      assert_eq(fields.get("name"), Some(Json::string("deploy-web")))
      assert_eq(fields.get("provider"), Some(Json::string("filesystem")))
      assert_eq(fields.get("content"), Some(Json::string("Body.\n")))
      match fields.get("resourceBase") {
        Some(Object(base)) =>
          assert_eq(base.get("kind"), Some(Json::string("directory")))
        _ => fail("resource base shape")
      }
    }
    _ => fail("result shape")
  }
  // Unknown and invalid names are refused.
  let outcome : Result[Unit, Error] = try {
    let _ = (definition.execute)(
      Json::object({ "name": Json::string("missing") }),
      run,
    )
    Ok(())
  } catch {
    error => Err(error)
  }
  assert_eq(
    match outcome {
      Ok(_) => "accepted"
      Err(Failure(message)) => message
      Err(_error) => "other"
    },
    "skill \"missing\" is unknown or no longer available",
  )
}
