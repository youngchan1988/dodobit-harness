// The subagent capability seam: a named-provider registry plus a
// capability-validating start API.
//
// Ported from deepseek-harness `packages/subagent/subagent/src/index.ts`
// (`657` lines at the 0.2.1 baseline, `~640` after the 0.2.3-alpha.2
// rewrites): the provider registry and its events at `:194-306` and
// `:549-585`, the capability checks at `:633-653`, the depth vocabulary from
// `src/depth.ts`, the child-depth budget from `src/child-agent.ts:31-62`,
// sibling-name admission from `src/names.ts`, the
// in-process providers from `subagent-spawn-in-process` (59 lines) and
// `subagent-fork-in-process` (83 lines), and the child-session creation the
// TS manager owned (`src/manager.ts`).
//
// # Deviations from the TS source, all deliberate
//
// **The activation manager collapses into child creation.** TS's
// `SubagentManager` owned execution, residency, parked queues, interrupts,
// and drains (`src/manager.ts`, `src/activation.ts`); a synchronous port
// has no execution to own. `start_activation` validates capabilities and
// depth, admits a sibling name, asks the provider for its continuable
// contribution (the seed), creates the child session and agent, appends the
// descriptor inside the child's initial turn and the catalog entry on the
// parent, and publishes the lifecycle pair. The child's EXECUTION and result
// delivery are the host's, through the driver the child agent carries.
//
// **`SubagentResult` is not ported.** The awaited result promise, stop
// reasons, and final-output selection belong to the execution the host
// drives; the lifecycle end event carries the stop reason as data.
//
// **The remote/continuation surface is not ported.** `sendMessage`,
// `prompt`, `interrupt`, `drainDescendants`, `waitForChildren`, `capacityOf`,
// `namesOf`, `resolveName`, and the Typert remote faces are the async
// manager's; they need residency and an inbox. `root_of` derives the same
// tree root from durable header lineage instead, and `list_descendants` walks
// catalogs for discovery only.
//
// **Depth is header-derived.** `delegation_depth` on the session header is
// the monotone floor the TS doc names; the child stamps parent + 1. The
// runtime `AgentOptions.subagentDepth` arm of `delegationDepthOf`
// (`depth.ts:27`) has no port: the port's `AgentOptions` carries no such
// field, so `INVALID_DEPTH` has no producer.
//
// **Name admission holds no asynchronous window.** TS reserves a sibling name
// before its first await in the manager (`manager.ts:315-321`); the port's
// start is synchronous, so the reservation still runs — it keeps a failed
// start from leaking the name and documents the admission order — but no
// concurrent sibling can observe it between steps.
//
// **Archive admission is not ported.** `src/archive-admission.ts` answers
// `workspace/session-activity` and `workspace/session-stop` and rejects steps
// beneath archived ancestors; the workspace registry and archive lifecycle
// live outside this port's package set (`docs/porting-deviations.zh-CN.md`).
//
// **Structured-output completion is not ported.** `src/structured.ts` maps a
// blocked completion to `STRUCTURED_OUTPUT_PENDING_INPUT`; the port has no
// structured-output runtime, so the code has no producer.

///|
/// Identifies one accepted subagent run across its lifecycle pair.
/// Source: `types.ts:14` `SubagentRunId`.
pub(all) enum SubagentRunIdTag {
  SubagentRunIdTag
} derive(Eq, @debug.Debug)

///|
/// The `SubagentRunId` brand.
pub type SubagentRunId = @util.Branded[SubagentRunIdTag]

///|
/// Brand a run id.
pub fn subagent_run_id(id : String) -> SubagentRunId {
  @util.brand_string(id, SubagentRunIdTag)
}

///|
/// Start-time options supported by a registered backend.
/// Source: `types.ts:117-123` `SubagentCapabilities`.
pub(all) struct SubagentCapabilities {
  /// Supports child agent options.
  agent_options : Bool
  /// Supports selecting a preset independently of the parent's
  /// composition.
  agent_preset : Bool
  /// Supports an output schema.
  output_schema : Bool
  /// Supports a delegation depth limit.
  depth_limit : Bool
} derive(Eq, @debug.Debug)

///|
/// Task and capabilities supplied to a backend.
/// Source: `types.ts:130-160` `SubagentStartRequest`.
pub(all) struct SubagentStartRequest[V] {
  /// The spawning agent.
  parent : @agent.Agent[V]
  /// Content delivered as the child's user message.
  prompt : Array[@llm.ContentBlock]
  /// Optional short display label persisted with the child.
  label : String?
  /// Requested sibling name; omission selects the first free `agent-N`.
  /// Source: `types.ts` `SubagentActivationSpec.name`.
  name : String?
  /// Optional reserved identity for a local child.
  child_id : @session.SessionId?
  /// Delegation depth cap the provider enforces.
  max_depth : Int?
}

///|
/// One registered backend.
/// Source: `types.ts` `SubagentProvider`, with the async `start` arm
/// dropped (the port has only in-process providers).
pub(all) struct SubagentProvider[V] {
  /// Unique provider name in the registry.
  name : String
  /// The start-time capabilities this backend supports.
  capabilities : SubagentCapabilities
  /// Whether a child's conversation is seeded with the parent's completed
  /// turns.
  inherits_parent_context : Bool
  /// The continuable contribution: the child session's seed events.
  prepare_continuable : (SubagentStartRequest[V]) -> Result[
    Array[@session.SessionEvent],
    String,
  ]
}

///|
/// Every failure the runtime raises.
///
/// The upstream `SubagentErrorCode` union is closed (0.2.2-alpha.2
/// `d2d79aae65`); `subagent_error_codes` carries the full declarative list and
/// `code()` answers for the arms this synchronous seam can produce. The
/// manager-only arms (draining, activation capacity/closing/teardown, input
/// closure, continuation/persistence, model and preset selection, external
/// cwd, session-query control) have no producer here.
pub(all) suberror SubagentError {
  /// No provider registered under the requested name.
  NoProvider(String)
  /// A provider is already registered under the name.
  DuplicateProvider(String)
  /// The provider must implement the capability the request named.
  UnsupportedCapability(String, String)
  /// Starting the child would exceed the requested delegation depth.
  DepthExceeded(String)
  /// A depth cap is not a non-negative integer (upstream throws `TypeError`).
  InvalidMaxDepth(String)
  /// A requested agent name does not satisfy the naming rule.
  InvalidAgentName(String)
  /// A requested agent name is already used by a sibling.
  DuplicateAgentName(String)
  /// Subagent creation requires the exact live parent agent.
  Unauthorized
  /// The child creation failed.
  CreationFailed(String)
  /// The session log rejected a durable record.
  Session(String)
}

///|
/// Every code the upstream `SubagentErrorCode` declares.
/// Source: `subagent/src/error.ts:13-68` (0.2.3-alpha.2).
pub let subagent_error_codes : Array[String] = [
  "UNSUPPORTED_CAPABILITY", "DUPLICATE_PROVIDER", "NO_PROVIDER", "PROVIDER_CHANGED",
  "PRESET_UNAVAILABLE", "PRESET_SELECTION_DISABLED", "PRESET_NOT_ALLOWED", "MODEL_SELECTION_DISABLED",
  "INVALID_MODEL_SELECTION_SETTINGS", "MODEL_ROUTE_NOT_ALLOWED", "LLM_PROVIDER_NOT_FOUND",
  "MODEL_DOES_NOT_SUPPORT_IMAGES", "DEPTH_EXCEEDED", "INVALID_DEPTH", "INVALID_CWD",
  "WORKING_DIRECTORY_UNAVAILABLE", "UNAUTHORIZED", "ACTIVATION_LIMIT_REACHED", "ACTIVATION_CLOSING",
  "ACTIVATION_TEARDOWN_FAILED", "DUPLICATE_CHILD", "DRAINING", "INPUT_CLOSED", "STRUCTURED_OUTPUT_PENDING_INPUT",
  "CANCELLED", "NOT_RESUMABLE", "NOT_CONTINUABLE", "CONTINUATION_UNAVAILABLE", "PERSISTENCE_UNAVAILABLE",
  "INVALID_AGENT_NAME", "DUPLICATE_AGENT_NAME", "AGENT_NAME_NOT_FOUND", "SUBAGENT_CONTROL_QUERY_UNAVAILABLE",
  "SUBAGENT_CONTROL_PROJECTIONS_UNAVAILABLE", "SUBAGENT_CONTROL_SESSION_STORE_UNAVAILABLE",
]

///|
/// The stable code one failure routes on, or `None` for the failures upstream
/// raises as a plain `Error` or `TypeError` (child creation, the session log,
/// and an invalid depth cap).
pub fn SubagentError::code(self : SubagentError) -> String? {
  match self {
    NoProvider(_) => Some("NO_PROVIDER")
    DuplicateProvider(_) => Some("DUPLICATE_PROVIDER")
    UnsupportedCapability(_, _) => Some("UNSUPPORTED_CAPABILITY")
    DepthExceeded(_) => Some("DEPTH_EXCEEDED")
    InvalidAgentName(_) => Some("INVALID_AGENT_NAME")
    DuplicateAgentName(_) => Some("DUPLICATE_AGENT_NAME")
    Unauthorized => Some("UNAUTHORIZED")
    InvalidMaxDepth(_) | CreationFailed(_) | Session(_) => None
  }
}

///|
/// Re-express one raised value as `(message, code)` when it is a coded
/// `SubagentError`. Consumers that must surface the code through another error
/// vocabulary (the tool result's `HarnessError`) use this instead of matching
/// every arm.
pub fn subagent_error_info(error : Error) -> (String, String)? {
  match error {
    NoProvider(_) as raised => Some((raised.message(), "NO_PROVIDER"))
    DuplicateProvider(_) as raised =>
      Some((raised.message(), "DUPLICATE_PROVIDER"))
    UnsupportedCapability(_, _) as raised =>
      Some((raised.message(), "UNSUPPORTED_CAPABILITY"))
    DepthExceeded(_) as raised => Some((raised.message(), "DEPTH_EXCEEDED"))
    InvalidAgentName(_) as raised =>
      Some((raised.message(), "INVALID_AGENT_NAME"))
    DuplicateAgentName(_) as raised =>
      Some((raised.message(), "DUPLICATE_AGENT_NAME"))
    Unauthorized as raised => Some((raised.message(), "UNAUTHORIZED"))
    _ => None
  }
}

///|
/// The message of one subagent failure.
pub fn SubagentError::message(self : SubagentError) -> String {
  match self {
    NoProvider(name) => "no subagent provider registered for \"" + name + "\""
    DuplicateProvider(name) =>
      "a subagent provider named \"" + name + "\" is already registered"
    UnsupportedCapability(provider, capability) =>
      "subagent provider \"" +
      provider +
      "\" does not support the \"" +
      capability +
      "\" capability"
    DepthExceeded(reason) => reason
    InvalidMaxDepth(reason) => reason
    InvalidAgentName(reason) => reason
    DuplicateAgentName(reason) => reason
    Unauthorized => "subagent creation requires the exact live parent agent"
    CreationFailed(reason) => reason
    Session(reason) => reason
  }
}

///|
pub impl Show for SubagentError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// Whether a depth limit is a non-negative integer.
/// Source: `depth.ts` `assertSubagentMaxDepth`.
pub fn assert_subagent_max_depth(depth : Int) -> Result[Unit, String] {
  if depth < 0 {
    Err(
      "subagent maxDepth must be a non-negative integer, got " +
      depth.to_string(),
    )
  } else {
    Ok(())
  }
}

///|
/// The calling agent's current delegation depth: the header's recorded
/// floor, or zero.
/// Source: `depth.ts` `delegationDepthOf`.
pub fn delegation_depth_of(header : @session.SessionHeader) -> Int {
  match header.delegation_depth {
    Some(depth) => depth
    None => 0
  }
}

///|
/// Resolve the child's delegation depth from its parent and enforce the
/// optional cap.
/// Source: `child-agent.ts:39-63` `resolveChildDepth`. The TS
/// safe-integer guard has no subject: the port's depth is an `Int`.
fn resolve_child_depth(
  parent_depth : Int,
  max_depth : Int?,
) -> Result[Int, SubagentError] {
  let depth = parent_depth + 1
  match max_depth {
    Some(max) =>
      if depth > max {
        Err(
          DepthExceeded(
            "subagent depth " +
            depth.to_string() +
            " exceeds maxDepth " +
            max.to_string(),
          ),
        )
      } else {
        Ok(depth)
      }
    None => Ok(depth)
  }
}

///|
/// The balanced completed-turn prefix of a parent's log: every event up to
/// and including the last `turn/end`; the in-flight turn is excluded.
/// Source: `subagent-fork-in-process/src/index.ts:30-41`
/// `completedTurnPrefix`.
pub fn completed_turn_prefix(
  parent : @session.Session,
) -> Array[@session.SessionEvent] {
  let events = parent.snapshot_events()
  let mut last_end = -1
  for event in events {
    match event.data {
      TurnEnd(_) => last_end = event.seq.value
      _ => ()
    }
  }
  if last_end < 0 {
    return []
  }
  let prefix : Array[@session.SessionEvent] = []
  for event in events {
    if event.seq.value <= last_end {
      prefix.push(event)
    }
  }
  prefix
}

///|
/// The spawn provider: every start-time capability, a fresh child with no
/// parent context.
/// Source: `subagent-spawn-in-process/src/index.ts:39-50`.
pub fn[V] spawn_provider(name? : String = "spawn") -> SubagentProvider[V] {
  {
    name,
    capabilities: {
      agent_options: true,
      agent_preset: true,
      output_schema: true,
      depth_limit: true,
    },
    inherits_parent_context: false,
    prepare_continuable: fn(_request) { Ok([]) },
  }
}

///|
/// The fork provider: the child is seeded with the parent's
/// completed-turn prefix and inherits the parent's composition.
/// Source: `subagent-fork-in-process/src/index.ts:55-76`.
pub fn[V] fork_provider(name? : String = "fork") -> SubagentProvider[V] {
  {
    name,
    capabilities: {
      agent_options: true,
      agent_preset: false,
      output_schema: true,
      depth_limit: true,
    },
    inherits_parent_context: true,
    prepare_continuable: fn(request) {
      Ok(completed_turn_prefix(request.parent.session()))
    },
  }
}

///|
/// One registered lifecycle listener.
pub type SubagentLifecycleListener = (
  String,
  SubagentRunId,
  @session.SessionId,
  Bool,
) -> Unit raise Error

///|
/// The named-provider registry with lifecycle publication.
/// Source: `index.ts:194` `SubagentRuntime`.
pub struct SubagentRuntime[V] {
  priv service : @cordis.Service[V]
  priv providers : @util.KeyedValues[String, SubagentProvider[V]]
  priv sessions : @session.SessionStore
  priv agents : @agent.AgentRegistry[V]
  priv projections : @session_projection.SessionProjectionRegistry[V]
  priv lifecycle_hooks : Array[(Int, SubagentLifecycleListener)]
  priv next_hook_id : Ref[Int]
  priv run_counter : Ref[Int]
  priv warning_sink : Ref[(String) -> Unit]
  /// Sibling names held by creations that have not committed their catalog
  /// entry, keyed by the creator's Session id.
  priv name_reservations : Map[String, Map[String, Bool]]
}

///|
/// The service name.
pub let subagents_service_name : String = "subagents"

///|
/// Create one subagent runtime and register its catalog projection.
pub fn[V] SubagentRuntime::new(
  ctx : @cordis.Context[V],
  sessions~ : @session.SessionStore,
  agents~ : @agent.AgentRegistry[V],
  projections~ : @session_projection.SessionProjectionRegistry[V],
) -> Result[SubagentRuntime[V], String] {
  let _ = projections.register(subagent_catalog_projection()) catch {
    error => return Err(error.message())
  }
  Ok({
    service: @cordis.Service::new(ctx, subagents_service_name),
    providers: @util.KeyedValues::new(),
    sessions,
    agents,
    projections,
    lifecycle_hooks: [],
    next_hook_id: { val: 0, },
    run_counter: { val: 0, },
    warning_sink: { val: fn(_message) { () }, },
    name_reservations: Map([]),
  })
}

///|
/// Store this handle as this context's `subagents` service.
pub fn[V] SubagentRuntime::register_service(
  self : SubagentRuntime[V],
  wrap : (SubagentRuntime[V]) -> V,
) -> Result[() -> Unit, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Route contained failures to one sink.
pub fn[V] SubagentRuntime::set_warning_sink(
  self : SubagentRuntime[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
}

///|
/// Register one provider under its name.
/// Source: `index.ts:549-568` `registerProvider`.
pub fn[V] SubagentRuntime::register_provider(
  self : SubagentRuntime[V],
  provider : SubagentProvider[V],
) -> Result[() -> Unit, SubagentError] {
  if self.providers.has(provider.name) {
    return Err(DuplicateProvider(provider.name))
  }
  self.providers.set(provider.name, provider)
  Ok(fn() {
    let _ = self.providers.delete(provider.name)
    ()
  })
}

///|
/// Look up a provider by name.
/// Source: `index.ts:575-585`.
pub fn[V] SubagentRuntime::get_provider(
  self : SubagentRuntime[V],
  name : String,
) -> SubagentProvider[V]? {
  self.providers.get(name)
}

///|
/// List registered provider names in registration order.
pub fn[V] SubagentRuntime::list(self : SubagentRuntime[V]) -> Array[String] {
  self.providers.values().map(fn(provider) { provider.name })
}

///|
/// Register one lifecycle listener over the `subagent/start` and
/// `subagent/end` publications: the event name, the run id, the child id,
/// and whether the child owns a local agent.
pub fn[V] SubagentRuntime::on_lifecycle(
  self : SubagentRuntime[V],
  listener : SubagentLifecycleListener,
) -> () -> Bool {
  let id = self.next_hook_id.val
  self.next_hook_id.val = id + 1
  self.lifecycle_hooks.push((id, listener))
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.lifecycle_hooks {
      if found < 0 && hook.0 == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.lifecycle_hooks.remove(found)
      true
    }
  }
}

///|
/// One published lifecycle edge.
fn[V] SubagentRuntime::publish(
  self : SubagentRuntime[V],
  event : String,
  run_id : SubagentRunId,
  child_id : @session.SessionId,
  child_is_local : Bool,
) -> Unit {
  for hook in self.lifecycle_hooks.copy() {
    let outcome : Result[Unit, Error] = Ok(
      (hook.1)(event, run_id, child_id, child_is_local),
    ) catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) => ()
      Err(error) =>
        (self.warning_sink.val)(
          "subagents: lifecycle listener failed: " + error.to_string(),
        )
    }
  }
}

///|
/// The established child of one activation.
pub(all) struct SubagentActivation {
  /// The child's durable session id.
  child_id : @session.SessionId
  /// The child's admitted name, unique among its creator's children.
  name : String
  /// The accepted run identity shared by the lifecycle pair.
  run_id : SubagentRunId
}

///|
/// Start one managed child under its provider: validate capabilities and
/// depth, admit a sibling name, create the child session seeded with the
/// provider's contribution, stamp the descriptor inside the child's initial
/// turn, record the catalog entry on the parent, and publish the start edge.
/// Source: `index.ts:274-303` `startActivation` + `manager.ts:310-326`
/// `startLocal` + `child-agent.ts:39-63` `resolveChildDepth`, collapsed per
/// the header's deviations.
pub fn[V] SubagentRuntime::start_activation(
  self : SubagentRuntime[V],
  provider_name : String,
  label : String,
  request : SubagentStartRequest[V],
) -> SubagentActivation raise SubagentError {
  let provider = match self.providers.get(provider_name) {
    Some(provider) => provider
    None => raise NoProvider(provider_name)
  }
  match request.max_depth {
    Some(depth) =>
      match assert_subagent_max_depth(depth) {
        Err(reason) => raise InvalidMaxDepth(reason)
        Ok(_) => ()
      }
    None => ()
  }
  self.assert_capabilities(provider, request)
  // The exact live parent authorizes the creation.
  match self.agents.get(request.parent.id()) {
    Some(live) =>
      if live.identity() != request.parent.identity() {
        raise Unauthorized
      }
    None => raise Unauthorized
  }
  // The child's depth is the parent's floor + 1, capped by the request.
  let parent_depth = delegation_depth_of(request.parent.session().header)
  let child_depth = match resolve_child_depth(parent_depth, request.max_depth) {
    Ok(depth) => depth
    Err(error) => raise error
  }
  // Claim the sibling name before any child record exists.
  let committed = match self.list_children(request.parent.session()) {
    Ok(entries) => catalog_names(entries)
    Err(reason) => raise CreationFailed(reason)
  }
  let (name, release_name) = match
    reserve_sibling_name(
      self.name_reservations,
      request.parent.id().value,
      committed,
      request.name,
    ) {
    Ok(reserved) => reserved
    Err(error) => raise error
  }
  let outcome : Result[SubagentActivation, SubagentError] = try {
    let child_id = match request.child_id {
      Some(child_id) => child_id
      None =>
        @session.session_id(
          "subagent-" + (self.run_counter.val + 1).to_string(),
        )
    }
    self.run_counter.val = self.run_counter.val + 1
    // The provider's continuable contribution is the child's seed, and it
    // sees the reserved identity.
    let seed = match
      (provider.prepare_continuable)({
        ..request,
        name: Some(name),
        child_id: Some(child_id),
      }) {
      Ok(seed) => seed
      Err(reason) => raise CreationFailed(reason)
    }
    // Create the child session, seeded and depth-stamped.
    let child = self.sessions.create(
      id=child_id,
      options=@session.Created({
        seed: Some(seed),
        inherited_event_count: Some(
          match @session.session_log_offset(seed.length()) {
            Ok(offset) => offset
            Err(message) => raise CreationFailed(message)
          },
        ),
        meta: Some({
          cwd: request.parent.session().header.cwd,
          parent_session: Some(request.parent.id()),
          created_at: None,
          is_seeded: Some(seed.length() > 0),
          origin: Some(@session.Subagent),
          delegation_depth: Some(child_depth),
          agent_preset: None,
        }),
      }),
    ) catch {
      error => raise CreationFailed(error.to_string())
    }
    // The descriptor lands inside the child's initial turn, before its first
    // request.
    let descriptor : SubagentDescriptorData = Continuable(provider_name, {
      label,
      agent_provider: None,
      agent_model: None,
      agent_reasoning_effort: None,
      persona: None,
      tool_allow: None,
      tool_deny: None,
    })
    let records : Result[Unit, @session.SessionError] = try {
      let _ = child.append(@session.TurnStart({ turn: 1, }))
      let _ = child.append(
        @session.Extension(descriptor_event, descriptor_to_json(descriptor)),
      )
      Ok(())
    } catch {
      error => Err(error)
    }
    match records {
      Ok(_) => ()
      Err(error) => raise Session(error.message())
    }
    // The parent's catalog gains the direct-child fact under its name.
    establish_catalog_child(
      request.parent.session(),
      child.header,
      mode="continuable",
      label~,
      name~,
    ) catch {
      error => raise Session(error.message())
    }
    // Materialize the child agent with the unattached driver.
    let _agent = @agent.Agent::new(
      id=child.id(),
      session=child,
      ctx=self.service.ctx(),
    )
    let run_id = subagent_run_id("run-" + self.run_counter.val.to_string())
    let activation : SubagentActivation = { child_id, name, run_id, }
    self.publish("subagent/start", run_id, child_id, true)
    Ok(activation)
  } catch {
    error => Err(error)
  }
  let _ = release_name()
  match outcome {
    Ok(activation) => activation
    Err(error) => raise error
  }
}

///|
/// Reject the first requested capability the provider lacks.
/// Source: `index.ts:633-653` `assertCapabilities`.
fn[V] SubagentRuntime::assert_capabilities(
  self : SubagentRuntime[V],
  provider : SubagentProvider[V],
  request : SubagentStartRequest[V],
) -> Unit raise SubagentError {
  let _ = self
  // A reserved child id requires a local backend; every port provider is
  // local, so the check reduces to the depth capability a max depth needs.
  if request.max_depth != None && !provider.capabilities.depth_limit {
    raise UnsupportedCapability(provider.name, "depthLimit")
  }
  ()
}

///|
/// Read the parent's durable direct-child catalog.
/// Source: `index.ts:407-409` `listChildren`, over the projection.
pub fn[V] SubagentRuntime::list_children(
  self : SubagentRuntime[V],
  parent : @session.Session,
) -> Result[Array[SubagentCatalogEntry], String] {
  let state = self.projections.state_of(parent, catalog_projection_key) catch {
    error => return Err(error.message())
  }
  match state {
    Some(state) =>
      match state {
        Object(fields) =>
          match fields.get("entries") {
            Some(Array(items)) => {
              let entries : Array[SubagentCatalogEntry] = []
              for item in items {
                match catalog_entry_of(item) {
                  Some(entry) => entries.push(entry)
                  None => ()
                }
              }
              Ok(entries)
            }
            _ => Ok([])
          }
        _ => Ok([])
      }
    None => Ok([])
  }
}

///|
/// One reachable catalog member below a requested root.
/// Source: `list-children.ts:16-25` `SubagentDescendantListEntry`: a child row
/// carries its catalog fields, a diagnostic row reports why its own
/// descendants could not be read.
pub(all) enum SubagentDescendantRow {
  /// A readable member; the trailing fields are its catalog parent, edge
  /// distance from the requested root, and full name path (absent when any
  /// link below the root is unnamed).
  Child(SubagentCatalogEntry, @session.SessionId, Int, String?)
  /// A member whose own catalog could not be read (`unavailable`), or whose
  /// mode no runtime can traverse (`unsupported`).
  Diagnostic(@session.SessionId, @session.SessionId, Int, String?, String)
}

///|
/// The live subagent-tree root that owns one member: the outermost ancestor
/// whose header still names this member's creator lineage and whose agent is
/// live. Ordinary forks stop the chain. `rootOf` reads manager residency; the
/// port derives the same root from durable header lineage.
/// Source: `index.ts:313-315` `rootOf` + `manager.ts:520-528`.
pub fn[V] SubagentRuntime::root_of(
  self : SubagentRuntime[V],
  agent : @agent.Agent[V],
) -> @agent.Agent[V] {
  let mut current = agent
  let visited : Map[String, Bool] = Map([])
  visited[current.id().value] = true
  while true {
    let header = current.session().header
    let parent_id = match (header.origin, header.parent_session) {
      (Some(@session.Subagent), Some(parent_id)) => Some(parent_id)
      _ => None
    }
    let parent = match parent_id {
      None => None
      Some(parent_id) =>
        if visited.get(parent_id.value) == Some(true) {
          None
        } else {
          match self.agents.get(parent_id) {
            None => None
            Some(parent) => {
              visited[parent_id.value] = true
              Some(parent)
            }
          }
        }
    }
    match parent {
      None => break
      Some(parent) => current = parent
    }
  }
  current
}

///|
/// Walk one root's reachable catalogs in stable pre-order, following only
/// durable parent-owned facts.
/// Source: `list-children.ts:73-143` `listDescendants`. The port has no
/// session-query service or cancellation: a released Session (or a projection
/// read failure) marks that branch `unavailable`, while the query codes
/// `SUBAGENT_CONTROL_*`/`SESSION_QUERY_*` have no producer, and `corrupt`
/// (session-query source conflicts) has none either.
pub fn[V] SubagentRuntime::list_descendants(
  self : SubagentRuntime[V],
  root : @session.Session,
) -> Result[Array[SubagentDescendantRow], String] {
  let root_children = match self.list_children(root) {
    Ok(children) => children
    Err(reason) => return Err(reason)
  }
  let rows : Array[SubagentDescendantRow] = []
  let stack : Array[(SubagentCatalogEntry, @session.SessionId, Int, String?)] = []
  let push_children = fn(
    children : Array[SubagentCatalogEntry],
    parent_id : @session.SessionId,
    depth : Int,
    parent_path : String?,
  ) {
    let mut index = children.length() - 1
    while index >= 0 {
      stack.push((children[index], parent_id, depth, parent_path))
      index = index - 1
    }
  }
  push_children(root_children, root.id(), 1, Some(""))
  let visited : Map[String, Bool] = Map([])
  visited[root.id().value] = true
  while stack.length() > 0 {
    let position = match stack.pop() {
      Some(position) => position
      None => break
    }
    let (entry, parent_id, depth, parent_path) = position
    if visited.get(entry.id.value) == Some(true) {
      continue
    }
    visited[entry.id.value] = true
    let path = join_agent_path(parent_path, entry.name)
    // External executions own no local Session and are leaves; every other
    // mode reads its child catalog before it reports a row.
    let children : Array[SubagentCatalogEntry]? = if entry.mode == "external" {
      Some([])
    } else {
      match self.sessions.get(entry.id) {
        None => None
        Some(session) =>
          match self.list_children(session) {
            Ok(children) => Some(children)
            Err(_) => None
          }
      }
    }
    match children {
      None =>
        rows.push(Diagnostic(entry.id, parent_id, depth, path, "unavailable"))
      Some(children) => {
        if entry.mode == "unknown" {
          rows.push(Diagnostic(entry.id, parent_id, depth, path, "unsupported"))
        } else {
          rows.push(Child(entry, parent_id, depth, path))
        }
        push_children(children, entry.id, depth + 1, path)
      }
    }
  }
  Ok(rows)
}
