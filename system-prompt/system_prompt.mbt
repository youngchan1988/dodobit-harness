// Registry for ordered system sections, dynamic context, tool schemas, and
// prompt variables.
//
// Ported from deepseek-harness `packages/core/system-prompt/src/index.ts`
// (`PromptLayer` at `:395-426`, `SystemPrompt` at `:429-689`).
//
// # Deviations from the TS source, all deliberate
//
// **The service handle is bound to its caller explicitly.** TS reaches the
// registry as `ctx.systemPrompt` and Cordis's tracker rewrites the instance's
// `ctx` field to whichever context performed the read (`vendor/cordis/src/
// service.ts:42-59`, `associate: name, property: 'ctx'`), which is what makes
// `scope.ctx.systemPrompt.section(...)` register in the scope. A ported
// `Service` is a `(ctx, name)` record with no tracker, so the rebinding is the
// `at(ctx)` call, and every registration method reads `self.accessor` — the
// context that is registering. `register` stores the handle under the service
// name for a host whose value type can carry it; a host that keeps the handle
// itself does not need it.
//
// **Config is a plain struct, not a schemastery schema.** `Config` is validated
// and defaulted by the schema in TS (`index.ts:429-444`), so `?? true` at the
// constructor is only a narrowing the schema already guaranteed. The port folds
// both into `PromptConfig`, and `PromptConfig::new()` is the loaded-with-no-
// input shape the schema defaults describe.
//
// **Registration returns `Result`.** Every TS `throw` on this path —
// non-finite order, invalid variable name, duplicate name, a rejected change
// notification — becomes an `Err(String)` carrying the same message, and the
// disposer is the `Ok` value.
//
// **`ctx.effect` owns the disposer.** `ScopedLayers::effect` already registers
// the undo through the registering context's own effect (`scope/store.mbt:477`),
// so a fiber's disposal removes its contributions exactly as the plugin test
// requires (`system-prompt.spec.ts:213-236`). The `{ label }` option TS passes
// is not ported, because effect labels are not (stage 3).
//
// **`refreshContext` returns the assembly directly.** Unlike `assemble`, the
// TS method has no failure path — no tool-order validation, no waterfall — so
// the port does not wrap it in `Result` either; context providers are plain
// `String` functions and cannot report a failure (only `ToolProvider` carries
// the port's `failure` slot, and refresh never runs tools).

///|
/// One tool-schema provider stored in a prompt layer.
/// Source: `index.ts:389` `ToolProvider`.
pub type ToolProvider = (AssembleContext) -> ToolProviderResult

///|
/// One prompt-variable provider stored in a prompt layer.
/// Source: `index.ts:392` `VariableProvider`.
pub type VariableProvider = (AssembleContext) -> String?

///|
/// All prompt registrations owned by one global or scoped layer.
/// Source: `index.ts:395-426` `PromptLayer`.
///
/// Named tables reject duplicates with the diagnostic their ownership scope
/// warrants; anonymous tables keep equal registrations separate, which is what
/// makes two suppressors or two tool providers independently disposable.
pub struct PromptLayer {
  priv sections : @scope.NamedEntries[PromptSection]
  priv contexts : @scope.NamedEntries[PromptContext]
  priv suppressors : @scope.AnonymousEntries[Unit]
  priv tools : @scope.AnonymousEntries[ToolProvider]
  priv variables : @scope.NamedEntries[VariableProvider]
}

///|
/// Create one prompt layer with diagnostics specific to its ownership scope.
/// Source: `index.ts:398-419` — the constructor's three `NamedEntries`, whose
/// duplicate messages differ only in whether the registration is global.
pub fn PromptLayer::new(scope : @scope.ScopeKey?) -> PromptLayer {
  let section_error = fn(name : String) -> String {
    match scope {
      None =>
        "prompt section \"" +
        name +
        "\" is already registered (for a per-agent override, register through that agent's `agent.ctx` instead)"
      Some(_) =>
        "prompt section \"" + name + "\" is already registered in this scope"
    }
  }
  let context_error = fn(name : String) -> String {
    match scope {
      None =>
        "prompt context \"" +
        name +
        "\" is already registered (for a per-agent override, register through that agent's `agent.ctx` instead)"
      Some(_) =>
        "prompt context \"" + name + "\" is already registered in this scope"
    }
  }
  let variable_error = fn(name : String) -> String {
    match scope {
      None =>
        "prompt variable \"" +
        name +
        "\" is already registered (for a per-agent value, register through that agent's `agent.ctx` instead)"
      Some(_) =>
        "prompt variable \"" + name + "\" is already registered in this scope"
    }
  }
  {
    sections: @scope.NamedEntries::new(section_error),
    contexts: @scope.NamedEntries::new(context_error),
    suppressors: @scope.AnonymousEntries::new(),
    tools: @scope.AnonymousEntries::new(),
    variables: @scope.NamedEntries::new(variable_error),
  }
}

///|
/// Whether this layer owns no prompt registrations.
/// Source: `index.ts:420-425` `isEmpty` — whole-layer emptiness is what lets
/// `ScopedLayers` reclaim scoped state without discarding a sibling table.
pub impl @scope.ScopeLayer for PromptLayer with fn is_empty(self) {
  self.sections.is_empty() &&
  self.contexts.is_empty() &&
  self.suppressors.is_empty() &&
  self.tools.is_empty() &&
  self.variables.is_empty()
}

///|
/// Registry service for the prompt inputs assembled before each model step.
/// Source: `index.ts:429-689` `SystemPrompt`.
///
/// `V` is the host's service value type: this handle is generic over it so a
/// host can keep its own value vocabulary, and the registry never needs to know
/// what else the context holds.
pub struct SystemPrompt[V] {
  priv layers : @scope.ScopedLayers[PromptLayer]
  priv waterfall : AssemblyWaterfall[V]
  priv changes : ChangeBus
  priv service : @cordis.Service[V]
  priv tool_order : Array[String]?
  /// The context whose registrations this handle performs — the port's stand-in
  /// for Cordis's tracker rebinding `this.ctx` on each property read.
  priv accessor : @cordis.Context[V]
}

///|
/// Build the registry: validate the tool order, register the harness-owned
/// sections, and apply the runtime-context suppression the config asks for.
/// Source: `index.ts:437-467` — the TS constructor, whose `ctx.plugin` wrapper
/// is what validates and defaults `Config` first; `PromptConfig` is already
/// defaulted, so only the tool-order validation can reject here.
pub fn[V] SystemPrompt::new(
  ctx : @cordis.Context[V],
  config? : PromptConfig,
) -> Result[SystemPrompt[V], String] {
  let config = match config {
    Some(config) => config
    None => PromptConfig::new()
  }
  let tool_order = match validate_tool_order(config.tool_order) {
    Err(message) => return Err(message)
    Ok(tool_order) => tool_order
  }
  let changes = ChangeBus::new()
  let layers = match
    @scope.ScopedLayers::new(fn(scope) { Ok(PromptLayer::new(scope)) }, fn() {
      changes.emit()
    }) {
    Err(message) => return Err(message)
    Ok(layers) => layers
  }
  let prompt : SystemPrompt[V] = {
    layers,
    waterfall: AssemblyWaterfall::new(),
    changes,
    service: @cordis.Service::new(ctx, system_prompt_service),
    tool_order,
    accessor: ctx,
  }
  // Keep harness-owned openers independent of the selected loop plugin.
  if config.include_harness_identity {
    let _ = prompt.section(
      PromptSection::new(
        harness_identity_section,
        section_order("HARNESS_IDENTITY").unwrap_or(0).to_double(),
        PromptText::Static(harness_identity_text),
      ),
    )
  }
  let _ = prompt.section(
    PromptSection::new(
      persona_prefix_section,
      section_order("DEPLOYMENT_PERSONA_PREFIX").unwrap_or(0).to_double(),
      PromptText::Static(config.persona_prefix),
    ),
  )
  let _ = prompt.section(
    PromptSection::new(
      persona_suffix_section,
      section_order("DEPLOYMENT_PERSONA_SUFFIX").unwrap_or(0).to_double(),
      PromptText::Static(config.persona_suffix),
    ),
  )
  if !config.include_runtime_context {
    let _ = prompt.suppress_runtime_context()
  }
  Ok(prompt)
}

///|
/// The service name the registry registers itself under.
/// Source: `index.ts:446` — `super(ctx, 'systemPrompt')`.
pub let system_prompt_service : String = "systemPrompt"

///|
/// This handle bound to `ctx`, as a fresh value.
/// Source: `vendor/cordis/src/service.ts:42-59` — the tracker's
/// `associate: name, property: 'ctx'` rewrite, performed explicitly. The
/// registrations are shared: the layers, the waterfall, and the notification
/// fan-out all live behind reference-typed fields.
pub fn[V] SystemPrompt::at(
  self : SystemPrompt[V],
  ctx : @cordis.Context[V],
) -> SystemPrompt[V] {
  {
    layers: self.layers,
    waterfall: self.waterfall,
    changes: self.changes,
    service: self.service,
    tool_order: self.tool_order,
    accessor: ctx,
  }
}

///|
/// The context this handle currently registers through.
pub fn[V] SystemPrompt::accessor(self : SystemPrompt[V]) -> @cordis.Context[V] {
  self.accessor
}

///|
/// Store this handle as this context's `systemPrompt` service.
/// Source: `index.ts:446` — `super(ctx, 'systemPrompt')` registers the instance
/// through `ctx.reflect.provide`. The port cannot register itself: the context's
/// value type is the host's, so the host supplies the wrapper that puts the
/// handle into it.
pub fn[V] SystemPrompt::register(
  self : SystemPrompt[V],
  wrap : (SystemPrompt[V]) -> V,
) -> Result[@cordis.Disposable, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Resolve the handle this context holds under `system_prompt_service`.
/// Source: `index.ts:446` with the proxy read `ctx.systemPrompt`; `unwrap` is
/// the host's inverse of the `wrap` it registered with.
pub fn[V] SystemPrompt::from_context(
  ctx : @cordis.Context[V],
  unwrap : (V) -> SystemPrompt[V]?,
) -> SystemPrompt[V]? {
  match ctx.get(system_prompt_service) {
    Some(value) =>
      match unwrap(value) {
        Some(prompt) => Some(prompt.at(ctx))
        None => None
      }
    None => None
  }
}

///|
/// Register a listener for the assembly waterfall.
/// Source: `index.ts:31` — `ctx.on('system-prompt/assemble', listener, opts)`.
/// `owner` is the context the registration belongs to; a scoped owner receives
/// only that scope's assemblies.
pub fn[V] SystemPrompt::on_assemble(
  self : SystemPrompt[V],
  owner : @cordis.Context[V],
  listener : (PromptPresentation, AssembleContext, () -> PromptPresentation) -> PromptPresentation,
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.waterfall.on(listener, owner, prepend~, global~)
}

///|
/// Register a listener for provider changes.
/// Source: `index.ts:37` — `ctx.on('system-prompt/change', listener)`. A
/// listener that returns `Err` rejects the change, which unwinds the
/// registration that emitted it.
pub fn[V] SystemPrompt::on_change(
  self : SystemPrompt[V],
  listener : () -> Result[Unit, String],
) -> () -> Unit {
  self.changes.on(listener)
}

///|
/// Register an ordered prompt section in the calling context's scope. A scoped
/// section shadows a global section with the same name; duplicates within one
/// layer and non-finite orders are rejected. Registration and disposal emit
/// `system-prompt/change`.
/// Source: `index.ts:471-488` `section`.
pub fn[V] SystemPrompt::section(
  self : SystemPrompt[V],
  section : PromptSection,
) -> Result[@cordis.Disposable, String] {
  if !is_finite_order(section.order) {
    return Err(
      "prompt section \"" + section.name + "\" order must be a finite number",
    )
  }
  self.layers.effect(self.accessor, fn(layer) {
    layer.sections.insert(section.name, section)
  })
}

///|
/// Resolve the centrally owned placement of a repository prompt section.
/// Source: `index.ts:490-496` `getSectionOrder`.
pub fn[V] SystemPrompt::get_section_order(
  _self : SystemPrompt[V],
  name : String,
) -> Double? {
  section_order(name).map(fn(order) { order.to_double() })
}

///|
/// Resolve the centrally owned placement of a repository runtime context.
/// Source: `index.ts:499-505` `getContextOrder`.
pub fn[V] SystemPrompt::get_context_order(
  _self : SystemPrompt[V],
  name : String,
) -> Double? {
  context_order(name).map(fn(order) { order.to_double() })
}

///|
/// Register ordered dynamic context in the calling context's scope. Scoped
/// entries shadow global entries with the same name.
/// Source: `index.ts:508-528` `context`.
pub fn[V] SystemPrompt::context(
  self : SystemPrompt[V],
  context : PromptContext,
) -> Result[@cordis.Disposable, String] {
  if !is_finite_order(context.order) {
    return Err(
      "prompt context \"" + context.name + "\" order must be a finite number",
    )
  }
  self.layers.effect(self.accessor, fn(layer) {
    layer.contexts.insert(context.name, context)
  })
}

///|
/// Suppress optional dynamic runtime-context contributions in the calling
/// context's scope without changing the services that own or enforce those
/// facts. Multiple suppressors remain independently disposable.
/// Source: `index.ts:525-536` `suppressRuntimeContext`.
pub fn[V] SystemPrompt::suppress_runtime_context(
  self : SystemPrompt[V],
) -> Result[@cordis.Disposable, String] {
  self.layers.effect(self.accessor, fn(layer) {
    let dispose = layer.suppressors.append(())
    Ok(dispose)
  })
}

///|
/// Register a tool-schema provider in the calling context's scope. Global and
/// matching scoped providers both contribute; returning the reserved
/// `tool_order_rest` name makes assembly fail.
/// Source: `index.ts:538-558` `tools`.
pub fn[V] SystemPrompt::tools(
  self : SystemPrompt[V],
  provider : ToolProvider,
) -> Result[@cordis.Disposable, String] {
  self.layers.effect(self.accessor, fn(layer) {
    Ok(layer.tools.append(provider))
  })
}

///|
/// Register a prompt variable in the calling context's scope. Scoped values
/// shadow globals; invalid or duplicate names are rejected. A provider may
/// return `None`, but rendering a section that references that value then
/// fails.
/// Source: `index.ts:554-580` `variable`.
pub fn[V] SystemPrompt::variable(
  self : SystemPrompt[V],
  name : String,
  provider : VariableProvider,
) -> Result[@cordis.Disposable, String] {
  if !is_variable_name(name) {
    return Err(
      "invalid prompt variable name \"" +
      name +
      "\" (must match /^[a-z][a-z0-9_]*$/)",
    )
  }
  self.layers.effect(self.accessor, fn(layer) {
    layer.variables.insert(name, provider)
  })
}

///|
/// Refresh accepted registered runtime facts for request admission. Contexts
/// added only by the assembly waterfall retain their accepted values. Current
/// suppression removes optional contexts, and missing required registrations
/// are restored in registry order. Sections, tools, and interpolation variables
/// retain the accepted assembly; their providers and waterfall do not rerun.
/// Source: `index.ts:573-600` `refreshContext`.
pub fn[V] SystemPrompt::refresh_context(
  self : SystemPrompt[V],
  assembly : PromptAssembly,
  context? : AssembleContext,
) -> PromptAssembly {
  let context = match context {
    Some(context) => context
    None => AssembleContext::none()
  }
  let providers = self.layers.merge(context.scope, fn(layer) { layer.contexts })
  let scope_layers = self.layers.chain_layers(context.scope)
  let mut suppressed = !self.layers.global().suppressors.is_empty()
  for layer in scope_layers {
    if !layer.suppressors.is_empty() {
      suppressed = true
    }
  }
  // The merged map's insertion order is the registry order TS's `[...providers]`
  // yields — see the `map_entries` deviation in `types.mbt`.
  let required : Map[String, PromptContext] = Map([])
  for entry in map_entries(providers) {
    if entry.1.required == Some(true) {
      required[entry.0] = entry.1
    }
  }
  let contexts : Array[AssembledContext] = []
  for accepted in assembly.contexts {
    let provider = providers.get(accepted.name)
    required.remove(accepted.name)
    let provider_required = match provider {
      Some(entry) => entry.required == Some(true)
      None => false
    }
    if suppressed && !provider_required {
      continue
    }
    match provider {
      // A context the waterfall contributed has no registered provider: its
      // accepted value is kept verbatim, as TS keeps the accepted entry.
      None => contexts.push(accepted)
      Some(entry) => contexts.push(resolve_context(entry, context))
    }
  }
  // Missing required registrations are restored in registry order, each before
  // the first remaining entry whose provider is registered at a later order;
  // an entry with no provider (a waterfall addition) never sorts one way or
  // the other.
  for entry in map_entries(required) {
    let provider = entry.1
    let mut at = contexts.length()
    for index, positioned in contexts {
      if at == contexts.length() {
        match providers.get(positioned.name) {
          Some(next) => if next.order > provider.order { at = index }
          None => ()
        }
      }
    }
    contexts.insert(at, resolve_context(provider, context))
  }
  { ..assembly, contexts, }
}

///|
/// Assemble global and scoped providers, detach tool parameters, apply
/// canonical ordering, then run the presentation waterfall. Scoped sections
/// and variables shadow globals. The waterfall's text is authoritative except
/// that an effective complete section is restored afterwards as the sole
/// prompt section; tool declarations stay provider-owned and are attached to
/// the final assembly in their canonical order regardless of what the
/// waterfall returned.
/// Source: `index.ts:602-698` `assemble`.
pub fn[V] SystemPrompt::assemble(
  self : SystemPrompt[V],
  context? : AssembleContext,
) -> Result[PromptAssembly, String] {
  let context = match context {
    Some(context) => context
    None => AssembleContext::none()
  }
  let scope = context.scope
  let scope_layers = self.layers.chain_layers(scope)
  let mut runtime_context_suppressed = !self.layers.global().suppressors.is_empty()
  for layer in scope_layers {
    if !layer.suppressors.is_empty() {
      runtime_context_suppressed = true
    }
  }
  // Scoped variables shadow globals, and the cursors are live within one table
  // generation, so a provider that registers a variable while it runs is
  // picked up by the very assembly that called it.
  let variables : Map[String, String?] = Map([])
  let global_variables = self.layers.global().variables.entries()
  while global_variables.next() is Some((name, provider)) {
    variables[name] = provider(context)
  }
  // Scope-chain variables, farthest first, so the nearest scope wins a name.
  for layer in scope_layers {
    let scoped_variables = layer.variables.entries()
    while scoped_variables.next() is Some((name, provider)) {
      variables[name] = provider(context)
    }
  }
  // Scoped sections shadow globals before the deterministic order sort.
  let section_by_name = self.layers.merge(scope, fn(layer) { layer.sections })
  let context_by_name = self.layers.merge(scope, fn(layer) { layer.contexts })
  // Validate order against pre-restriction names while collecting visible
  // schemas. The provider list is snapshotted first, so a provider that
  // registers another provider contributes to the next assembly only.
  let providers : Array[ToolProvider] = []
  providers.append(self.layers.global().tools.values().to_array())
  for layer in scope_layers {
    providers.append(layer.tools.values().to_array())
  }
  let collected : Array[@llm.ToolSchema] = []
  let known_names : Map[String, Unit] = Map([])
  for provider in providers {
    let result = provider(context)
    // A provider that rejects fails the whole assembly, which is what a
    // throwing TS provider does when it escapes `ctx.systemPrompt.tools`.
    match result.failure {
      Some(message) => return Err(message)
      None => ()
    }
    let schemas : Array[@llm.ToolSchema] = []
    for schema in result.schemas {
      let parameters = match @util.snapshot_json_value(schema.parameters) {
        Some(parameters) => parameters
        None =>
          return Err(
            "tool \"" +
            schema.name +
            "\" parameters are not lossless JSON, so they cannot be detached for one assembly",
          )
      }
      schemas.push({
        defer_loading: schema.defer_loading,
        name: schema.name,
        description: schema.description,
        parameters,
      })
    }
    let accepted = match result.known_names {
      Some(names) => names
      None => {
        let names : Array[String] = []
        for schema in schemas {
          names.push(schema.name)
        }
        names
      }
    }
    collected.append(schemas)
    for name in accepted {
      known_names[name] = ()
    }
  }
  let section_definitions : Array[PromptSection] = []
  for entry in map_entries(section_by_name) {
    section_definitions.push(entry.1)
  }
  let section_definitions = stable_sort_by(
    section_definitions, compare_prompt_sections,
  )
  let complete_sections : Array[PromptSection] = []
  for section in section_definitions {
    if section.complete == Some(true) {
      complete_sections.push(section)
    }
  }
  if complete_sections.length() > 1 {
    let quoted : Array[String] = []
    for section in complete_sections {
      quoted.push("\"" + section.name + "\"")
    }
    return Err(
      "multiple complete prompt sections are active: " + quoted.join(", "),
    )
  }
  let mut complete_section : AssembledSection? = None
  let sections : Array[AssembledSection] = []
  for section in section_definitions {
    let assembled : AssembledSection = {
      name: section.name,
      text: section.text.resolve(context),
      interpolate: section.interpolate,
    }
    if section.complete == Some(true) {
      complete_section = Some(assembled)
    }
    sections.push(assembled)
  }
  // Suppression drops OPTIONAL contributions; required operational context
  // remains. Only `order` participates in the sort, and equal orders keep
  // registration order — see the stable-sort deviation in `types.mbt`.
  let contexts : Array[AssembledContext] = []
  let definitions : Array[PromptContext] = []
  for entry in map_entries(context_by_name) {
    if !runtime_context_suppressed || entry.1.required == Some(true) {
      definitions.push(entry.1)
    }
  }
  let definitions = stable_sort_by(definitions, fn(left, right) {
    compare_doubles(left.order, right.order)
  })
  for entry in definitions {
    contexts.push(resolve_context(entry, context))
  }
  let tools = match order_tools(collected, self.tool_order, known_names) {
    Ok(tools) => tools
    Err(message) => return Err(message)
  }
  let presentation : PromptPresentation = { sections, contexts, variables, }
  let carrier = @scope.scope_target(
    Some(fn(ctx) { self.service.filter(ctx) }),
    scope,
  )
  let transformed = match
    self.waterfall.dispatch(carrier, presentation, context) {
    Ok(transformed) => transformed
    Err(message) => return Err(message)
  }
  // Tool declarations never enter the waterfall, so they are attached after it
  // rather than taken from the listener's return value.
  if complete_section is None && !runtime_context_suppressed {
    return Ok(PromptAssembly::from_presentation(transformed, tools))
  }
  // Suppression also prunes optional contexts the waterfall itself added;
  // required registrations survive.
  let required_contexts : Map[String, Unit] = Map([])
  for entry in map_entries(context_by_name) {
    if entry.1.required == Some(true) {
      required_contexts[entry.1.name] = ()
    }
  }
  Ok({
    sections: match complete_section {
      None => transformed.sections
      Some(section) => [section]
    },
    contexts: if runtime_context_suppressed {
      let kept : Array[AssembledContext] = []
      for entry in transformed.contexts {
        if required_contexts.contains(entry.name) {
          kept.push(entry)
        }
      }
      kept
    } else {
      transformed.contexts
    },
    tools,
    variables: transformed.variables,
  })
}
