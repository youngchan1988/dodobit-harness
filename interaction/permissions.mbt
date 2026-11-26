// User-facing permission presets over the independent sandbox-mode and
// approval-policy knobs.
//
// Ported from deepseek-harness
// `packages/interaction/permission-presets/src/index.ts` (482 lines) and
// `src/types.ts` (63 lines): the preset option/selection vocabulary at
// `types.ts:13-39`, the reserved identities at `index.ts:73-86`, the knob
// state and its one-event transition at `:92-144`, the config table at
// `:152-193`, the derive mathematics at `:347-361`, `resolve`/`optionOf`
// at `:369-390`, the switch path at `:398-418`, and the creation-time
// fact filling at `:429-457`.
//
// # Deviations from the TS source, all deliberate
//
// **Sandbox mode is a local vocabulary, not `dsh-sandbox-policy`.** The
// three modes and the durable `sandbox/mode` event land here; the policy
// package that owns them upstream is outside this port's set, so
// `set_sandbox_mode` appends the event directly.
//
// **`ctx.shell.sandboxMode` is a constructor argument.** The confining
// executor's mode (`:215`) becomes `default_sandbox`; an unconfined
// composition (no mode) is a host decision, not a load-time rejection the
// port re-derives.
//
// **The `/permission` command, the settings default, and the Typert `set`
// Remote are not ported.** The command registry, the volatile settings
// provider, and the Remote/gateway layer are unported companion services
// (chain theme 8); `default_preset` is the configured table value.
// `registerAuto`'s admission gate becomes an optional callback the `auto`
// identity consults.
//
// **The `set` Remote's resource rule survives as `set_preset`.** Upstream's
// `permissionPresets.set` declares no Session reader: the Session Controller's
// resolver names the call's `session` resource from `request.sessionId`, and an
// absent live Session is a `gateway/bad-request` refusal before anything is
// resolved or written. The port has no gateway, so `set_preset` performs that
// naming itself: it resolves the request's session id in the session store, and
// the same refusal answers when nothing holds the id. `set_preset_with_approval`
// is the host-callable form upstream's private `switchPreset` gives a caller
// that holds the target's Agent: it routes the approval knob through that
// caller so the approval service's model-visible notice is the one queued.
//
// **`pinInitialPermission` is host-called.** TS hooked `agent/created`
// with a prepended listener; the port exposes the same fact filling for
// the host to call at agent creation.

///|
/// The sandbox mode vocabulary.
/// Source: `permission-presets/src/index.ts:109-114` the zod union, from
/// `dsh-sandbox-policy`'s `SANDBOX_MODES`.
pub(all) enum SandboxMode {
  ReadOnly
  WorkspaceWrite
  DangerFullAccess
} derive(Eq, @debug.Debug)

///|
/// The mode's own name.
pub fn SandboxMode::name(self : SandboxMode) -> String {
  match self {
    ReadOnly => "read-only"
    WorkspaceWrite => "workspace-write"
    DangerFullAccess => "danger-full-access"
  }
}

///|
/// Parse one mode name, or `None`.
pub fn sandbox_mode_of(name : String) -> SandboxMode? {
  match name {
    "read-only" => Some(ReadOnly)
    "workspace-write" => Some(WorkspaceWrite)
    "danger-full-access" => Some(DangerFullAccess)
    _ => None
  }
}

///|
/// The durable sandbox-mode event type. Source: the `sandbox/mode`
/// `SessionEventMap` member this package's knob fold reads.
pub let sandbox_mode_event : String = "sandbox/mode"

///|
/// The durable preset-selection event type.
/// Source: `index.ts:45-55`.
pub let permission_preset_event : String = "permission/preset"

///|
/// Append the durable sandbox-mode override.
pub fn set_sandbox_mode(
  session : @session.Session,
  mode : SandboxMode,
) -> Unit raise @session.SessionError {
  let _ = session.append(
    @session.Extension(
      sandbox_mode_event,
      Json::object({ "mode": Json::string(mode.name()) }),
    ),
  )
}

///|
/// One preset's sandbox/approval bundle and optional presentation.
/// Source: `index.ts:58-67` `PresetSpec`.
pub(all) struct PresetSpec {
  /// The `sandbox/mode` value the preset writes through.
  sandbox : SandboxMode
  /// The `approval/policy` value the preset writes through.
  approval : ApprovalPolicy
  /// The display label a client shows; the raw key when omitted.
  name : String?
  /// One user-facing sentence on what the preset means.
  description : String?
} derive(Eq, @debug.Debug)

///|
/// Returned when effective knob values match no available preset.
/// Source: `index.ts:73`.
pub let custom_preset : String = "custom"

///|
/// Canonical identity of the per-call review preset.
/// Source: `index.ts:76`.
pub let auto_preset : String = "auto"

///|
/// The fixed execution bundle for the live Auto integration.
/// Source: `index.ts:83-86`.
fn auto_preset_spec() -> PresetSpec {
  { sandbox: DangerFullAccess, approval: Ask, name: None, description: None, }
}

///|
/// Presentation for an available preset or the derived `custom` value.
/// Source: `types.ts:13` `PresetOption`.
pub(all) struct PresetOption {
  /// Stable option value: a preset key, live `auto`, or derived `custom`.
  value : String
  /// The display label.
  name : String
  /// One user-facing sentence on what the value means.
  description : String?
} derive(Eq, @debug.Debug)

///|
/// Process-level permission catalog.
/// Source: `types.ts:26` `PermissionCatalog`.
pub(all) struct PermissionCatalog {
  /// Every currently selectable preset, in contribution order.
  options : Array[PresetOption]
  /// Configured presets eligible as defaults for future sessions.
  default_options : Array[PresetOption]
  /// Effective default when the config field is omitted.
  default_preset : String
} derive(Eq, @debug.Debug)

///|
/// Request of the `permissionPresets.set` operation: switch one live Session
/// to another preset. The call's Session resource is the Session named here, so
/// the refusal comes before any preset is resolved or written.
/// Source: `types.ts` `PermissionPresetSetRequest`.
pub(all) struct PermissionPresetSetRequest {
  /// Live Session whose knobs the switch writes.
  session_id : @session.SessionId
  /// Preset name to switch to; an unknown name refuses without writing.
  preset : String
}

///|
/// The projection's knob state: the last seen value of each knob event,
/// null before an override.
/// Source: `index.ts:92-99` `KnobState` + `:102-105`.
pub(all) struct KnobState {
  /// Last `permission/preset` payload, or `None`.
  preset : String?
  /// Last `sandbox/mode` payload, or `None`.
  sandbox : SandboxMode?
  /// Last `approval/policy` payload, or `None`.
  approval : ApprovalPolicy?
  /// Whether the log contains a constructor-seed boundary.
  seeded : Bool
} derive(Eq, @debug.Debug)

///|
/// The empty knob state: every knob at its composition default.
/// Source: `:119`.
pub fn empty_knobs() -> KnobState {
  { preset: None, sandbox: None, approval: None, seeded: false, }
}

///|
/// The service configuration: preset table and default.
/// Source: `index.ts:152-166` `Config`.
pub(all) struct PermissionConfig {
  /// The preset table: name → knob bundle.
  presets : Map[String, PresetSpec]
  /// Default for new sessions.
  default_preset : String
  /// The deployment's composed sandbox default.
  default_sandbox : SandboxMode
  /// The deployment's composed approval default.
  default_approval : ApprovalPolicy
}

///|
/// The schema-default preset table.
/// Source: `:177-192`.
pub fn default_permission_presets() -> Map[String, PresetSpec] {
  Map([
    (
      "workspace-write",
      {
        sandbox: WorkspaceWrite,
        approval: Ask,
        name: Some("workspace-write"),
        description: Some(
          "Write inside the workspace and permitted temporary directories; wider retries require approval.",
        ),
      },
    ),
    (
      "danger-full-access",
      {
        sandbox: DangerFullAccess,
        approval: Never,
        name: Some("danger-full-access"),
        description: Some("Full file access without approval prompts."),
      },
    ),
  ])
}

///|
/// Every failure the permission service raises.
pub(all) suberror PermissionError {
  /// A reserved name was configured as a table entry.
  Reserved(String)
  /// The composed defaults match no preset.
  NoDefaultMatch
  /// An unknown preset name was requested.
  UnknownPreset(String)
  /// The durable append failed.
  Session(String)
  /// The `set` operation refused the call; the message names the cause.
  /// Source: the `RemoteError('gateway/bad-request', ...)` wrap in `switchPreset`.
  BadRequest(String)
}

///|
/// The message of one permission failure.
pub fn PermissionError::message(self : PermissionError) -> String {
  match self {
    Reserved(name) =>
      "permission: \"" + name + "\" is reserved and cannot name a table entry"
    NoDefaultMatch =>
      "permission: composed sandbox and approval defaults match no preset; configure defaultPreset explicitly"
    UnknownPreset(name) => "permission: unknown preset \"" + name + "\""
    Session(reason) => reason
    BadRequest(reason) => reason
  }
}

///|
/// The wire code the `set` operation answers with, when one applies.
/// Source: `RemoteError('gateway/bad-request', ...)`.
pub fn PermissionError::code(self : PermissionError) -> String? {
  match self {
    UnknownPreset(_) | BadRequest(_) => Some("gateway/bad-request")
    Reserved(_) | NoDefaultMatch | Session(_) => None
  }
}

///|
pub impl Show for PermissionError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// Owns the deployment's configured permission presets and their write
/// path.
/// Source: `index.ts:174` `PermissionPresetService`.
pub struct PermissionPresetService[V] {
  priv service : @cordis.Service[V]
  priv projections : @session_projection.SessionProjectionRegistry[V]
  /// The session store the `set` operation names its target Session in.
  priv sessions : @session.SessionStore
  priv config : PermissionConfig
  /// The live Auto admission gate, while its registration is active.
  priv auto_admit : Ref[() -> Bool]
}

///|
/// The service name.
pub let permission_presets_service_name : String = "permissionPresets"

///|
/// Create one permission-preset service; the reserved names and the
/// default's resolvability are validated.
pub fn[V] PermissionPresetService::new(
  ctx : @cordis.Context[V],
  projections~ : @session_projection.SessionProjectionRegistry[V],
  sessions~ : @session.SessionStore,
  config : PermissionConfig,
) -> Result[PermissionPresetService[V], PermissionError] {
  if config.presets.contains(custom_preset) {
    return Err(Reserved(custom_preset))
  }
  if config.presets.contains(auto_preset) {
    return Err(Reserved(auto_preset))
  }
  // The default must resolve and must not be the derived custom state.
  match resolve_preset(config, config.default_preset) {
    None =>
      // An inferred default that matches nothing is a misconfiguration.
      if !config.presets.contains(config.default_preset) {
        return Err(UnknownPreset(config.default_preset))
      }
    Some(_) => ()
  }
  if config.default_preset == custom_preset {
    return Err(NoDefaultMatch)
  }
  let _ = projections.register(
    @session_projection.ProjectionDefinition::new(
      "permissions",
      fn(_state) { Ok(()) },
      fn(_header, _inherited) { knobs_json(empty_knobs()) },
      fn(state, event) {
        match event.data {
          Extension(name, data) if name == permission_preset_event =>
            match payload_field(data, "preset") {
              Some(preset) =>
                knobs_from(state, {
                  preset: Some(preset),
                  sandbox: None,
                  approval: None,
                  seeded: false,
                })
              None => state
            }
          Extension(name, data) if name == sandbox_mode_event =>
            match payload_field(data, "mode") {
              Some(mode) =>
                knobs_from(state, {
                  preset: None,
                  sandbox: sandbox_mode_of(mode),
                  approval: None,
                  seeded: false,
                })
              None => state
            }
          Extension(name, data) if name == policy_event =>
            match payload_field(data, "policy") {
              Some(policy) =>
                knobs_from(state, {
                  preset: None,
                  sandbox: None,
                  approval: approval_policy_of(policy),
                  seeded: false,
                })
              None => state
            }
          SessionEndSeed(_) =>
            knobs_from(state, {
              preset: None,
              sandbox: None,
              approval: None,
              seeded: true,
            })
          _ => state
        }
      },
      wire=@session_projection.ProjectionWire::new(fn(_view) { Ok(()) }, fn(
        state,
      ) {
        Json::object({
          "currentValue": Json::string(
            derive_knobs(
              config,
              match knobs_of(state) {
                Some(knobs) => knobs
                None => empty_knobs()
              },
              None,
            ),
          ),
        })
      }),
      state_version=2,
    ),
  ) catch {
    error => return Err(PermissionError::Session(error.message()))
  }
  Ok({
    service: @cordis.Service::new(ctx, permission_presets_service_name),
    projections,
    sessions,
    config,
    auto_admit: { val: fn() { true }, },
  })
}

///|
/// The store-this-handle registration.
pub fn[V] PermissionPresetService::register_service(
  self : PermissionPresetService[V],
  wrap : (PermissionPresetService[V]) -> V,
) -> Result[() -> Unit, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Publish the fixed current-session Auto preset for this service's
/// lifetime; `admit` is the synchronous gate live Auto selection and
/// restore consult.
/// Source: `:306-315` `registerAuto`.
pub fn[V] PermissionPresetService::register_auto(
  self : PermissionPresetService[V],
  admit : () -> Bool,
) -> Unit {
  self.auto_admit.val = admit
}

///|
/// The advertised preset names: configured entries in declaration order,
/// followed by Auto while its integration is live.
/// Source: `:283-286` `names`.
pub fn[V] PermissionPresetService::names(
  self : PermissionPresetService[V],
) -> Array[String] {
  let names : Array[String] = []
  for name in self.config.presets.keys() {
    names.push(name)
  }
  names.push(auto_preset)
  names
}

///|
/// Read the complete process-level catalog.
/// Source: `:292-299` `catalog`.
pub fn[V] PermissionPresetService::catalog(
  self : PermissionPresetService[V],
) -> PermissionCatalog {
  let options : Array[PresetOption] = []
  for name in self.names() {
    options.push(self.option_of(name))
  }
  let default_options : Array[PresetOption] = []
  for name in self.config.presets.keys() {
    default_options.push(self.option_of(name))
  }
  { options, default_options, default_preset: self.config.default_preset, }
}

///|
/// Resolve an available preset's knob bundle.
/// Source: `:369-377` `resolve`.
pub fn[V] PermissionPresetService::resolve(
  self : PermissionPresetService[V],
  name : String,
) -> Result[PresetSpec, PermissionError] {
  match resolve_preset(self.config, name) {
    Some(spec) => Ok(spec)
    None => Err(UnknownPreset(name))
  }
}

///|
/// Build the client option for an available preset or `custom`.
/// Source: `:384-390` `optionOf`.
pub fn[V] PermissionPresetService::option_of(
  self : PermissionPresetService[V],
  name : String,
) -> PresetOption {
  if name == custom_preset {
    return {
      value: custom_preset,
      name: "Custom",
      description: Some(
        "Current sandbox and approval settings do not match a preset.",
      ),
    }
  }
  match resolve_preset(self.config, name) {
    None =>
      // Unreachable through `names`; the fallback keeps the shape total.
      { value: name, name, description: None, }
    Some(spec) => {
      let display_name = match spec.name {
        Some(display) => display
        None => name
      }
      { value: name, name: display_name, description: spec.description, }
    }
  }
}

///|
/// The session's folded knob state.
fn[V] PermissionPresetService::knob_state(
  self : PermissionPresetService[V],
  session : @session.Session,
) -> KnobState {
  let state = self.projections.state_of(session, "permissions") catch {
    _error => return empty_knobs()
  }
  match state {
    Some(state) =>
      match knobs_of(state) {
        Some(knobs) => knobs
        None => empty_knobs()
      }
    None => empty_knobs()
  }
}

///|
/// Resolve the preset matching the effective knob values; a still-matching
/// last selection wins shared-bundle ties, and a still-selected Auto also
/// matches the `never` approval policy.
/// Source: `:343-345` `current` + `:348-361` `derive`.
pub fn[V] PermissionPresetService::current(
  self : PermissionPresetService[V],
  session : @session.Session,
) -> String {
  let state = self.knob_state(session)
  derive_knobs(self.config, state, None)
}

///|
/// The derive mathematics over one folded knob state.
/// Source: `:348-361` `derive`, with the live Auto admission folded as the
/// optional gate.
fn derive_knobs(
  config : PermissionConfig,
  state : KnobState,
  auto_admit : (() -> Bool)?,
) -> String {
  let sandbox = match state.sandbox {
    Some(sandbox) => sandbox
    None => config.default_sandbox
  }
  let approval = match state.approval {
    Some(approval) => approval
    None => config.default_approval
  }
  let matches = fn(spec : PresetSpec) {
    spec.sandbox == sandbox && spec.approval == approval
  }
  match state.preset {
    Some(preset) => {
      let spec = resolve_preset(config, preset)
      match spec {
        Some(spec) =>
          if matches(spec) {
            return preset
          } else if preset == auto_preset &&
            spec.sandbox == sandbox &&
            approval is Never {
            return preset
          }
        None =>
          if preset == auto_preset &&
            auto_preset_spec().sandbox == sandbox &&
            approval is Never &&
            auto_admit is Some(_) {
            return preset
          }
      }
    }
    None => ()
  }
  for name in config.presets.keys() {
    match config.presets.get(name) {
      Some(spec) => if matches(spec) { return name }
      None => ()
    }
  }
  custom_preset
}

///|
/// Resolve one configured or live-Auto bundle without raising.
/// Source: `:476-479` `specOf`.
fn resolve_preset(config : PermissionConfig, name : String) -> PresetSpec? {
  match config.presets.get(name) {
    Some(spec) => Some(spec)
    None => if name == auto_preset { Some(auto_preset_spec()) } else { None }
  }
}

///|
/// Record a changed preset, then update each changed knob through its own
/// setter. Selecting the effective preset again appends nothing.
/// Source: `:398-418` `set` + `apply`.
pub fn[V] PermissionPresetService::set(
  self : PermissionPresetService[V],
  session : @session.Session,
  name : String,
) -> Unit raise PermissionError {
  self.apply(session, name, fn(session, policy) raise PermissionError {
    set_approval_policy(session, policy) catch {
      error => raise PermissionError::Session(error.message())
    }
  })
}

///|
/// Switch one live Session to another preset, naming the target the way
/// upstream's Session resource resolver did: from the request's session id.
/// The switch writes the approval knob directly, so no Agent notice is queued.
/// Source: `index.ts` `setPreset`.
pub fn[V] PermissionPresetService::set_preset(
  self : PermissionPresetService[V],
  request : PermissionPresetSetRequest,
) -> Result[String, PermissionError] {
  self.set_preset_with_approval(request, fn(
    session,
    policy,
  ) raise PermissionError {
    set_approval_policy(session, policy) catch {
      error => raise PermissionError::Session(error.message())
    }
  })
}

///|
/// Apply one `set` request, letting the caller own the approval write so a
/// caller holding the target's Agent can route it through the approval service
/// and keep that switch's model-visible notice.
/// Source: `index.ts` `switchPreset`.
pub fn[V] PermissionPresetService::set_preset_with_approval(
  self : PermissionPresetService[V],
  request : PermissionPresetSetRequest,
  set_approval : (@session.Session, ApprovalPolicy) -> Unit raise PermissionError,
) -> Result[String, PermissionError] {
  let session = match self.sessions.get(request.session_id) {
    Some(session) => session
    None =>
      return Err(
        BadRequest(
          "permission: no live session \"" + request.session_id.value + "\"",
        ),
      )
  }
  let outcome : Result[Unit, PermissionError] = Ok(
    self.apply(session, request.preset, set_approval),
  ) catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => Ok(self.current(session))
    Err(error) => Err(BadRequest(error.message()))
  }
}

///|
/// Apply one preset switch, writing each changed knob. `set_approval` writes
/// the approval policy, which is the caller's choice of direct write or the
/// approval service's notice-producing switch.
/// Source: `index.ts` `apply`.
fn[V] PermissionPresetService::apply(
  self : PermissionPresetService[V],
  session : @session.Session,
  name : String,
  set_approval : (@session.Session, ApprovalPolicy) -> Unit raise PermissionError,
) -> Unit raise PermissionError {
  let spec = match resolve_preset(self.config, name) {
    Some(spec) => spec
    None => raise UnknownPreset(name)
  }
  if name == auto_preset {
    let _ = (self.auto_admit.val)()
  }
  let current = self.current(session)
  let knobs = self.knob_state(session)
  if current != name {
    let _ = session.append(
      @session.Extension(
        permission_preset_event,
        Json::object({ "preset": Json::string(name) }),
      ),
    ) catch {
      error => raise PermissionError::Session(error.message())
    }
  }
  let effective_sandbox = match knobs.sandbox {
    Some(sandbox) => sandbox
    None => self.config.default_sandbox
  }
  if spec.sandbox != effective_sandbox {
    set_sandbox_mode(session, spec.sandbox) catch {
      error => raise PermissionError::Session(error.message())
    }
  }
  let effective_approval = match knobs.approval {
    Some(approval) => approval
    None => self.config.default_approval
  }
  if spec.approval != effective_approval {
    set_approval(session, spec.approval)
  }
}

///|
/// Fill every missing permission fact during Agent creation: a genuinely
/// fresh session uses the default; seeded or partially initialized
/// sessions preserve their effective values and only gain the missing
/// facts.
/// Source: `:429-457` `pinInitialPermission`.
pub fn[V] PermissionPresetService::pin_initial_permission(
  self : PermissionPresetService[V],
  session : @session.Session,
) -> Unit raise PermissionError {
  let state = self.knob_state(session)
  if state.preset == Some(auto_preset) {
    let admitted = (self.auto_admit.val)()
    if !admitted {
      raise UnknownPreset(
        "cannot restore preset \"auto\" without its active integration",
      )
    }
  }
  if state.preset == None &&
    state.sandbox == None &&
    state.approval == None &&
    !state.seeded {
    let name = self.config.default_preset
    let spec = match resolve_preset(self.config, name) {
      Some(spec) => spec
      None => raise UnknownPreset(name)
    }
    let _ = session.append(
      @session.Extension(
        permission_preset_event,
        Json::object({ "preset": Json::string(name) }),
      ),
    ) catch {
      error => raise PermissionError::Session(error.message())
    }
    set_sandbox_mode(session, spec.sandbox) catch {
      error => raise PermissionError::Session(error.message())
    }
    set_approval_policy(session, spec.approval) catch {
      error => raise PermissionError::Session(error.message())
    }
    return
  }
  let effective = derive_knobs(self.config, state, Some(self.auto_admit.val))
  if state.preset == None && effective != custom_preset {
    let _ = session.append(
      @session.Extension(
        permission_preset_event,
        Json::object({ "preset": Json::string(effective) }),
      ),
    ) catch {
      error => raise PermissionError::Session(error.message())
    }
  }
  if state.sandbox == None {
    set_sandbox_mode(session, self.config.default_sandbox) catch {
      error => raise PermissionError::Session(error.message())
    }
  }
  if state.approval == None {
    set_approval_policy(session, self.config.default_approval) catch {
      error => raise PermissionError::Session(error.message())
    }
  }
}

///|
/// Serialize one knob state.
fn knobs_json(knobs : KnobState) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["preset"] = match knobs.preset {
    Some(preset) => Json::string(preset)
    None => Json::null()
  }
  fields["sandbox"] = match knobs.sandbox {
    Some(mode) => Json::string(mode.name())
    None => Json::null()
  }
  fields["approval"] = match knobs.approval {
    Some(policy) => Json::string(policy.name())
    None => Json::null()
  }
  fields["seeded"] = Json::boolean(knobs.seeded)
  Json::object(fields)
}

///|
/// Read one knob state back off its serialized form.
fn knobs_of(state : Json) -> KnobState? {
  match state {
    Object(fields) => {
      let preset = match fields.get("preset") {
        Some(String(preset)) => Some(preset)
        _ => None
      }
      let sandbox = match fields.get("sandbox") {
        Some(String(mode)) => sandbox_mode_of(mode)
        _ => None
      }
      let approval = match fields.get("approval") {
        Some(String(policy)) => approval_policy_of(policy)
        _ => None
      }
      let seeded = match fields.get("seeded") {
        Some(True) => true
        _ => false
      }
      Some({ preset, sandbox, approval, seeded, })
    }
    _ => None
  }
}

///|
/// Overlay selected knobs onto one serialized state.
fn knobs_from(state : Json, overlay : KnobState) -> Json {
  let base = match knobs_of(state) {
    Some(knobs) => knobs
    None => empty_knobs()
  }
  knobs_json({
    preset: match overlay.preset {
      Some(preset) => Some(preset)
      None => base.preset
    },
    sandbox: match overlay.sandbox {
      Some(sandbox) => Some(sandbox)
      None => base.sandbox
    },
    approval: match overlay.approval {
      Some(approval) => Some(approval)
      None => base.approval
    },
    seeded: if overlay.seeded {
      true
    } else {
      base.seeded
    },
  })
}

///|
/// Read one string field off a durable payload.
fn payload_field(data : Json, key : String) -> String? {
  match data {
    Object(entries) =>
      match entries.get(key) {
        Some(String(value)) => Some(value)
        _ => None
      }
    _ => None
  }
}
