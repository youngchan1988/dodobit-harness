// The subagent capability seam: a named-provider registry plus a
// capability-validating start API.
//
// Ported from deepseek-harness `packages/subagent/subagent/src/index.ts`
// (657 lines): the provider registry and its events at `:194-306` and
// `:549-585`, the capability checks at `:633-653`, the depth vocabulary
// from `src/depth.ts`, the in-process providers from
// `subagent-spawn-in-process` (59 lines) and `subagent-fork-in-process`
// (83 lines), and the child-session creation the TS manager owned
// (`src/manager.ts`).
//
// # Deviations from the TS source, all deliberate
//
// **The activation manager collapses into child creation.** TS's
// `SubagentManager` owned execution, residency, parked queues, interrupts,
// and drains (`src/manager.ts`, `src/activation.ts`); a synchronous port
// has no execution to own. `start_activation` validates capabilities and
// depth, asks the provider for its continuable contribution (the seed),
// creates the child session and agent, appends the descriptor inside the
// child's initial turn and the catalog entry on the parent, and publishes
// the lifecycle pair. The child's EXECUTION and result delivery are the
// host's, through the driver the child agent carries.
//
// **`SubagentResult` is not ported.** The awaited result promise, stop
// reasons, and final-output selection belong to the execution the host
// drives; the lifecycle end event carries the stop reason as data.
//
// **The remote/continuation surface is not ported.** `sendMessage`,
// `prompt`, `interrupt`, `drainDescendants`, `waitForChildren`, and the
// Typert remote faces are the async manager's.
//
// **Depth is header-derived.** `delegation_depth` on the session header
// is the monotone floor the TS doc names; the child stamps parent + 1.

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
pub(all) suberror SubagentError {
  /// No provider registered under the requested name.
  NoProvider(String)
  /// A provider is already registered under the name.
  DuplicateProvider(String)
  /// The provider must implement the capability the request named.
  UnsupportedCapability(String, String)
  /// The depth limit is invalid or exceeded.
  DepthExceeded(String)
  /// Subagent creation requires the exact live parent agent.
  Unauthorized
  /// The child creation failed.
  CreationFailed(String)
  /// The session log rejected a durable record.
  Session(String)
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
  /// The accepted run identity shared by the lifecycle pair.
  run_id : SubagentRunId
}

///|
/// Start one managed child under its provider: validate capabilities and
/// depth, create the child session seeded with the provider's
/// contribution, stamp the descriptor inside the child's initial turn,
/// record the catalog entry on the parent, and publish the start edge.
/// Source: `index.ts:257-286` `startActivation` + the manager's local
/// creation, collapsed per the header's deviations.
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
        Err(reason) => raise DepthExceeded(reason)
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
  // The provider's continuable contribution is the child's seed.
  let seed = match (provider.prepare_continuable)(request) {
    Ok(seed) => seed
    Err(reason) => raise CreationFailed(reason)
  }
  let child_id = match request.child_id {
    Some(child_id) => child_id
    None =>
      @session.session_id("subagent-" + (self.run_counter.val + 1).to_string())
  }
  self.run_counter.val = self.run_counter.val + 1
  let parent_depth = delegation_depth_of(request.parent.session().header)
  match assert_subagent_max_depth(parent_depth + 1) {
    Err(reason) => raise DepthExceeded(reason)
    Ok(_) => ()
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
        delegation_depth: Some(parent_depth + 1),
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
  let outcome : Result[Unit, @session.SessionError] = try {
    let _ = child.append(@session.TurnStart({ turn: 1, }))
    let _ = child.append(
      @session.Extension(descriptor_event, descriptor_to_json(descriptor)),
    )
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => ()
    Err(error) => raise Session(error.message())
  }
  // The parent's catalog gains the direct-child fact.
  establish_catalog_child(
    request.parent.session(),
    child.header,
    mode="continuable",
    label~,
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
  let activation : SubagentActivation = { child_id, run_id, }
  self.publish("subagent/start", run_id, child_id, true)
  activation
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
