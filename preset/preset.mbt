// Declarative Agent capability sets, activation diagnostics, and session
// binding.
//
// Ported from deepseek-harness `packages/preset/agent-preset-registry`:
// `src/definition.ts` (39 lines, `PresetDefinition` and
// `entryListProblem`), `src/session.ts` (47 lines, the `agentPreset`
// projection and the `agent-preset/selected` event), `src/types.ts` (the
// client-safe `AgentPresetRow`/`AgentPresetRoster`), `src/display.ts` (73
// lines, the built-in display copy), and the registry's roster/resolve/
// select semantics from `src/index.ts:54-414`.
//
// # Deviations from the TS source, all deliberate
//
// **The plugin loader is not ported, so a preset has no mounted tree.**
// TS activates a definition by loading its child plugins into an isolated
// scope generation (`mountPreset`, `auditRows`, `loader.await()`), and
// every composition API — `mount`/`bind`/`composeFrom`/`recompose`/
// `acquireScope`/`inspectCompositions`/`compositionInventory` — reads that
// tree. `cordis-plugin-loader` is outside this port's package set, so the
// port's registry keeps the definition table, the activation DIAGNOSTIC
// (`entryListProblem` is the portable activation: a problem marks the row
// broken exactly as a mount failure did), the roster, and the session
// binding. `select` validates and records the selection; it does not
// re-mount a composition, and the scope-generation machinery (users,
// bindings, `bindScopeParent`) has no port. The `agent-preset` wrapper
// package (`src/preset.ts`) exists only to preserve loader child
// expressions and is not ported.
//
// **The blank-session check scans the session log.** TS read
// `agents.turnBoundaryOf(session)`; the port scans the committed events
// for any turn boundary — the same "no open turn and no finished turn"
// fact, derived where it is recorded.
//
// **The Typert remote surface folds into plain functions.** `@Remote`
// decorators (`remoteExportList`, `readDocument`, `select`) become the
// ordinary methods they wrapped; `RemoteError` codes are the error
// strings. `readDocument`'s YAML dump of the loader dialect is not ported —
// the document carries the declared rows as JSON.
//
// **Roster sorting uses explicit UTF-16 code-unit comparison** (chain
// theme 6), the port's stand-in for `localeCompare`.

///|
/// The durable event recording a preset selection.
/// Source: `session.ts:31` the `SessionEventMap` augmentation.
pub let selected_event : String = "agent-preset/selected"

///|
/// The projection key holding the session's current preset.
/// Source: `session.ts:42`.
pub let projection_key : String = "agentPreset"

///|
/// One declared child plugin row: a plugin `name`, optionally a `group`
/// whose `config` holds a nested row list.
/// Source: `definition.ts:10` the entry-row shape.
pub(all) struct PresetPluginRow {
  /// The plugin's import name.
  name : String
  /// Whether this row is a nested group.
  group : Bool
  /// The row's config: a nested row list for groups, an object otherwise.
  config : Json
} derive(Eq, @debug.Debug)

///|
/// Identity, display fields, and child plugin rows of one preset.
/// Source: `definition.ts:5` `PresetDefinition`.
pub(all) struct PresetDefinition {
  /// Stable identity.
  id : String
  /// Display name the preset published.
  name : String?
  /// One sentence on what the preset is for.
  description : String?
  /// Roster ordering hint.
  order : Double?
  /// The declared child plugin rows.
  plugins : Array[PresetPluginRow]
} derive(Eq, @debug.Debug)

///|
/// Validate a parsed entry list, including nested groups.
/// Source: `definition.ts:18-39` `entryListProblem`.
pub fn entry_list_problem(rows : Json, at? : String = "") -> String? {
  match rows {
    Array(row_values) => {
      for index, row in row_values {
        let label = if at == "" {
          "row " + (index + 1).to_string()
        } else {
          at + " row " + (index + 1).to_string()
        }
        match row {
          Object(fields) => {
            let name = match fields.get("name") {
              Some(String(name)) => name
              _ => ""
            }
            if name == "" {
              return Some(
                label + " names no plugin (a \"name\" string is required)",
              )
            }
            let group = match fields.get("group") {
              Some(True) => true
              _ => false
            }
            if group {
              let nested_config = match fields.get("config") {
                Some(config) => config
                None => Json::null()
              }
              match entry_list_problem(nested_config, at=label) {
                Some(problem) => return Some(problem)
                None => ()
              }
            }
          }
          _ =>
            return Some(
              label + " is not a plugin row (expected a map with a \"name\")",
            )
        }
      }
      None
    }
    _ =>
      if at == "" {
        Some("the composition must be a top-level list of plugin rows")
      } else {
        Some("group " + at + " must hold a list of plugin rows")
      }
  }
}

///|
/// One declared preset as a client reads it.
/// Source: `types.ts:8` `AgentPresetRow` plus the roster's `isDefault`.
pub(all) struct AgentPresetRow {
  /// Stable identifier; also the label's fallback.
  id : String
  /// Whether a session naming no preset composes this one.
  is_default : Bool
  /// Display name the preset published.
  name : String?
  /// One sentence on what the preset is for.
  description : String?
  /// Roster ordering hint.
  order : Double?
  /// Why this preset cannot compose a session; absent when it can.
  broken : String?
} derive(Eq, @debug.Debug)

///|
/// The roster one deployment currently supplies.
/// Source: `types.ts:22` `AgentPresetRoster`.
pub(all) struct AgentPresetRoster {
  /// Every current declaration, including activation failures.
  presets : Array[AgentPresetRow]
} derive(Eq, @debug.Debug)

///|
/// Dictionary keys carrying one shipped preset's display copy.
/// Source: `display.ts:11-16`.
pub(all) enum BuiltInPresetCopyKey {
  PresetStandardName
  PresetStandardDescription
  PresetPtcName
  PresetPtcDescription
  PresetMinimalName
  PresetMinimalDescription
  PresetCordisName
  PresetCordisDescription
} derive(Eq, @debug.Debug)

///|
/// The key's own name, the lookup a locale dictionary keys on.
pub fn BuiltInPresetCopyKey::name(self : BuiltInPresetCopyKey) -> String {
  match self {
    PresetStandardName => "presetStandardName"
    PresetStandardDescription => "presetStandardDescription"
    PresetPtcName => "presetPtcName"
    PresetPtcDescription => "presetPtcDescription"
    PresetMinimalName => "presetMinimalName"
    PresetMinimalDescription => "presetMinimalDescription"
    PresetCordisName => "presetCordisName"
    PresetCordisDescription => "presetCordisDescription"
  }
}

///|
/// The display keys of one shipped preset id, or `None` for a user row.
fn built_in_preset_keys(id : String) -> (String, String)? {
  match id {
    "standard" => Some(("presetStandardName", "presetStandardDescription"))
    "ptc" => Some(("presetPtcName", "presetPtcDescription"))
    "minimal" => Some(("presetMinimalName", "presetMinimalDescription"))
    "cordis" => Some(("presetCordisName", "presetCordisDescription"))
    _ => None
  }
}

///|
/// Whether a roster row is one of the shipped presets whose copy the
/// dictionaries carry.
/// Source: `display.ts:53-55` `isBuiltInPreset`.
pub fn is_built_in_preset(id : String, name : String?) -> Bool {
  name == None && built_in_preset_keys(id) != None
}

///|
/// Resolve preset display copy without making user-authored metadata
/// translatable.
/// Source: `display.ts:62-73` `presetDisplayText`.
pub fn preset_display_text(
  id : String,
  name : String?,
  description : String?,
  t : (String) -> String,
) -> (String, String?) {
  match (is_built_in_preset(id, name), built_in_preset_keys(id)) {
    (true, Some(keys)) => (t(keys.0), Some(t(keys.1)))
    _ =>
      match name {
        Some(name) => (name, description)
        None => (id, description)
      }
  }
}

///|
/// The state schema of the `agentPreset` projection: a string or null.
/// Source: `session.ts:35`.
fn agent_preset_state_schema(state : Json) -> Result[Unit, String] {
  match state {
    Null | String(_) => Ok(())
    _ => Err("agent preset state must be a string or null")
  }
}

///|
/// Read the `agentPreset` field off one `agent-preset/selected` payload.
fn payload_preset(data : Json) -> String? {
  match data {
    Object(entries) =>
      match entries.get("agentPreset") {
        Some(String(preset)) => Some(preset)
        _ => None
      }
    _ => None
  }
}

///|
/// Build the `agentPreset` projection definition: initialized from the
/// header's creation-time preset and advanced by selection events. The
/// saved selection is authoritative for restoration: subagent composition
/// reads it independently of its creator (`dsh-subagent` README).
/// Source: `session.ts:38-47` `agentPresetProjectionDefinition`.
pub fn agent_preset_projection() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    projection_key,
    agent_preset_state_schema,
    fn(header, _inherited) {
      match header.agent_preset {
        Some(preset) => Json::string(preset)
        None => Json::null()
      }
    },
    fn(state, event) {
      match event.data {
        Extension(name, data) if name == selected_event =>
          match payload_preset(data) {
            Some(preset) => Json::string(preset)
            None => state
          }
        _ => state
      }
    },
    wire=@session_projection.ProjectionWire::new(agent_preset_state_schema, fn(
      state,
    ) {
      state
    }),
    state_version=1,
  )
}

///|
/// The registry's configuration.
/// Source: `index.ts:57-59` `Config` — `default` names the composed
/// fallback; `selected_default` is the volatile settings lookup the port
/// takes as a closure.
pub(all) struct AgentPresetConfig {
  /// The deployment's default preset.
  default : String
  /// The volatile override a mounted settings provider answers, if any.
  selected_default : (() -> String?)?
}

///|
/// Every failure the registry reports. The TS `throw`/`RemoteError` sites
/// as one closed suberror.
pub(all) suberror PresetError {
  /// Empty id, or a duplicate declaration.
  Invalid(String)
  /// No declaration supplies the requested identity.
  NotFound(String, Array[String])
  /// The definition cannot compose a session.
  Broken(String, String)
  /// The session's conversation has started.
  Locked(String)
  /// The session log rejected the selection event.
  Session(String)
}

///|
/// The message of one preset failure.
pub fn PresetError::message(self : PresetError) -> String {
  match self {
    Invalid(reason) => reason
    NotFound(wanted, available) =>
      "Unknown agent preset: " +
      wanted +
      " (available: " +
      available.join(", ") +
      ")"
    Broken(wanted, reason) =>
      "agent preset " + wanted + " cannot compose a session: " + reason
    Locked(session_id) =>
      "This session has already started (" + session_id + ")"
    Session(reason) => reason
  }
}

///|
pub impl Show for PresetError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// Registry of declared presets and the selections live sessions retain.
/// Source: `index.ts:54` `AgentPresetRegistry`, reduced per the header's
/// loader deviation.
pub struct AgentPresetRegistry[V] {
  priv service : @cordis.Service[V]
  priv config : AgentPresetConfig
  priv projections : @session_projection.SessionProjectionRegistry[V]
  /// The declared definitions, keyed by id.
  priv definitions : @util.KeyedValues[String, PresetDefinition]
  /// Activation diagnostics, keyed by id; absent while usable.
  priv broken : @util.KeyedValues[String, String]
  priv warning_sink : Ref[(String) -> Unit]
}

///|
/// Create one registry and register its session projection.
pub fn[V] AgentPresetRegistry::new(
  ctx : @cordis.Context[V],
  projections~ : @session_projection.SessionProjectionRegistry[V],
  config~ : AgentPresetConfig,
) -> Result[AgentPresetRegistry[V], String] {
  let self : AgentPresetRegistry[V] = {
    service: @cordis.Service::new(ctx, "agentPresets"),
    config,
    projections,
    definitions: @util.KeyedValues::new(),
    broken: @util.KeyedValues::new(),
    warning_sink: { val: fn(_message) { () }, },
  }
  let _ = projections.register(agent_preset_projection()) catch {
    error => return Err(error.message())
  }
  Ok(self)
}

///|
/// Store this handle as this context's `agentPresets` service.
pub fn[V] AgentPresetRegistry::register_service(
  self : AgentPresetRegistry[V],
  wrap : (AgentPresetRegistry[V]) -> V,
) -> Result[() -> Unit, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Default preset for a subsequently created session.
/// Source: `index.ts:82` `defaultId`.
pub fn[V] AgentPresetRegistry::default_id(
  self : AgentPresetRegistry[V],
) -> String {
  match self.config.selected_default {
    Some(lookup) =>
      match lookup() {
        Some(selected) => selected
        None => self.config.default
      }
    None => self.config.default
  }
}

///|
/// Register a definition; an activation failure stays visible in the
/// roster. Returns the unregister disposer.
/// Source: `index.ts:97-117` `register` + `activate` (the diagnostic half).
pub fn[V] AgentPresetRegistry::register(
  self : AgentPresetRegistry[V],
  definition : PresetDefinition,
) -> Result[() -> Unit, String] {
  if definition.id.trim().length() == 0 {
    return Err("Preset id must not be empty")
  }
  if self.definitions.has(definition.id) {
    return Err("Duplicate agent preset: " + definition.id)
  }
  self.definitions.set(definition.id, definition)
  // The portable activation: an entry-list problem marks the row broken
  // exactly as a loader mount failure did.
  match entry_list_problem(rows_json(definition.plugins)) {
    Some(problem) => {
      self.broken.set(definition.id, problem)
      (self.warning_sink.val)("agent preset " + definition.id + ": " + problem)
    }
    None => ()
  }
  let registry = self
  let id = definition.id
  Ok(fn() {
    let _ = registry.definitions.delete(id)
    let _ = registry.broken.delete(id)
    ()
  })
}

///|
/// Render the declared rows back to their JSON entry-list form.
fn rows_json(rows : Array[PresetPluginRow]) -> Json {
  Json::array(
    rows.map(fn(row) {
      let fields : Map[String, Json] = Map([])
      fields["name"] = Json::string(row.name)
      if row.group {
        fields["group"] = Json::boolean(true)
      }
      fields["config"] = row.config
      Json::object(fields)
    }),
  )
}

///|
/// Read every declared preset, including activation failures, in roster
/// order: `order` ascending with unset last, then id by UTF-16 code units.
/// Source: `index.ts:193-205` `list`.
pub fn[V] AgentPresetRegistry::list(
  self : AgentPresetRegistry[V],
) -> Array[AgentPresetRow] {
  let default_id = self.default_id()
  let rows : Array[AgentPresetRow] = []
  for definition in self.definitions.values() {
    rows.push({
      id: definition.id,
      is_default: definition.id == default_id,
      name: definition.name,
      description: definition.description,
      order: definition.order,
      broken: self.broken.get(definition.id),
    })
  }
  rows.sort_by(fn(a, b) {
    let order_a = match a.order {
      Some(order) => order
      None => 1.0e308
    }
    let order_b = match b.order {
      Some(order) => order
      None => 1.0e308
    }
    if order_a != order_b {
      if order_a < order_b {
        -1
      } else {
        1
      }
    } else {
      compare_utf16(a.id, b.id)
    }
  })
  rows
}

///|
/// Compare two strings by UTF-16 code units, the JS `localeCompare` order
/// the roster used (chain theme 6).
fn compare_utf16(left : String, right : String) -> Int {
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

///|
/// The selection roster with defaults marked.
/// Source: `index.ts:210-214` `remoteExportList`.
pub fn[V] AgentPresetRegistry::roster(
  self : AgentPresetRegistry[V],
) -> AgentPresetRoster {
  { presets: self.list(), }
}

///|
/// Resolve an identity without starting an Agent.
/// Source: `index.ts:220-227` `resolve`.
pub fn[V] AgentPresetRegistry::resolve(
  self : AgentPresetRegistry[V],
  id? : String,
) -> Result[AgentPresetRow, PresetError] {
  let wanted = match id {
    Some(id) => id
    None => self.default_id()
  }
  match self.definitions.get(wanted) {
    None => Err(NotFound(wanted, self.definitions.values().map(fn(d) { d.id })))
    Some(definition) => {
      let broken = self.broken.get(wanted)
      if broken != None {
        return Err(Broken(wanted, broken.unwrap_or("")))
      }
      Ok({
        id: wanted,
        is_default: wanted == self.default_id(),
        name: definition.name,
        description: definition.description,
        order: definition.order,
        broken: None,
      })
    }
  }
}

///|
/// The preset recorded for a Session, including selections no longer in
/// the roster.
/// Source: `index.ts:89-91` `presetForSession`.
pub fn[V] AgentPresetRegistry::preset_for_session(
  self : AgentPresetRegistry[V],
  session : @session.Session,
) -> String? {
  let state = self.projections.state_of(session, projection_key) catch {
    _error => None
  }
  match state {
    Some(String(preset)) => Some(preset)
    _ => None
  }
}

///|
/// Whether a session is blank: no open turn and no finished turn.
/// Source: `index.ts:367-370` the `turnBoundaryOf` check, derived from
/// the committed events.
fn session_is_blank(session : @session.Session) -> Bool {
  for event in session.snapshot_events() {
    match event.data {
      TurnStart(_) | TurnEnd(_) => return false
      _ => ()
    }
  }
  true
}

///|
/// Select a preset before a session starts its first turn. A session
/// whose log already records the preset keeps it; nothing is logged or
/// announced. The selection is committed durably; the re-mount itself is
/// the loader deviation above.
/// Source: `index.ts:364-383` `select`, with `recompose` reduced to
/// validation.
pub fn[V] AgentPresetRegistry::select(
  self : AgentPresetRegistry[V],
  agent : @agent.Agent[V],
  agent_preset : String,
) -> String raise PresetError {
  if !session_is_blank(agent.session) {
    raise Locked(agent.session.id().value)
  }
  // A re-selection of the recorded preset is a no-op.
  if self.preset_for_session(agent.session) == Some(agent_preset) {
    return agent_preset
  }
  match self.resolve(id=agent_preset) {
    Err(NotFound(wanted, available)) => raise NotFound(wanted, available)
    Err(Broken(wanted, reason)) => raise Broken(wanted, reason)
    Err(Invalid(reason)) => raise Invalid(reason)
    Err(Locked(reason)) => raise Locked(reason)
    Err(Session(reason)) => raise Session(reason)
    Ok(_) => ()
  }
  let _ = agent.session.append(
    @session.Extension(
      selected_event,
      Json::object({ "agentPreset": Json::string(agent_preset) }),
    ),
  ) catch {
    error => raise Session(error.message())
  }
  agent_preset
}
