// The agent skill provider registry.
//
// Ported from deepseek-harness `packages/skill/skill/src/index.ts`
// (868 lines): the name grammar at `:21/:35`, the summary/candidate/
// definition vocabulary at `:57-110`, the render at `:170-228`, the layer
// shape at `:327-343`, and the `SkillRegistry` at `:356-660`.
//
// # Deviations from the TS source, all deliberate
//
// **Synchronous providers.** `SkillProvider.list`/`get` were async and
// raced against the caller's signal (`waitWithAbort`, `:819-842`); the
// port's providers are `Result`-returning closures, a failed provider is
// skipped with a warning and marks the observation incomplete, and
// cancellation has no window (theme 1/2).
//
// **The collect cache and revision retry are not ported.** The cache keyed
// on `(cwd, scope chain, revision)` and the `MAX_COLLECT_ATTEMPTS` loop
// existed because concurrent registrations could invalidate an in-flight
// discovery (`:519-549`); a synchronous collect cannot be invalidated
// mid-flight, so every read collects fresh and `complete` is false exactly
// when a provider failed.
//
// **`SkillProviderControl` is a plain invalidation callback.** The TS
// control paired an AbortSignal (registration disposal) with
// `invalidate()`; the port keeps the invalidation — which bumps the
// revision counter and notifies change listeners — and drops the signal
// (theme 2). The registration lifecycle itself is the host's effect.
//
// **`locator` is `Json`.** The TS opaque `unknown` handle the provider
// owns becomes an opaque JSON value the provider reads back.
//
// **The `skills/change` emit is a dedicated fan-out.** Same reason as the
// other waterfalls: the delivered cordis `EventValue` cannot carry a
// payload, so the registry hosts its own listener table with contained
// delivery (`notifyChange` at `:648-659`).
//
// **`SkillError` is a closed suberror; validation failures throw it.**
// Upstream added `SkillError extends HarnessError` with four codes in
// 0.2.3-alpha.2 and moved every provider/candidate/definition rejection
// onto it. The port's `SkillError` keeps the same code table and messages,
// and `SkillRegistry::list`/`snapshot`/`get` raise it: a malformed provider
// observation or candidate, a malformed loaded definition, and a failed
// skill-file read fail fast instead of being silently dropped. Tool results
// re-express a coded failure as the port's `HarnessError` because MoonBit
// has no subclassing (`tool-skill`). The structural `typeof` arms have no
// counterpart — typed payloads already guarantee the field types (theme 7).
//
// **A provider reports its own completeness.** Upstream's provider `list`
// returns either candidates or `{ candidates, complete }`, so a provider
// whose discovery partially failed still contributes what it read and marks
// the catalog incomplete. The port's `SkillProviderObservation` is that
// second shape; the registry merges the candidates and ANDs `complete`, so
// `SkillCatalogSnapshot.complete` still distinguishes failed discovery from
// confirmed absence.

///|
/// The runtime provider's reserved name.
/// Source: `index.ts:24` `RUNTIME_PROVIDER`.
pub let runtime_provider : String = "runtime"

///|
/// The runtime skill rank, between project (100/200) and user (400/500)
/// entries within one layer.
/// Source: `index.ts:25` `RUNTIME_RANK`.
pub let runtime_rank : Double = 250.0

///|
/// Standard precedence rank for packaged skill providers and local bundled
/// roots.
/// Source: `index.ts:28` `BUNDLED_SKILL_RANK`.
pub let bundled_skill_rank : Double = 600.0

///|
/// Whether a string is a valid kebab-case skill name.
/// Source: `index.ts:21/:35` the `SKILL_NAME` grammar.
pub fn is_skill_name(name : String) -> Bool {
  if name.length() == 0 {
    return false
  }
  let mut previous_dash = true
  for ch in name {
    let cp = ch.to_int()
    let is_lower = cp >= 0x61 && cp <= 0x7A
    let is_digit = cp >= 0x30 && cp <= 0x39
    if ch == '-' {
      if previous_dash {
        return false
      }
      previous_dash = true
    } else if is_lower || is_digit {
      previous_dash = false
    } else {
      return false
    }
  }
  !previous_dash
}

///|
/// One skill's resource base: where its relative resources resolve.
/// Source: `index.ts:43` `SkillResourceBase`.
pub(all) enum SkillResourceBase {
  Directory(String)
  Url(String)
  Opaque(String)
} derive(Eq, @debug.Debug)

///|
/// Invocation controls shared by discovery consumers.
/// Source: `index.ts:49` `SkillInvocationPolicy`.
pub(all) struct SkillInvocationPolicy {
  /// Whether model-facing catalogs and loaders include this skill.
  model_invocable : Bool
  /// Whether human-facing command catalogs and loaders include it.
  user_invocable : Bool
} derive(Eq, @debug.Debug)

///|
/// The both-invocable default omitted policies resolve to.
pub fn invocable_policy() -> SkillInvocationPolicy {
  { model_invocable: true, user_invocable: true, }
}

///|
/// Invocation-neutral skill metadata.
/// Source: `index.ts:57` `SkillSummary`.
pub(all) struct SkillSummary {
  /// Kebab-case identifier.
  name : String
  /// Short routing description.
  description : String
  /// Optional extra routing guidance.
  when_to_use : String?
  /// Resolved invocation controls.
  invocation : SkillInvocationPolicy
  /// Discovery source that produced this winning skill.
  source : String
  /// Provider that owns this skill body.
  provider : String
  /// Provider-specific base for relative resources.
  resource_base : SkillResourceBase?
  /// Absolute instruction file path when the provider supplied one.
  path : String?
} derive(Eq, @debug.Debug)

///|
/// Provider catalog entry used by the registry to merge and load skills.
/// Source: `index.ts:77` `SkillCandidate`.
pub(all) struct SkillCandidate {
  /// The summary fields.
  summary : SkillSummary
  /// Lower ranks win duplicate names before provider order is considered.
  rank : Double
  /// Opaque provider-owned handle passed back to the provider's `get`.
  locator : Json
  /// Parsed optional metadata from frontmatter.
  metadata : Json?
} derive(Eq, @debug.Debug)

///|
/// Complete parsed skill definition.
/// Source: `index.ts:87` `SkillDefinition`.
pub(all) struct SkillDefinition {
  /// The summary fields.
  summary : SkillSummary
  /// Markdown instruction body after metadata removal.
  content : String
  /// Parsed optional metadata from frontmatter.
  metadata : Json?
} derive(Eq, @debug.Debug)

///|
/// Caller context for cwd-sensitive provider work.
/// Source: `index.ts:103` `SkillLookupOptions` (the signal dropped).
pub(all) struct SkillLookup {
  /// Workspace selector for the current lookup.
  cwd : String?
}

///|
/// Every `SkillError` code.
/// Source: `error.ts` `SKILL_ERROR_CODES` (added in 0.2.3-alpha.2).
pub let skill_error_codes : Array[String] = [
  "SKILL_NOT_FOUND", "SKILL_NOT_MODEL_INVOCABLE", "SKILL_INVALID_DEFINITION", "SKILL_READ_FAILED",
]

///|
/// Every failure the registry and the `skill` tool report.
/// Source: `error.ts` `SkillError` — the four codes, with the port's field
/// types in place of the structural checks.
pub(all) suberror SkillError {
  /// No visible skill has the name, or it disappeared.
  NotFound(String)
  /// The skill exists but its invocation policy excludes model calls.
  NotModelInvocable(String)
  /// A provider returned a candidate, definition, or observation that
  /// violates the registry contract.
  InvalidDefinition(String)
  /// Reading a skill path failed for a reason other than its absence; the
  /// fields are the path and the backend message.
  ReadFailed(String, String)
}

///|
/// The stable code one skill failure routes on.
/// Source: `error.ts` `SkillErrorCode`.
pub fn SkillError::code(self : SkillError) -> String {
  match self {
    NotFound(_) => "SKILL_NOT_FOUND"
    NotModelInvocable(_) => "SKILL_NOT_MODEL_INVOCABLE"
    InvalidDefinition(_) => "SKILL_INVALID_DEFINITION"
    ReadFailed(_, _) => "SKILL_READ_FAILED"
  }
}

///|
/// The message of one skill failure.
pub fn SkillError::message(self : SkillError) -> String {
  match self {
    NotFound(name) => "skill \"" + name + "\" is unknown or no longer available"
    NotModelInvocable(name) =>
      "skill \"" + name + "\" is not available for model invocation"
    InvalidDefinition(reason) => reason
    ReadFailed(path, reason) =>
      "failed to read skill file " + path + ": " + reason
  }
}

///|
/// Re-express one raised value as `(message, code)` when it is a
/// `SkillError`. Consumers that must surface the code through another error
/// vocabulary (a tool result's `HarnessError`) use this instead of matching
/// every arm.
pub fn skill_error_info(error : Error) -> (String, String)? {
  match error {
    NotFound(_) as raised => Some((raised.message(), "SKILL_NOT_FOUND"))
    NotModelInvocable(_) as raised =>
      Some((raised.message(), "SKILL_NOT_MODEL_INVOCABLE"))
    InvalidDefinition(_) as raised =>
      Some((raised.message(), "SKILL_INVALID_DEFINITION"))
    ReadFailed(_, _) as raised => Some((raised.message(), "SKILL_READ_FAILED"))
    _ => None
  }
}

///|
/// One provider's catalog observation: its candidates plus whether its own
/// discovery completed. A partially failed provider still contributes the
/// candidates it read.
/// Source: `index.ts:231` `SkillProviderObservation`.
pub(all) struct SkillProviderObservation {
  /// Candidates this provider found in this observation.
  candidates : Array[SkillCandidate]
  /// Whether every root or backend this provider covers answered.
  complete : Bool
}

///|
/// Build one provider observation, complete unless stated otherwise.
pub fn skill_observation(
  candidates : Array[SkillCandidate],
  complete? : Bool = true,
) -> SkillProviderObservation {
  { candidates, complete, }
}

///|
/// One source of skills, such as local directories or a remote registry.
/// Source: `index.ts:247` `SkillProvider`, with `list` returning an
/// observation: candidates plus whether discovery completed.
pub(all) struct SkillProvider {
  /// Unique provider name in the registry.
  name : String
  /// List available candidates for the lookup context; an `Err` provider is
  /// skipped and marks the observation incomplete.
  list : (SkillLookup) -> Result[SkillProviderObservation, String]
  /// Load a complete body for a previously listed candidate; `Ok(None)`
  /// when it is no longer loadable.
  get : (SkillCandidate, SkillLookup) -> Result[SkillDefinition?, String]
}

///|
/// One catalog observation plus whether discovery completed.
/// Source: `index.ts:231` `SkillCatalogSnapshot`.
pub(all) struct SkillCatalogSnapshot {
  /// Sorted invocation-neutral summaries collected in this observation.
  skills : Array[SkillSummary]
  /// Whether every registered provider completed.
  complete : Bool
} derive(Eq, @debug.Debug)

///|
/// Escape text embedded inside skill markup so provider-supplied text
/// cannot open or close framing tags.
/// Source: `index.ts:226-228` `escapeText`.
pub fn escape_text(value : String) -> String {
  value
  .replace(old="&", new="&amp;")
  .replace(old="<", new="&lt;")
  .replace(old=">", new="&gt;")
}

///|
/// Escape one attribute value inside skill markup.
/// Source: `index.ts:216-218` `escapeAttr`.
fn escape_attr(value : String) -> String {
  value
  .replace(old="&", new="&amp;")
  .replace(old="\"", new="&quot;")
  .replace(old="<", new="&lt;")
}

///|
/// The resource-base hint lines inside `<skill_resources>`.
/// Source: `index.ts:185-214` `renderResourceHint`.
fn render_resource_hint(
  provider : String,
  base : SkillResourceBase?,
) -> Array[String] {
  match base {
    None =>
      [
        "Resources for this skill are managed by provider \"" +
        escape_text(provider) +
        "\".",
        "Load referenced resources only as needed.",
      ]
    Some(Directory(path)) =>
      [
        "Base directory for this skill: " + escape_text(path),
        "Resolve relative paths mentioned by this skill against the base directory before using them. Load referenced resources only as needed.",
      ]
    Some(Url(url)) =>
      [
        "Base URL for this skill: " + escape_text(url),
        "Resolve relative URLs mentioned by this skill against the base URL before using them. Load referenced resources only as needed.",
      ]
    Some(Opaque(description)) =>
      [
        "Resources for this skill: " + escape_text(description),
        "Load referenced resources only as needed.",
      ]
  }
}

///|
/// Render one loaded skill for the model: the canonical
/// `<skill_content>` shape shared by the tool result and user-explicit
/// invocation injection.
/// Source: `index.ts:170-183` `renderSkillContent`.
pub fn render_skill_content(
  name : String,
  provider : String,
  resource_base : SkillResourceBase?,
  content : String,
) -> String {
  let hint = render_resource_hint(provider, resource_base)
  "<skill_content name=\"" +
  escape_attr(name) +
  "\">\n<skill_resources>\n" +
  hint.join("\n") +
  "\n</skill_resources>\n\n<skill_instructions>\n" +
  content +
  "\n</skill_instructions>\n</skill_content>"
}

///|
/// One indexed candidate during collection.
priv struct IndexedCandidate {
  candidate : SkillCandidate
  provider_order : Int
  local_order : Int
  /// The definition itself, for runtime entries whose provider is the
  /// registry (`RUNTIME_SKILL_PROVIDER` in the source).
  runtime : SkillDefinition?
  /// The owning provider, for entries a provider listed.
  get_provider : SkillProvider?
}

///|
/// One provider registration retained by a layer.
pub(all) struct RegisteredProvider {
  provider : SkillProvider
  order : Int
}

///|
/// One scope's skill-registry contribution.
/// Source: `index.ts:327-343` `SkillLayer`.
pub struct SkillLayer {
  /// Providers registered through contexts carrying this scope.
  providers : @scope.NamedEntries[RegisteredProvider]
  /// Runtime skills registered through contexts carrying this scope.
  runtime : @util.KeyedValues[String, SkillDefinition]
}

///|
/// Create one skill layer with scope-specific duplicate diagnostics.
pub fn SkillLayer::new(scope : @scope.ScopeKey?) -> SkillLayer {
  let error = fn(name : String) {
    match scope {
      None => "a skill provider named \"" + name + "\" is already registered"
      Some(_) =>
        "a skill provider named \"" +
        name +
        "\" is already registered in this scope"
    }
  }
  {
    providers: @scope.NamedEntries::new(error),
    runtime: @util.KeyedValues::new(),
  }
}

///|
pub impl @scope.ScopeLayer for SkillLayer with fn is_empty(self) {
  self.providers.is_empty() && self.runtime.length() == 0
}

///|
/// One registered change listener.
priv struct ChangeHook {
  id : Int
  listener : () -> Unit raise Error
}

///|
/// Layered registry of skill providers in the tools-registry shape.
/// Source: `index.ts:356` `SkillRegistry`.
pub struct SkillRegistry[V] {
  priv service : @cordis.Service[V]
  priv layers : @scope.ScopedLayers[SkillLayer]
  priv change_hooks : Array[ChangeHook]
  priv next_hook_id : Ref[Int]
  priv next_provider_order : Ref[Int]
  priv warning_sink : Ref[(String) -> Unit]
}

///|
/// The service name the registry registers itself under.
pub let skills_service : String = "skills"

///|
/// Create one skill registry.
pub fn[V] SkillRegistry::new(
  ctx : @cordis.Context[V],
) -> Result[SkillRegistry[V], String] {
  let layers = match
    @scope.ScopedLayers::new(fn(scope) { Ok(SkillLayer::new(scope)) }, fn() {
      Ok(())
    }) {
    Ok(layers) => layers
    Err(message) => return Err(message)
  }
  Ok({
    service: @cordis.Service::new(ctx, skills_service),
    layers,
    change_hooks: [],
    next_hook_id: { val: 0, },
    next_provider_order: { val: 0, },
    warning_sink: { val: fn(_message) { () }, },
  })
}

///|
/// Store this handle as this context's `skills` service.
pub fn[V] SkillRegistry::register_service(
  self : SkillRegistry[V],
  wrap : (SkillRegistry[V]) -> V,
) -> Result[() -> Unit, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Route contained provider failures and change-listener failures to one
/// sink.
pub fn[V] SkillRegistry::set_warning_sink(
  self : SkillRegistry[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
}

///|
/// Register a change listener; the disposer unregisters it.
/// Source: the `skills/change` declaration at `:289-297`.
pub fn[V] SkillRegistry::on_change(
  self : SkillRegistry[V],
  listener : () -> Unit raise Error,
) -> () -> Bool {
  let id = self.next_hook_id.val
  self.next_hook_id.val = id + 1
  self.change_hooks.push({ id, listener, })
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.change_hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.change_hooks.remove(found)
      true
    }
  }
}

///|
/// Notify catalog observers without making their refresh load-bearing.
/// Source: `:648-659` `notifyChange`.
fn[V] SkillRegistry::notify_change(self : SkillRegistry[V]) -> Unit {
  let hooks = self.change_hooks.copy()
  for hook in hooks {
    let outcome : Result[Unit, Error] = Ok((hook.listener)()) catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => ()
      Err(error) =>
        (self.warning_sink.val)(
          "skills/change listener failed: " + error.to_string(),
        )
    }
  }
}

///|
/// Invalidate completed catalogs and notify consumers.
/// Source: `:621-625` `invalidateCache`.
fn[V] SkillRegistry::invalidate(self : SkillRegistry[V]) -> Unit {
  self.notify_change()
}

///|
/// Register a provider into the calling context's scope. Duplicate names
/// within one layer and the reserved runtime name are rejected.
/// Source: `:390-428` `registerProvider`.
pub fn[V] SkillRegistry::register_provider(
  self : SkillRegistry[V],
  ctx : @cordis.Context[V],
  provider : SkillProvider,
) -> Result[() -> Unit, String] {
  if provider.name == runtime_provider {
    return Err(
      "\"" + runtime_provider + "\" is reserved for runtime skill registrations",
    )
  }
  let order = self.next_provider_order.val
  self.next_provider_order.val = order + 1
  let registry = self
  self.layers.effect(ctx, fn(layer) {
    match layer.providers.insert(provider.name, { provider, order, }) {
      Err(message) => Err(message)
      Ok(dispose) =>
        Ok(fn() {
          dispose()
          registry.invalidate()
        })
    }
  })
}

///|
/// Register a borrowed readonly runtime skill into the calling context's
/// layer. Same-name runtime entries in one layer are first-wins.
/// Source: `:439-460` `register`.
pub fn[V] SkillRegistry::register(
  self : SkillRegistry[V],
  ctx : @cordis.Context[V],
  definition : SkillDefinition,
) -> Result[() -> Unit, String] {
  if !is_skill_name(definition.summary.name) {
    return Err("invalid skill name \"" + definition.summary.name + "\"")
  }
  if definition.summary.description.length() == 0 {
    return Err(
      "skill \"" + definition.summary.name + "\" requires a description",
    )
  }
  let registry = self
  // First-wins within the exact layer: the global layer for an unscoped
  // context, the scope's own layer otherwise (`:441-446`).
  let existing = match @scope.scope_of(ctx) {
    Some(key) =>
      match self.layers.peek(Some(key)) {
        Some(layer) => layer.runtime.has(definition.summary.name)
        None => false
      }
    None => self.layers.global().runtime.has(definition.summary.name)
  }
  if existing {
    (self.warning_sink.val)(
      "runtime skill \"" +
      definition.summary.name +
      "\" ignored because it is already registered",
    )
    return Ok(fn() { () })
  }
  self.layers.effect(ctx, fn(layer) {
    let name = definition.summary.name
    layer.runtime.set(name, definition)
    Ok(fn() {
      let _ = layer.runtime.delete(name)
      registry.invalidate()
    })
  })
}

///|
/// List invocation-neutral skill summaries for a workspace.
/// Source: `:470-473` `list`.
pub fn[V] SkillRegistry::list(
  self : SkillRegistry[V],
  lookup : SkillLookup,
  scope? : @scope.ScopeKey,
) -> Array[SkillSummary] raise SkillError {
  self.snapshot(lookup, scope?).skills
}

///|
/// Observe the current invocation-neutral catalog and whether discovery
/// completed.
/// Source: `:481-489` `snapshot`.
pub fn[V] SkillRegistry::snapshot(
  self : SkillRegistry[V],
  lookup : SkillLookup,
  scope? : @scope.ScopeKey,
) -> SkillCatalogSnapshot raise SkillError {
  let collected = self.collect(lookup, scope)
  let skills = collected.0.map(fn(entry) { entry.candidate.summary })
  // Sorted by name in UTF-16 code-unit order (`:797-799`).
  let sorted = skills.copy()
  sorted.sort_by(fn(a, b) { compare_utf16(a.name, b.name) })
  { skills: sorted, complete: collected.1, }
}

///|
/// Load and validate the winning candidate for one name.
/// Source: `:500-517` `get`.
pub fn[V] SkillRegistry::get(
  self : SkillRegistry[V],
  name : String,
  lookup : SkillLookup,
  scope? : @scope.ScopeKey,
) -> SkillDefinition? raise SkillError {
  if !is_skill_name(name) {
    return None
  }
  let collected = self.collect(lookup, scope)
  let mut entry : IndexedCandidate? = None
  for candidate_entry in collected.0 {
    if entry is None && candidate_entry.candidate.summary.name == name {
      entry = Some(candidate_entry)
    }
  }
  match entry {
    None => None
    Some(entry) => {
      // Runtime entries carry their definition; provider entries load
      // through the provider that listed the winner.
      let loaded : SkillDefinition? = match entry.runtime {
        Some(definition) => Some(definition)
        None =>
          match entry.get_provider {
            Some(provider) =>
              match (provider.get)(entry.candidate, lookup) {
                Ok(definition) => definition
                // A provider read failure is typed as the shared read code;
                // the path names the file when the candidate carries one.
                Err(reason) =>
                  raise ReadFailed(
                    entry.candidate.summary.path.unwrap_or(
                      entry.candidate.summary.name,
                    ),
                    reason,
                  )
              }
            None => None
          }
      }
      match loaded {
        None => None
        Some(definition) => {
          validate_definition(definition)
          if definition.summary.name != entry.candidate.summary.name {
            // A stale definition: the winner it selected no longer matches.
            None
          } else {
            Some(definition)
          }
        }
      }
    }
  }
}

///|
/// Collect the winning candidates: global layer first, then the scope
/// chain farthest ancestor first, so the nearest layer's same-name entry
/// replaces farther ones; rank decides duplicates only within one layer.
/// Source: `:551-619` `collectFresh` + `collectLayer` +
/// `listLayerCandidates`.
fn[V] SkillRegistry::collect(
  self : SkillRegistry[V],
  lookup : SkillLookup,
  scope : @scope.ScopeKey?,
) -> (Array[IndexedCandidate], Bool) raise SkillError {
  let mut complete = true
  let merged : @util.KeyedValues[String, IndexedCandidate] = @util.KeyedValues::new()
  let layers : Array[SkillLayer] = [self.layers.global()]
  for layer in self.layers.chain_layers(scope) {
    layers.push(layer)
  }
  for layer in layers {
    let outcome = collect_layer(self, layer, lookup)
    if !outcome.1 {
      complete = false
    }
    for entry in outcome.0 {
      merged.set(entry.candidate.summary.name, entry)
    }
  }
  (merged.values(), complete)
}

///|
/// Collect one layer's winners in rank order.
fn[V] collect_layer(
  registry : SkillRegistry[V],
  layer : SkillLayer,
  lookup : SkillLookup,
) -> (Array[IndexedCandidate], Bool) raise SkillError {
  let listed = list_layer_candidates(registry, layer, lookup)
  let candidates = listed.0
  let complete = listed.1
  // Rank, then provider order, then local order (`:807-811`).
  candidates.sort_by(fn(a, b) {
    if a.candidate.rank != b.candidate.rank {
      if a.candidate.rank < b.candidate.rank {
        -1
      } else {
        1
      }
    } else if a.provider_order != b.provider_order {
      a.provider_order - b.provider_order
    } else {
      a.local_order - b.local_order
    }
  })
  let seen : @util.KeyedValues[String, Unit] = @util.KeyedValues::new()
  let winners : Array[IndexedCandidate] = []
  for entry in candidates {
    let name = entry.candidate.summary.name
    if seen.has(name) {
      (registry.warning_sink.val)(
        "skill \"" +
        name +
        "\" from " +
        entry.candidate.summary.source +
        " ignored because a higher-priority skill already exists",
      )
      continue
    }
    seen.set(name, ())
    winners.push(entry)
  }
  (winners, complete)
}

///|
/// The runtime candidates plus every provider's observation for one layer.
fn[V] list_layer_candidates(
  registry : SkillRegistry[V],
  layer : SkillLayer,
  lookup : SkillLookup,
) -> (Array[IndexedCandidate], Bool) raise SkillError {
  let candidates : Array[IndexedCandidate] = []
  let mut complete = true
  // Runtime skills first, in name order, at the runtime rank.
  let runtime_names = layer.runtime.values().map(fn(d) { d.summary.name })
  runtime_names.sort_by(fn(a, b) { compare_utf16(a, b) })
  let mut runtime_order = 0
  for name in runtime_names {
    match layer.runtime.get(name) {
      Some(skill) => {
        candidates.push({
          candidate: runtime_candidate(skill),
          provider_order: -1,
          local_order: runtime_order,
          runtime: Some(skill),
          get_provider: None,
        })
        runtime_order = runtime_order + 1
      }
      None => ()
    }
  }
  // Then every provider, in registration order.
  for registered in layer.providers.values().to_array() {
    let mut local_order = 0
    let observation = match (registered.provider.list)(lookup) {
      Ok(observation) => observation
      Err(reason) => {
        complete = false
        (registry.warning_sink.val)(
          "skill provider \"" +
          registered.provider.name +
          "\" skipped: " +
          reason,
        )
        continue
      }
    }
    // An explicit incomplete observation still contributes its candidates.
    if !observation.complete {
      complete = false
    }
    for candidate in observation.candidates {
      validate_candidate(candidate, registered.provider.name)
      candidates.push({
        candidate,
        provider_order: registered.order,
        local_order,
        runtime: None,
        get_provider: Some(registered.provider),
      })
      local_order = local_order + 1
    }
  }
  (candidates, complete)
}

///|
/// Validate one provider-returned candidate before the registry merges or
/// loads it. Structural field types are already guaranteed by the port's
/// typed payloads; the semantic checks match upstream.
/// Source: `:709-741` `validateCandidate`.
fn validate_candidate(
  candidate : SkillCandidate,
  provider_name : String,
) -> Unit raise SkillError {
  let summary = candidate.summary
  if !is_skill_name(summary.name) {
    raise InvalidDefinition(
      "skill provider \"" +
      provider_name +
      "\" returned invalid skill name \"" +
      summary.name +
      "\"",
    )
  }
  if summary.description.length() == 0 {
    raise InvalidDefinition(
      "skill provider \"" +
      provider_name +
      "\" returned skill \"" +
      summary.name +
      "\" without a description",
    )
  }
  if summary.provider != provider_name {
    raise InvalidDefinition(
      "skill provider \"" +
      provider_name +
      "\" returned skill \"" +
      summary.name +
      "\" for provider \"" +
      summary.provider +
      "\"",
    )
  }
  if candidate.rank.is_nan() || candidate.rank.is_inf() {
    raise InvalidDefinition(
      "skill provider \"" +
      provider_name +
      "\" returned skill \"" +
      summary.name +
      "\" with an invalid rank",
    )
  }
}

///|
/// Validate one loaded definition before the registry returns it.
/// Source: `:759-770` `validateDefinition`, reduced to the semantic checks
/// the port's typed fields still permit.
fn validate_definition(definition : SkillDefinition) -> Unit raise SkillError {
  let summary = definition.summary
  if !is_skill_name(summary.name) {
    raise InvalidDefinition(
      "loaded skill has invalid name \"" + summary.name + "\"",
    )
  }
  if summary.description.length() == 0 {
    raise InvalidDefinition(
      "loaded skill \"" + summary.name + "\" requires a description",
    )
  }
}

///|
/// The runtime candidate shape for one registered skill.
/// Source: `:691-705` `runtimeCandidate`.
fn runtime_candidate(skill : SkillDefinition) -> SkillCandidate {
  {
    summary: skill.summary,
    rank: runtime_rank,
    locator: Json::string(skill.summary.name),
    metadata: skill.metadata,
  }
}

///|

///|
/// Compare two strings by UTF-16 code units (chain theme 6).
pub fn compare_utf16(left : String, right : String) -> Int {
  let a = left.code_units()
  let b = right.code_units()
  let shared = if a.length() < b.length() { a.length() } else { b.length() }
  for index = 0; index < shared; index = index + 1 {
    if a[index] != b[index] {
      return if a[index] < b[index] { -1 } else { 1 }
    }
  }
  if a.length() == b.length() {
    0
  } else if a.length() < b.length() {
    -1
  } else {
    1
  }
}
