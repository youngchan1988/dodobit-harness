// Shared builders and assertions for the `tools` blackbox suite.
//
// The cases themselves live in `json_schema_test.mbt`, `schema_test.mbt` and
// `fixture_test.mbt`, each named with the `deepseek-harness` line it comes
// from. This file only holds the shapes those cases construct.

///|
/// One JSON string.
fn jstr(value : String) -> Json {
  Json::string(value)
}

///|
/// One JSON number.
fn jnum(value : Double) -> Json {
  Json::number(value)
}

///|
/// One JSON object over already-built fields.
fn jobj(schema : Map[String, Json]) -> Json {
  Json::object(schema)
}

///|
/// One JSON array over already-built items.
fn jarr(items : Array[Json]) -> Json {
  Json::array(items)
}

///|
/// A JSON array of strings — the `enum` and `required` payloads.
fn strings(values : Array[String]) -> Json {
  let items : Array[Json] = []
  for value in values {
    items.push(Json::string(value))
  }
  Json::array(items)
}

///|
/// The violations of one rejected schema, or an abort when it was accepted.
///
/// Source: `json-schema.spec.ts:22` `violationsOf` — the same
/// assert-or-report shape, with the report swapped for an abort because a
/// MoonBit test has no `expect` to fail.
fn violations_of(schema : Json, object_root? : Bool = false) -> Array[String] {
  try {
    if object_root {
      @tools.assert_object_json_schema(schema)
    } else {
      @tools.assert_supported_json_schema(schema)
    }
    abort("expected schema rejection")
  } catch {
    @tools.JsonSchemaError(violations) => violations
  }
}

///|
/// The rejection message of one refused value schema, or `"accepted"`.
///
/// Source: `schema.spec.ts:77` — `expect(() => ...).toThrow(JsonSchemaError)`,
/// read for what it says rather than only for that it threw.
fn schema_rejection(spec : Json) -> String {
  try {
    let _ = @tools.value_schema_spec_to_json_schema(spec)
    "accepted"
  } catch {
    error => error.message()
  }
}

///|
/// The rejection message of one refused parameter schema.
fn parameters_rejection(spec : Json) -> String {
  try {
    let _ = @tools.parameter_schema_spec_to_json_schema(spec)
    "accepted"
  } catch {
    error => error.message()
  }
}

///|
/// The rejection message of one refused argument validation.
fn args_rejection(spec : Json, args : Json) -> String {
  try {
    let _ = @tools.validate_args(spec, args)
    "accepted"
  } catch {
    error => error.message()
  }
}

///|
/// An output declaration whose render is the canonical value as one text block.
fn text_output(schema : Json) -> @tools.ToolOutputDefinition {
  {
    schema,
    render: fn(_args, value) { [@llm.Text({ text: value.stringify(), })] },
    presentation_meta: None,
  }
}

///|
/// A context for the callbacks that take one, for the suites that invoke a
/// tool body directly rather than through the registry.
///
/// The two registry callbacks are inert here: a body driven outside the
/// pipeline has no result to defer into or conclude, and every case that cares
/// about either runs the call through `execute`.
fn run_context() -> @tools.ToolRunContext {
  {
    call_id: @llm.tool_call_id("c1"),
    root_call_id: @llm.tool_call_id("c1"),
    name: "x",
    schema: None,
    arguments: Json::null(),
    agent: None,
    parent: None,
    token: @tools.tool_execution_token("standalone"),
    defer_context: fn(_context) { () },
    conclude_turn: fn() { () },
  }
}

// ---- Registry suite support ----
//
// The mount/at pair is the port's form of `ctx.tools`, `prompt_of` the form of
// `ctx.systemPrompt`: TS reaches both registries through Cordis's tracker
// (`vendor/cordis/src/service.ts:42-59`), which rewrites the instance's `ctx`
// to whichever context performed the read. The ported `Service` is a plain
// record, so `ToolRuntime::from_context` performs that rewrite and `mount` is
// `ctx.plugin(SystemPrompt)` followed by `ctx.plugin(ToolRuntime)`.

///|
/// The host's service value type for the registry suite: one enum covering the
/// services a context holds.
enum TestService {
  Prompt(@system_prompt.SystemPrompt[TestService])
  Tools(@tools.ToolRuntime[TestService])
  /// The approval channel a context may hold, so the ask-routing suite can
  /// mount one under the name the registry reads.
  /// Source: `tools.spec.ts:734-745` — `await ctx.plugin(ApprovalService)`.
  Approval(@tools.ApprovalService)
  /// Some other service a context may hold instead, so a test can prove a name
  /// is resolved by value and not by name alone.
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
/// Unwrap a service registration the test expects to succeed.
fn expect_registered(
  result : Result[@cordis.Disposable, @cordis.RegistryError],
) -> @cordis.Disposable {
  match result {
    Ok(dispose) => dispose
    Err(_) => abort("expected the service to register")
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
    Tools(_) => None
    Approval(_) => None
  }
}

///|
/// The one handle a context's `tools` service carries.
fn unwrap_tools(service : TestService) -> @tools.ToolRuntime[TestService]? {
  match service {
    Tools(runtime) => Some(runtime)
    Other => None
    Prompt(_) => None
    Approval(_) => None
  }
}

///|
/// The one handle a context's `approval` service carries.
fn unwrap_approval(service : TestService) -> @tools.ApprovalService? {
  match service {
    Approval(approval) => Some(approval)
    Other => None
    Prompt(_) => None
    Tools(_) => None
  }
}

///|
/// The approval channel `ctx` holds under the name the registry reads, or
/// `None` when the deployment composed none — the port of
/// `ctx.get('approval')` (`index.ts:1701`).
fn approval_of_ctx(
  ctx : @cordis.Context[TestService],
) -> @tools.ApprovalService? {
  match ctx.get(@tools.approval_service_name) {
    Some(value) => unwrap_approval(value)
    None => None
  }
}

///|
/// The registry as seen from `ctx` — the port of `ctx.systemPrompt`.
fn prompt_of_ctx(
  ctx : @cordis.Context[TestService],
) -> @system_prompt.SystemPrompt[TestService]? {
  @system_prompt.SystemPrompt::from_context(ctx, unwrap_prompt)
}

///|
/// Build a registry on a fresh context and register it as that context's
/// `tools` service, with the `systemPrompt` dependency it reads at construction.
/// Source: `tools.spec.ts:28-33` — `await ctx.plugin(SystemPrompt); await
/// ctx.plugin(ToolRuntime)`.
fn mount(
  config? : @tools.ToolConfig,
  approval? : @tools.ApprovalService,
) -> (@cordis.Context[TestService], @tools.ToolRuntime[TestService]) {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let prompt = expect_ok(@system_prompt.SystemPrompt::new(ctx))
  let _ = expect_registered(prompt.register(fn(prompt) { Prompt(prompt) }))
  match approval {
    Some(approval) => {
      let _ = expect_registered(
        ctx.provide(@tools.approval_service_name, Approval(approval)),
      )
    }
    None => ()
  }
  // `approval_of` is always wired, even with no channel mounted: the resolver
  // is what makes an ask degrade to a denial rather than fail to compile, and
  // that degradation is half of the ask-routing contract.
  let runtime = match config {
    Some(config) =>
      expect_ok(
        @tools.ToolRuntime::new(
          ctx,
          prompt_of_ctx,
          approval_of=approval_of_ctx,
          config~,
        ),
      )
    None =>
      expect_ok(
        @tools.ToolRuntime::new(ctx, prompt_of_ctx, approval_of=approval_of_ctx),
      )
  }
  let _ = expect_registered(
    runtime.register_service(fn(runtime) { Tools(runtime) }),
  )
  (ctx, runtime)
}

///|
/// The registry as seen from `ctx` — the port of `ctx.tools`.
fn tools_of(
  ctx : @cordis.Context[TestService],
) -> @tools.ToolRuntime[TestService] {
  match @tools.ToolRuntime::from_context(ctx, unwrap_tools) {
    Some(runtime) => runtime
    None => abort("this context does not resolve a tools service")
  }
}

///|
/// The prompt registry as seen from `ctx`.
fn prompt_of(
  ctx : @cordis.Context[TestService],
) -> @system_prompt.SystemPrompt[TestService] {
  match prompt_of_ctx(ctx) {
    Some(prompt) => prompt
    None => abort("this context does not resolve a systemPrompt service")
  }
}

///|
/// Mint one scope under `ctx`.
/// Source: `scoped.spec.ts:14-21` `mintAgentScope` — `createScope(inner, key)`,
/// including the mount that gives the scope a fiber to dispose.
fn mint_scope(ctx : @cordis.Context[TestService]) -> @scope.Scope[TestService] {
  match @scope.create_scope(ctx, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_) => abort("expected the scope to mount")
  }
}

///|
/// The key a minted scope was created under.
fn scope_key(scope : @scope.Scope[TestService]) -> @scope.ScopeKey {
  match @scope.scope_of(scope.ctx()) {
    Some(key) => key
    None => abort("a minted scope must carry its own key")
  }
}

///|
/// Mint a child scope parented to `parent`, as a subagent's creation window
/// does. Source: `scoped.spec.ts:205-213`.
fn mint_child_scope(
  ctx : @cordis.Context[TestService],
  parent : @scope.ScopeKey,
) -> @scope.Scope[TestService] {
  match @scope.create_scope(ctx, @scope.ScopeKey::new(), parent~) {
    Ok(scope) => scope
    Err(_) => abort("expected the child scope to mount")
  }
}

///|
/// A tool definition with an object parameter schema that accepts anything.
/// Source: `scoped.spec.ts:42-55` `tool`.
fn plain_tool(
  name : String,
  description? : String = "",
  is_concurrency_safe? : (Json) -> Bool,
  defer_loading? : Bool = false,
) -> @tools.ToolDefinition raise Error {
  let description = if description == "" { name } else { description }
  @tools.define_tool({
    defer_loading,
    name,
    description,
    parameters: jobj({}),
    output: text_output(jobj({ "type": jstr("null") })),
    timeout_ms: None,
    is_concurrency_safe,
    present_call: None,
    present_result: None,
    finalize_content: None,
    project_content: None,
    execute: fn(_args, _exec) { Json::null() },
  })
}

///|
/// The names of one scope's readable schemas, in registry order.
fn schema_names(schemas : Array[@llm.ToolSchema]) -> Array[String] {
  let names : Array[String] = []
  for schema in schemas {
    names.push(schema.name)
  }
  names
}

///|
/// The names of one scope's visible schemas, sorted the way the spec's
/// `arr.sort()` sorts them.
///
/// `arr.map(...).sort()` with no comparator is the default JS sort, which
/// compares UTF-16 code units. MoonBit's builtin `Compare for String` is
/// shortlex instead, so `Array::sort` would order `read` before `capture`;
/// `@system_prompt.compare_names` is the code-unit comparator stage 4 wrote for
/// exactly this (see `system_prompt.mbt`'s `compare_names`).
fn sorted_schema_names(
  runtime : @tools.ToolRuntime[TestService],
  scope? : @scope.ScopeKey,
) -> Array[String] {
  let names = match scope {
    Some(scope) => schema_names(runtime.schemas(scope~))
    None => schema_names(runtime.schemas())
  }
  @system_prompt.stable_sort_by(names, @system_prompt.compare_names)
}

///|
/// A deterministic stand-in for a generated `tools:sdk` section.
///
/// The real renderers (`ts-types.ts`, `py-types.ts`) are not ported — see the
/// registry file header — so this stub stands in for the RENDERER, not for its
/// content: it emits one declaration line per schema in lexicographic name
/// order, which is the property the registry's own tests need (the section is
/// regenerated from the calling scope, byte-identical across unchanged
/// assemblies, and gated on the registered language).
fn stub_sdk_renderer(
  schemas : Array[@tools.ToolSdkSchema],
  _format : @tools.PtcProgramFormat,
) -> String {
  let raw : Array[String] = []
  for schema in schemas {
    raw.push(schema.name)
  }
  let names = @system_prompt.stable_sort_by(raw, @system_prompt.compare_names)
  let lines : Array[String] = ["declare const tools: {"]
  for name in names {
    lines.push("  " + name + ": unknown;")
  }
  lines.push("}")
  lines.join("\n")
}

///|
/// Register the stub renderers for the two shipped languages, so a test can
/// drive the whole `tools:sdk` path. Idempotent: registering again replaces the
/// entry.
fn install_stub_renderers() -> Unit {
  @tools.register_sdk_renderer("typescript", stub_sdk_renderer)
  @tools.register_sdk_renderer("python", stub_sdk_renderer)
}

///|
/// A PTC runtime seam naming one language.
fn runtime_seam(language : String) -> @tools.PtcRuntimeSeam {
  @tools.ptc_runtime_seam(language~)
}

///|
/// The names of one assembly's sections, in order.
fn section_names(assembly : @system_prompt.PromptAssembly) -> Array[String] {
  let names : Array[String] = []
  for section in assembly.sections {
    names.push(section.name)
  }
  names
}

///|
/// One assembly section's text, or `""` when the assembly carries no such
/// section.
fn section_text(
  assembly : @system_prompt.PromptAssembly,
  name : String,
) -> String {
  for section in assembly.sections {
    if section.name == name {
      return section.text
    }
  }
  ""
}

///|
/// The names of one assembly's tools, in order.
fn tool_names(assembly : @system_prompt.PromptAssembly) -> Array[String] {
  let names : Array[String] = []
  for tool in assembly.tools {
    names.push(tool.name)
  }
  names
}

///|
/// Assemble one scope and unwrap the result.
fn assemble_of(
  ctx : @cordis.Context[TestService],
  scope? : @scope.ScopeKey,
) -> Result[@system_prompt.PromptAssembly, String] {
  match scope {
    Some(scope) =>
      prompt_of(ctx).assemble(
        context=@system_prompt.AssembleContext::for_scope(scope),
      )
    None => prompt_of(ctx).assemble()
  }
}

///|
/// One scope's assembly, for a case that expects it to succeed. An assembly
/// that fails is a test bug here, the way a rejected `await` would be in TS.
fn assembly_of(
  ctx : @cordis.Context[TestService],
  scope? : @scope.ScopeKey,
) -> @system_prompt.PromptAssembly {
  expect_ok(assemble_of(ctx, scope?))
}

///|
/// Define one content-tool fixture, reporting a rejection as a test failure.
fn fixture(options : @tools.ContentToolFixtureOptions) -> @tools.ToolDefinition {
  @tools.define_content_tool_fixture(options) catch {
    error => {
      println("unexpected definition rejection: \{@llm.error_chain(error)}")
      abort("expected the fixture to define")
    }
  }
}

///|
/// A RAW definition, bypassing `define_tool`'s definition-time validation so a
/// test can reach `register`'s own guards.
/// Source: `tools.spec.ts:228-235` — the raw `ToolDefinition` literal the spec
/// registers directly.
fn raw_tool(
  name : String,
  output_schema : Json,
  timeout_ms? : Int,
) -> @tools.ToolDefinition {
  {
    name,
    description: name,
    parameters: jobj({ "type": jstr("object"), "properties": jobj({}) }),
    defer_loading: false,
    output: {
      schema: output_schema,
      render: fn(_args, _value) { [] },
      presentation_meta: None,
    },
    finalize_content: None,
    project_content: None,
    execute: fn(_args, _exec) { Json::null() },
    timeout_ms,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
  }
}

///|
/// One call description with no agent, for the classifier cases.
fn call_input(name : String, arguments : Json) -> @tools.ToolExecutionInput {
  @tools.tool_execution_input(
    call_id=@llm.tool_call_id("c1"),
    name~,
    arguments~,
  )
}

// ---- Execution suite support ----
//
// The shapes `tools.spec.ts` / `scoped.spec.ts` build around the pipeline:
// content blocks, JSON argument reads, plugin-sourced contexts, and the
// registrations the execution cases install.

///|
/// One text content block.
fn text(value : String) -> @llm.ContentBlock {
  @llm.Text({ text: value, })
}

///|
/// The raw string of one JSON string, or `""` for anything else.
fn json_text(value : Json) -> String {
  match value {
    Json::String(text) => text
    _ => ""
  }
}

///|
/// The `text` member of one argument object, or `""` — the spec's
/// `args.text ?? ''`.
fn argument_text(arguments : Json) -> String {
  match arguments {
    Json::Object(fields) =>
      match fields.get("text") {
        Some(value) => json_text(value)
        None => ""
      }
    _ => ""
  }
}

///|
/// One plugin-sourced user message — the spec's `createUserMessage({ content,
/// source: { kind: <producer name> } })`; the port's closed source vocabulary
/// carries that producer name in `Named`.
fn context_message(value : String, plugin : String) -> @llm.Message {
  @llm.create_user_message(
    id=@llm.message_id("context-" + plugin + "-" + value),
    content=[text(value)],
    source=@llm.Named(plugin, @llm.Undeclared),
  )
}

///|
/// The plugin behind one context message, or `""`.
fn context_plugin(message : @llm.Message) -> String {
  match message.source {
    @llm.Named(plugin, _) => plugin
    _ => ""
  }
}

///|
/// The plugin names of one result's contexts, in call order; `[]` when the
/// result carries none.
fn context_plugins(contexts : Array[@llm.Message]?) -> Array[String] {
  let names : Array[String] = []
  match contexts {
    Some(contexts) =>
      for message in contexts {
        names.push(context_plugin(message))
      }
    None => ()
  }
  names
}

///|
/// The text of every content block, in order.
fn content_texts(content : Array[@llm.ContentBlock]) -> Array[String] {
  let texts : Array[String] = []
  for block in content {
    match block {
      @llm.Text(text) => texts.push(text.text)
      _ => texts.push("")
    }
  }
  texts
}

///|
/// One result's rendered content as plain strings.
fn result_texts(result : @tools.ToolExecutionResult) -> Array[String] {
  content_texts(result.content())
}

///|
/// One result's first rendered text, or `""` — the spec reads `content[0]`.
fn result_text(result : @tools.ToolExecutionResult) -> String {
  match result_texts(result).get(0) {
    Some(text) => text
    None => ""
  }
}

///|
/// Whether one result failed with the given error identity.
fn has_error_info(
  result : @tools.ToolExecutionResult,
  name : String,
  code : String,
) -> Bool {
  match result.error() {
    Some(error) =>
      match error.info {
        Some(info) => info.name == name && info.code == code
        None => false
      }
    None => false
  }
}

///|
/// The spec's `echoTool`: echoes `arguments.text` and renders it as text.
/// Source: `tools.spec.ts:35-47`.
fn echo_tool() -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    defer_loading: false,
    project_content: None,
    name: "echo",
    description: "echo arguments back",
    parameters: jobj({ "text": jobj({ "type": jstr("string") }) }),
    output: {
      schema: jobj({ "type": jstr("string") }),
      render: fn(_args, value) { [text(json_text(value))] },
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(args, _exec) { Json::string(argument_text(args)) },
  })
}

///|
/// A one-call description carrying only what the pipeline reads.
fn execute_input(
  call_id : String,
  name : String,
  arguments : Json,
  agent? : @scope.ScopeKey,
  parent? : @tools.ToolExecutionToken,
) -> @tools.ToolExecutionInput {
  @tools.tool_execution_input(
    call_id=@llm.tool_call_id(call_id),
    name~,
    arguments~,
    agent?,
    parent?,
  )
}

///|
/// One string-valued tool: renders its canonical string and echoes `arguments.text`.
/// Source: `scoped.spec.ts:36-46` `tool`.
fn string_tool(
  name : String,
  reply? : String = "",
  description? : String = "",
) -> @tools.ToolDefinition raise Error {
  let reply = if reply == "" { "ran:" + name } else { reply }
  @tools.define_tool({
    defer_loading: false,
    name,
    description: if description == "" {
      "tool " + name
    } else {
      description
    },
    parameters: jobj({ "text": jobj({ "type": jstr("string") }) }),
    output: {
      schema: jobj({ "type": jstr("string") }),
      render: fn(_args, value) { [text(json_text(value))] },
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    finalize_content: None,
    project_content: None,
    execute: fn(_args, _exec) { Json::string(reply) },
  })
}

///|
/// Run one tool call through the registry and return its rendered text — the
/// spec's `run(...)` (`scoped.spec.ts:49-56`).
fn run_call(
  runtime : @tools.ToolRuntime[TestService],
  name : String,
  agent? : @scope.ScopeKey,
) -> String {
  result_text(runtime.execute(execute_input("c1", name, jobj({}), agent?)))
}
