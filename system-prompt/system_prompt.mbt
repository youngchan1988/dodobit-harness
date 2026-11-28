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
// non-finite order, blank retirement text, invalid variable name, a rejected
// change notification — becomes an `Err(String)` carrying the same message, and
// the disposer is the `Ok` value.
//
// **Section names are logical sources, not unique registrations.** The
// 0.2.3-alpha.2 sync replaced the per-layer unique-name table with ordered
// per-name registration lists: the nearest scope wins, then the latest live
// registration in that scope, and disposal reveals the next one. A disposed
// definition is remembered per Session so its retirement notice can be admitted
// later; that is the `SectionRegistration` list below.
//
// **The `systemSections` projection is attached explicitly.** TS registers it
// from `Service.init` and reads it through `ctx.sessionProjections`. The port
// cannot register a projection from a value constructor, so
// `register_admission(registry)` performs the registration and keeps the
// returned handle; `assemble({ session })` requires it and reports a typed
// `Err` when a Session is supplied without it. That is the same contract as
// the upstream activation gate (the service is not exposed until the projection
// registers), stated as an explicit seam instead of a fiber state.
//
// **`WeakMap<Session, …>` becomes an id-keyed map.** The port has no weak
// references and `Session` is a value with no identity accessor, so retained
// sources are keyed by `Session::id`. Live store sessions are unique by id; two
// detached objects that copy one id would share the captured list, which is a
// narrowing worth naming here rather than in a test.
//
// **The admission compare is synchronous and fallible.** `systemUpdates(retry)`
// reads `Session::surface().nodes()` and the projection cell, both of which
// report failures as `Err`; upstream's callback is total because both are
// getters there. `assemble` itself also returns `Err` when the supplied Session
// has no attached projection.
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
/// One registered section, shared with every Session that captured it.
/// Source: `index.ts:98-104` `SectionRegistration`.
priv struct SectionRegistration {
  /// The definition the registering plugin supplied.
  definition : PromptSection
  /// Monotonic registration id, so a disposal removes exactly this entry from
  /// a list that copies share.
  id : Int
  /// Undefined while live; otherwise the service-local disposal order, which
  /// picks the final retirement notice when all captured owners leave.
  disposed_at : Ref[Int?]
}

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
  /// Same-name registrations in insertion order; disposal removes the exact
  /// entry. Source: `index.ts:456` — `Map<string, SectionRegistration[]>`.
  priv sections : Map[String, Array[SectionRegistration]]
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
    sections: Map([]),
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
  /// Orders disposals without retaining dead registrations in the shared
  /// registry. Source: `index.ts:502-503` `retirementOrder`.
  priv retirement_order : Ref[Int]
  /// Monotonic id source for registration entries.
  priv registration_ids : Ref[Int]
  /// Visible owners captured per Session, including disposed definitions
  /// awaiting admission. Source: `index.ts:504-505` `sessionSources`.
  priv session_sources : Map[
    @session.SessionId,
    Map[String, Array[SectionRegistration]],
  ]
  /// The attached `systemSections` projection, or `None` until
  /// `register_admission`. Source: `index.ts:506-507` `admission`.
  priv admission : Ref[@session_projection.ProjectionHandle?]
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
    retirement_order: { val: 0, },
    registration_ids: { val: 0, },
    session_sources: Map([]),
    admission: { val: None, },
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
    retirement_order: self.retirement_order,
    registration_ids: self.registration_ids,
    session_sources: self.session_sources,
    admission: self.admission,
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
/// Register a section; the nearest scope wins, then the latest registration
/// within that scope. Disposal reveals the next live definition. Retirement is
/// admitted only after no registration remains in the visible scope chain.
/// Source: `index.ts:493-518` `section`.
/// @param section - definition, canonical order and optional transition
///   notices.
/// @returns the exact disposer; retirement is observed at a later assembly.
pub fn[V] SystemPrompt::section(
  self : SystemPrompt[V],
  section : PromptSection,
) -> Result[@cordis.Disposable, String] {
  if !is_finite_order(section.order) {
    return Err(
      "prompt section \"" + section.name + "\" order must be a finite number",
    )
  }
  match section.retirement {
    Some(retirement) =>
      if js_trim(retirement).length() == 0 {
        return Err(
          "retirement for prompt section \"" +
          section.name +
          "\" requires nonempty literal text",
        )
      }
    None => ()
  }
  let registration : SectionRegistration = {
    definition: section,
    id: self.registration_ids.val,
    disposed_at: { val: None, },
  }
  self.registration_ids.val = self.registration_ids.val + 1
  let retirement_order = self.retirement_order
  self.layers.effect(self.accessor, fn(layer) {
    let registrations = match layer.sections.get(section.name) {
      Some(registrations) => registrations
      None => {
        let registrations : Array[SectionRegistration] = []
        layer.sections.set(section.name, registrations)
        registrations
      }
    }
    registrations.push(registration)
    Ok(fn() {
      // Idempotent: a second disposal (the outer effect and a direct call)
      // must not record a second retirement order or disturb a later entry.
      match registration.disposed_at.val {
        Some(_) => ()
        None => {
          registration.disposed_at.val = Some(retirement_order.val)
          retirement_order.val = retirement_order.val + 1
          let mut found = -1
          for index, entry in registrations {
            if found < 0 && entry.id == registration.id {
              found = index
            }
          }
          if found >= 0 {
            let _ = registrations.remove(found)
          }
          if registrations.length() == 0 {
            layer.sections.remove(section.name)
          }
        }
      }
    })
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
/// One effective definition after scope selection and retirement admission.
/// Source: `index.ts:507-510` — the `PromptSection & { retire?: true }` value
/// the assembly map holds.
priv struct EffectiveSection {
  name : String
  order : Double
  text : PromptText
  interpolate : Bool?
  complete : Bool
  replacement : String?
  retire : Bool
}

///|
/// The effective form of a live registration.
fn effective_section(definition : PromptSection) -> EffectiveSection {
  {
    name: definition.name,
    order: definition.order,
    text: definition.text,
    interpolate: definition.interpolate,
    complete: definition.complete == Some(true),
    replacement: definition.replacement,
    retire: false,
  }
}

///|
/// Order two effective definitions by placement, then code-unit name.
/// Source: `index.ts:705` — `sort(comparePromptSections)` over the same fields.
fn compare_effective_sections(
  left : EffectiveSection,
  right : EffectiveSection,
) -> Int {
  let by_order = compare_doubles(left.order, right.order)
  if by_order != 0 {
    by_order
  } else {
    compare_names(left.name, right.name)
  }
}

///|
/// Order two assembled sections by placement, then code-unit name.
/// Source: `index.ts:739` / `:744` — the post-waterfall canonical sort.
fn compare_assembled_sections(
  left : AssembledSection,
  right : AssembledSection,
) -> Int {
  let by_order = compare_doubles(left.order, right.order)
  if by_order != 0 {
    by_order
  } else {
    compare_names(left.name, right.name)
  }
}

///|
/// Interpolate, trim, and classify one presentation's sections for admission.
/// Source: `index.ts:784-797` — the `renderedSections` mapping.
fn render_rendered_sections(
  presentation : PromptPresentation,
) -> Result[Array[RenderedSection], String] {
  let rendered : Array[RenderedSection] = []
  for section in presentation.sections {
    let text = match section.interpolate {
      Some(false) => section.text
      _ =>
        match
          interpolate(
            section.name,
            section.text,
            presentation.variables,
            Section,
          ) {
          Ok(text) => text
          Err(message) => return Err(message)
        }
    }
    let complete = section.complete == Some(true)
    if section.retire {
      rendered.push(
        RenderedRetired({
          name: section.name,
          order: section.order,
          notice: js_trim(text),
          complete,
        }),
      )
    } else {
      let replacement = match section.replacement {
        Some(replacement) => Some(js_trim(replacement))
        None => None
      }
      rendered.push(
        RenderedActive({
          name: section.name,
          order: section.order,
          text: js_trim(text),
          replacement,
          complete,
        }),
      )
    }
  }
  Ok(rendered)
}

///|
/// The `system/message` nodes on the Session's surface, in surface order, with
/// whether each holds no content. Source: `surface.ts:736-743` `systemNodes`;
/// the port derives the same list from the public node sequence and the event
/// log instead of adding a second surface accessor.
fn surface_system_nodes(
  session : @session.Session,
) -> Result[Array[(@session.SessionSeq, Bool)], String] {
  let nodes = match session.surface().nodes() {
    Ok(nodes) => nodes
    Err(error) => return Err(error.message())
  }
  let systems : Array[(@session.SessionSeq, Bool)] = []
  for seq in nodes {
    match session.event_at(seq) {
      Some(event) =>
        match event.data {
          @session.SystemMessage(data) =>
            systems.push((seq, data.message.content.length() == 0))
          _ => ()
        }
      None => ()
    }
  }
  Ok(systems)
}

///|
/// One empty, attributed system message — the rebuild cleanup write.
/// Source: `index.ts:1044-1047` and `:1050-1052` — the producer-owned empty
/// head and the dormant cleanup nodes.
fn empty_system_message() -> @llm.Message {
  admission_message([], [])
}

///|
/// Register the `systemSections` projection this service reads and admit
/// subsequent assemblies against it.
/// Source: `index.ts:534-536` — `Service.init` registering
/// `sectionAdmissionsDefinition`; the port cannot register from a constructor,
/// so the host calls this once before assembling with a Session.
/// @param registry - the host's `sessionProjections` service.
/// @returns the retained handle; the host may dispose it.
pub fn[V] SystemPrompt::register_admission(
  self : SystemPrompt[V],
  registry : @session_projection.SessionProjectionRegistry[V],
) -> Result[@session_projection.ProjectionHandle, String] {
  let handle = registry.register(section_admissions_definition()) catch {
    error => return Err(error.message())
  }
  self.admission.val = Some(handle)
  Ok(handle)
}

///|
/// Read one Session's committed `systemSections` state through the attached
/// projection.
/// Source: `index.ts:686` — `this.admission.stateOf(session)`.
fn[V] SystemPrompt::admission_state(
  self : SystemPrompt[V],
  session : @session.Session,
) -> Result[SectionAdmissions, String] {
  let handle = match self.admission.val {
    Some(handle) => handle
    None =>
      return Err(
        "system prompt admission requires the \"systemSections\" projection; call SystemPrompt::register_admission first",
      )
  }
  let state = handle.state_of(session) catch {
    error => return Err(error.message())
  }
  section_admissions_from_json(state)
}

///|
/// Writes that bring a Session's committed sections to one assembly's captured
/// sections.
/// Source: `index.ts:806-846` `systemUpdates`.
fn[V] SystemPrompt::system_updates(
  self : SystemPrompt[V],
  session : @session.Session,
  sections : Array[RenderedSection],
  retry : Bool,
) -> Result[Array[SystemUpdate], String] {
  let state = match self.admission_state(session) {
    Ok(state) => state
    Err(message) => return Err(message)
  }
  // System changes that another writer logs between attempts wait for the next
  // assembly. Source: `index.ts:810`.
  if retry && !state.needs_rebuild {
    return Ok([])
  }
  match assemble_system_admission(state, sections) {
    Append(messages) => {
      // The first commitment reserves a system head even without instructions.
      let messages = if messages.length() == 0 {
        let nodes = match session.surface().nodes() {
          Ok(nodes) => nodes
          Err(error) => return Err(error.message())
        }
        if nodes.length() == 0 {
          [empty_system_message()]
        } else {
          messages
        }
      } else {
        messages
      }
      let updates : Array[SystemUpdate] = []
      for message in messages {
        updates.push(SystemUpdate::append(message))
      }
      Ok(updates)
    }
    Rebuild(message) => {
      let systems = match surface_system_nodes(session) {
        Ok(systems) => systems
        Err(message) => return Err(message)
      }
      let updates : Array[SystemUpdate] = []
      let mut index = 0
      for entry in systems {
        // The head is replaced last; earlier nonempty system nodes are emptied
        // first so an interrupted cleanup stays pending.
        // Source: `index.ts:838-845`.
        if index > 0 && !entry.1 {
          updates.push(SystemUpdate::replace(empty_system_message(), entry.0))
        }
        index = index + 1
      }
      match systems.get(0) {
        Some(head) => updates.push(SystemUpdate::replace(message, head.0))
        None => updates.push(SystemUpdate::append(message))
      }
      Ok(updates)
    }
  }
}

///|
/// Assemble global and scoped providers, detach tool parameters, apply
/// canonical ordering, then run the presentation waterfall. Scoped variables
/// shadow globals; section ids have one effective owner. The waterfall's text
/// is authoritative except that an effective complete section is restored
/// afterwards as the sole prompt section; tool declarations stay
/// provider-owned. Section text and lifecycle are fixed here; `system_updates`
/// compares them with committed state later.
/// Source: `index.ts:602-798` `assemble`.
pub fn[V] SystemPrompt::assemble(
  self : SystemPrompt[V],
  context? : AssembleContext,
) -> Result[PromptAssembly, String] {
  let context = match context {
    Some(context) => context
    None => AssembleContext::none()
  }
  let scope = context.scope
  let session = context.session

  // Committed names and provider values are captured before the waterfall can
  // yield. Source: `index.ts:610-620`.
  let committed = match session {
    Some(session) =>
      match self.admission_state(session) {
        Ok(state) => Some(state)
        Err(message) => return Err(message)
      }
    None => None
  }
  let retained : Map[String, Array[SectionRegistration]] = match session {
    Some(session) =>
      match self.session_sources.get(session.id()) {
        Some(retained) => retained
        None => {
          let retained : Map[String, Array[SectionRegistration]] = Map([])
          self.session_sources[session.id()] = retained
          retained
        }
      }
    None => Map([])
  }

  // Outer scopes first; later registrations replace the effective definition.
  // Source: `index.ts:622-624`.
  let visible_layers : Array[PromptLayer] = [self.layers.global()]
  visible_layers.append(self.layers.chain_layers(scope))
  let section_by_name : Map[String, EffectiveSection] = Map([])
  let visible_registrations : Map[String, Array[SectionRegistration]] = Map([])
  for layer in visible_layers {
    for entry in map_entries(layer.sections) {
      let name = entry.0
      let registrations = entry.1
      let inherited : Array[SectionRegistration] = match
        visible_registrations.get(name) {
        Some(list) => list.copy()
        None => []
      }
      inherited.append(registrations)
      visible_registrations[name] = inherited
      for registration in registrations {
        section_by_name[name] = effective_section(registration.definition)
      }
    }
  }
  for entry in map_entries(visible_registrations) {
    retained[entry.0] = entry.1
  }

  // A retained name with no live registration in the visible chain is a
  // retirement, but only for a Session that admitted it before.
  // Source: `index.ts:626-651`.
  let admitted_names : Map[String, Unit] = Map([])
  match committed {
    Some(state) =>
      for section in state.sections {
        admitted_names[section.name] = ()
      }
    None => ()
  }
  for name in retained.keys().to_array() {
    let registrations = match retained.get(name) {
      Some(registrations) => registrations
      None => continue
    }
    let mut all_disposed = registrations.length() > 0
    let mut retired_definition : PromptSection? = None
    let mut last_disposal = -1
    for registration in registrations {
      match registration.disposed_at.val {
        // Any live owner keeps the logical source active, regardless of other
        // disposals.
        None => {
          all_disposed = false
          break
        }
        Some(disposed_at) =>
          if disposed_at > last_disposal {
            retired_definition = Some(registration.definition)
            last_disposal = disposed_at
          }
      }
    }
    if !all_disposed {
      continue
    }
    let definition = match retired_definition {
      Some(definition) => definition
      None => continue
    }
    if !admitted_names.contains(name) {
      retained.remove(name)
      continue
    }
    let notice = match definition.retirement {
      Some(retirement) => retirement
      None => "The earlier instructions from " + name + " no longer apply."
    }
    section_by_name[name] = {
      name,
      order: definition.order,
      text: PromptText::Static(notice),
      interpolate: Some(false),
      complete: false,
      replacement: None,
      retire: true,
    }
  }

  let mut runtime_context_suppressed = false
  for layer in visible_layers {
    if !layer.suppressors.is_empty() {
      runtime_context_suppressed = true
    }
  }
  // Scope-chain variables, farthest first, so the nearest scope wins a name.
  let variables : Map[String, String?] = Map([])
  for layer in visible_layers {
    let scoped_variables = layer.variables.entries()
    while scoped_variables.next() is Some((name, provider)) {
      variables[name] = provider(context)
    }
  }
  let context_by_name = self.layers.merge(scope, fn(layer) { layer.contexts })
  // Keep all declared names for order validation, including tools restricted
  // from this step.
  let providers : Array[ToolProvider] = []
  for layer in visible_layers {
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

  let definitions : Array[EffectiveSection] = []
  for entry in map_entries(section_by_name) {
    definitions.push(entry.1)
  }
  let definitions = stable_sort_by(definitions, compare_effective_sections)
  let complete_definitions : Array[EffectiveSection] = []
  for section in definitions {
    if section.complete {
      complete_definitions.push(section)
    }
  }
  if complete_definitions.length() > 1 {
    let quoted : Array[String] = []
    for section in complete_definitions {
      quoted.push("\"" + section.name + "\"")
    }
    return Err(
      "multiple complete prompt sections are active: " + quoted.join(", "),
    )
  }
  let mut complete_section : AssembledSection? = None
  let sections : Array[AssembledSection] = []
  for section in definitions {
    let assembled : AssembledSection = {
      name: section.name,
      complete: if section.complete {
        Some(true)
      } else {
        None
      },
      order: section.order,
      text: section.text.resolve(context),
      interpolate: section.interpolate,
      replacement: section.replacement,
      retire: section.retire,
    }
    if section.complete {
      complete_section = Some(assembled)
    }
    sections.push(assembled)
  }
  // Suppression drops OPTIONAL contributions; required operational context
  // remains. Only `order` participates in the sort, and equal orders keep
  // registration order — see the stable-sort deviation in `types.mbt`.
  let contexts : Array[AssembledContext] = []
  let context_definitions : Array[PromptContext] = []
  for entry in map_entries(context_by_name) {
    if !runtime_context_suppressed || entry.1.required == Some(true) {
      context_definitions.push(entry.1)
    }
  }
  let context_definitions = stable_sort_by(context_definitions, fn(
    left,
    right,
  ) {
    compare_doubles(left.order, right.order)
  })
  for entry in context_definitions {
    contexts.push(resolve_context(entry, context))
  }
  let tools = match order_tools(collected, self.tool_order, known_names) {
    Ok(tools) => tools
    Err(message) => return Err(message)
  }
  let assembly : PromptPresentation = { sections, contexts, variables, }
  let carrier = @scope.scope_target(
    Some(fn(ctx) { self.service.filter(ctx) }),
    scope,
  )
  let transformed = match self.waterfall.dispatch(carrier, assembly, context) {
    Ok(transformed) => transformed
    Err(message) => return Err(message)
  }

  // The waterfall may append sections without a placement; canonical order is
  // restored before admission. Source: `index.ts:737-740`.
  let mut presentation_sections = stable_sort_by(
    transformed.sections,
    compare_assembled_sections,
  )
  if complete_section is Some(section) {
    // A registered complete prompt cannot be altered or supplemented by
    // middleware.
    presentation_sections = [section]
  }
  let mut presentation_contexts = transformed.contexts
  if runtime_context_suppressed {
    // Suppression also prunes optional contexts the waterfall itself added;
    // required registrations survive.
    let required_contexts : Map[String, Unit] = Map([])
    for entry in map_entries(context_by_name) {
      if entry.1.required == Some(true) {
        required_contexts[entry.1.name] = ()
      }
    }
    let kept : Array[AssembledContext] = []
    for entry in transformed.contexts {
      if required_contexts.contains(entry.name) {
        kept.push(entry)
      }
    }
    presentation_contexts = kept
  }

  match session {
    None =>
      Ok({
        sections: presentation_sections,
        contexts: presentation_contexts,
        tools,
        variables: transformed.variables,
        system_updates: fn(_retry) { Ok([]) },
      })
    Some(session) => {
      let presentation : PromptPresentation = {
        sections: presentation_sections,
        contexts: presentation_contexts,
        variables: transformed.variables,
      }
      let rendered = match render_rendered_sections(presentation) {
        Ok(rendered) => rendered
        Err(message) => return Err(message)
      }
      match assert_distinct_sections(rendered) {
        Ok(_) => ()
        Err(message) => return Err(message)
      }
      Ok({
        sections: presentation.sections,
        contexts: presentation.contexts,
        tools,
        variables: presentation.variables,
        system_updates: fn(retry) {
          self.system_updates(session, rendered, retry)
        },
      })
    }
  }
}
