// Shared builders for the system-prompt blackbox suites.
//
// Every helper here exists to keep a test body reading as the behavior it
// describes. The mount/at pair is the port's form of `ctx.systemPrompt`: TS
// reaches the registry through Cordis's tracker
// (`vendor/cordis/src/service.ts:42-59`), which rewrites the instance's `ctx`
// to whichever context performed the read. The ported `Service` is a plain
// record, so `at(ctx)` is that rewrite and `mount` is `ctx.plugin(SystemPrompt)`.

///|
/// The host's service value type for these tests: one enum covering the
/// services a context holds, which is how the port replaces TS's `any` service
/// values (`cordis/context_test.mbt:13` uses the same shape).
enum TestService {
  Prompt(@system_prompt.SystemPrompt[TestService])
  /// Some other service a context may hold instead, so a test can prove the
  /// `systemPrompt` name is resolved by value and not by name alone.
  Other
}

///|
/// Unwrap a registration the test expects to succeed.
fn[T] expect_ok(result : Result[T, String]) -> T {
  match result {
    Ok(value) => value
    Err(message) => {
      println("unexpected rejection: \{message}")
      abort("expected the call to succeed")
    }
  }
}

///|
/// Unwrap a rejection the test expects, reporting the message.
fn[T] expect_err(result : Result[T, String]) -> String {
  match result {
    Err(message) => message
    Ok(_) => abort("expected the call to be rejected")
  }
}

///|
/// The one handle a context's `systemPrompt` service carries.
fn unwrap_prompt(
  service : TestService,
) -> @system_prompt.SystemPrompt[TestService]? {
  match service {
    Prompt(prompt) => Some(prompt)
    Other => None
  }
}

///|
/// Build a registry on a fresh context and register it as the context's
/// `systemPrompt` service.
/// Source: `system-prompt.spec.ts:35-38` — `await ctx.plugin(SystemPrompt, config)`.
fn mount(
  config? : @system_prompt.PromptConfig,
) -> (@cordis.Context[TestService], @system_prompt.SystemPrompt[TestService]) {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let prompt = match config {
    Some(config) => expect_ok(@system_prompt.SystemPrompt::new(ctx, config~))
    None => expect_ok(@system_prompt.SystemPrompt::new(ctx))
  }
  let _ = prompt.register(fn(prompt) { Prompt(prompt) })
  (ctx, prompt)
}

///|
/// The registry as seen from `ctx` — the port of `ctx.systemPrompt`.
/// Source: `system-prompt.spec.ts:36` — a service read through the context.
fn prompt_of(
  ctx : @cordis.Context[TestService],
) -> @system_prompt.SystemPrompt[TestService] {
  match @system_prompt.SystemPrompt::from_context(ctx, unwrap_prompt) {
    Some(prompt) => prompt
    None => abort("this context does not resolve a systemPrompt service")
  }
}

///|
/// Mint one scope under `ctx`.
/// Source: `scoped.spec.ts:14-21` `mintScope` — `createScope(inner, { name })`,
/// including the mount that gives the scope a fiber to dispose.
fn mint_scope(ctx : @cordis.Context[TestService]) -> @scope.Scope[TestService] {
  let key = @scope.ScopeKey::new()
  match @scope.create_scope(ctx, key) {
    Ok(scope) => scope
    // A `Cycle` or `AlreadyBound` rejection is impossible for a freshly minted
    // key with no parent; a `Mount` failure would be the context's own.
    Err(_) => abort("expected the scope to mount")
  }
}

///|
/// The key a minted scope was created under.
/// Source: `scoped.spec.ts:26-30` `scopeKeyOf` — `scopeOf(scope.ctx)`, which
/// never answers `None` for a context the scope itself minted.
fn scope_key(scope : @scope.Scope[TestService]) -> @scope.ScopeKey {
  match @scope.scope_of(scope.ctx()) {
    Some(key) => key
    None => abort("a minted scope must carry its own key")
  }
}

///|
/// One tool schema whose parameters are a lossless-JSON object.
/// Source: `tool-order.spec.ts:6-8` `tool`.
fn tool(name : String, description? : String = "") -> @llm.ToolSchema {
  let description = if description == "" { name } else { description }
  {
    defer_loading: false,
    name,
    description,
    parameters: Json::object({
      "type": Json::string("object"),
      "properties": Json::object({}),
    }),
  }
}

///|
/// The `parameters` object of a tool, as a JSON map, for mutation probes.
fn parameters_of(tool : @llm.ToolSchema) -> Map[String, Json] {
  match tool.parameters {
    Json::Object(fields) => fields
    _ => abort("a built tool's parameters are always an object")
  }
}

///|
/// A schema provider returning a fixed list.
/// Source: `tool-order.spec.ts:29` — `ctx.systemPrompt.tools(() => ({ schemas }))`.
fn schemas_of(schemas : Array[@llm.ToolSchema]) -> @system_prompt.ToolProvider {
  fn(_context) { @system_prompt.ToolProviderResult::new(schemas) }
}

///|
/// A schema provider splitting the visible set from the pre-restriction names.
/// Source: `scoped.spec.ts:194-197` — `{ schemas, knownNames }`.
fn restricted_schemas(
  schemas : Array[@llm.ToolSchema],
  known_names : Array[String],
) -> @system_prompt.ToolProvider {
  fn(_context) { @system_prompt.ToolProviderResult::new(schemas, known_names~) }
}

///|
/// A static prompt section.
/// Source: `system-prompt.spec.ts:169` — `{ name, order, text }`.
fn section_of(
  name : String,
  order : Double,
  text : String,
) -> @system_prompt.PromptSection {
  @system_prompt.PromptSection::new(
    name,
    order,
    @system_prompt.PromptText::Static(text),
  )
}

///|
/// A static dynamic-context contribution.
/// Source: `system-prompt.spec.ts:171` — `{ name, order, text }`.
fn context_of(
  name : String,
  order : Double,
  text : String,
) -> @system_prompt.PromptContext {
  @system_prompt.PromptContext::new(
    name,
    order,
    @system_prompt.PromptText::Static(text),
  )
}

///|
/// The rendered prompt of an assembly the test expects to succeed.
/// Source: `system-prompt.spec.ts:63` — `renderPrompt(await assemble())`.
fn rendered(prompt : @system_prompt.SystemPrompt[TestService]) -> String {
  let assembly = expect_ok(prompt.assemble())
  expect_ok(@system_prompt.render_prompt(assembly))
}

///|
/// The section names of an assembly, in order.
fn section_names(assembly : @system_prompt.PromptAssembly) -> Array[String] {
  let names : Array[String] = []
  for section in assembly.sections {
    names.push(section.name)
  }
  names
}

///|
/// The section names of a waterfall presentation, in order — the listener-side
/// counterpart of `section_names`, since the two records are distinct types.
fn presentation_section_names(
  assembly : @system_prompt.PromptPresentation,
) -> Array[String] {
  let names : Array[String] = []
  for section in assembly.sections {
    names.push(section.name)
  }
  names
}

///|
/// The names of an assembly's tools, in order.
/// Source: `tool-order.spec.ts:16-18` `names`.
fn tool_names(assembly : @system_prompt.PromptAssembly) -> Array[String] {
  let names : Array[String] = []
  for tool in assembly.tools {
    names.push(tool.name)
  }
  names
}

///|
/// Every assembly carries the plugin's own built-ins, which tests about
/// registry MECHANICS strip to stay focused on their own sections.
/// Source: `system-prompt.spec.ts:14` `BUILT_IN`.
let built_in : Array[String] = [
  "harness:identity", "deployment:persona-prefix", "deployment:persona-suffix",
]

///|
/// The contributed sections of an assembly, without the built-ins.
/// Source: `system-prompt.spec.ts:29-31` `contributed`.
fn contributed(
  assembly : @system_prompt.PromptAssembly,
) -> Array[@system_prompt.AssembledSection] {
  let sections : Array[@system_prompt.AssembledSection] = []
  for section in assembly.sections {
    if !built_in.contains(section.name) {
      sections.push(section)
    }
  }
  sections
}

///|
/// A map of prompt variables, in the order given.
fn variables(pairs : Array[(String, String?)]) -> Map[String, String?] {
  let map : Map[String, String?] = Map([])
  for pair in pairs {
    map[pair.0] = pair.1
  }
  map
}

///|
/// An assembly built by hand, for the pure renderer cases that never run a
/// registry.
/// Source: `system-prompt.spec.ts:430-438` — a `PromptAssembly` literal.
fn bare_assembly(
  sections : Array[@system_prompt.AssembledSection],
  contexts : Array[@system_prompt.AssembledContext],
  variables : Map[String, String?],
) -> @system_prompt.PromptAssembly {
  {
    sections,
    contexts,
    tools: [],
    variables,
    system_updates: fn(_retry) { Ok([]) },
  }
}

///|
/// One resolved section.
/// Source: `system-prompt.spec.ts:431` — `{ name, text }`.
fn assembled(
  name : String,
  text : String,
  order? : Double = 10210.0,
) -> @system_prompt.AssembledSection {
  {
    name,
    complete: None,
    order,
    text,
    interpolate: None,
    replacement: None,
    retire: false,
  }
}

///|
/// One resolved dynamic context contribution.
/// Source: `system-prompt.spec.ts:456` — `{ name, text }`.
fn assembled_context(
  name : String,
  text : String,
) -> @system_prompt.AssembledContext {
  { name, text, interpolate: None, }
}

///|
/// The rendered prompt of a hand-built assembly.
fn render(assembly : @system_prompt.PromptAssembly) -> String {
  expect_ok(@system_prompt.render_prompt(assembly))
}

///|
/// The rendered runtime-context snapshot of a hand-built assembly.
fn snapshot(assembly : @system_prompt.PromptAssembly) -> String {
  expect_ok(@system_prompt.render_context_snapshot(assembly))
}

///|
/// A plain string map, in the order given.
fn variables_map(pairs : Array[(String, String)]) -> Map[String, String] {
  let map : Map[String, String] = Map([])
  for pair in pairs {
    map[pair.0] = pair.1
  }
  map
}

///|
/// Mount a child plugin on `ctx` whose `apply` registers prompt contributions
/// through the plugin's own context.
/// Source: `system-prompt.spec.ts:217-222` — `ctx.plugin(plugin)` followed by
/// `fiber.dispose()`. The port's plugin carries no `inject` declaration: the
/// dependency list only gates a fiber's activation, and the registry resolves
/// from any descendant context regardless.
fn mount_plugin(
  ctx : @cordis.Context[TestService],
  apply : (@cordis.Context[TestService]) -> Unit,
) -> @cordis.Fiber[TestService] {
  let plugin = @cordis.Plugin::new("contributor", fn(inner, _config) {
    apply(inner)
  })
  match ctx.registry().plugin(ctx, plugin) {
    Ok(fiber) => fiber
    Err(_) => abort("expected the plugin to mount")
  }
}

///|
/// The placement of every repository prompt section, in declaration order.
fn section_orders() -> Array[Double] {
  let orders : Array[Double] = []
  for name in @system_prompt.section_order_names() {
    match @system_prompt.section_order(name) {
      Some(order) => orders.push(order.to_double())
      None => abort("a declared placement name must resolve")
    }
  }
  orders
}

///|
/// The placement of every repository runtime context, in declaration order.
fn context_orders() -> Array[Double] {
  let orders : Array[Double] = []
  for name in @system_prompt.context_order_names() {
    match @system_prompt.context_order(name) {
      Some(order) => orders.push(order.to_double())
      None => abort("a declared placement name must resolve")
    }
  }
  orders
}
