// Agent service (`ctx.agents`): the live-agent registry, the creation-factory
// seam, and the process-local initiator scope.
//
// Ported from deepseek-harness `packages/core/agent/src/index.ts:205-686`.
// The lifecycle core — `enter` / `announce` / the detach capability / the paired
// disposal — follows the same shape the delivered session store already uses
// (`session/session.mbt:1651-1800`), which is the port's established
// translation of Cordis's yielded-effect lifecycle.
//
// # Deviations from the TS source, all deliberate
//
// **`AsyncLocalStorage` becomes an explicit scope stack.** This is the stage's
// largest adaptation and the one the plan called out. TS carries the initiating
// agent through `initiators`/`initiatorRuns` (`index.ts:248-249`), two
// `AsyncLocalStorage` instances that make an ambient value visible along one
// asynchronous driver chain and nowhere else. MoonBit has no continuation-local
// storage, so the port keeps the *observable* contract — an initiator is visible
// from the moment a boundary opens until it closes, nested boundaries shadow
// outer ones, and an explicit clearing boundary hides the inherited value — as a
// stack on the registry itself (`initiator_stack`). What that costs: the
// ambient value reaches only code that runs *inside* the boundary call, not
// code that a detached asynchronous continuation runs later — which is exactly
// the set of continuations a synchronous port does not have. Every call site
// passes the operation in, so no signature changes: `with_initiator(agent,
// op)` reads the same as `withInitiator(agent, operation)`.
//
// **The initiator drain collapses.** TS counts active boundaries and resolves a
// `Promise.withResolvers` once they all release (`index.ts:605-617`), because a
// boundary can still be live after its caller moved on. A synchronous boundary
// has already released by the time its call returns, so `dispose_initiators`
// has nothing to wait for and says so: it closes the boundary, marks the scope
// disposed, and clears the stack. The reentrancy exclusion
// (`releaseReentrantInitiatorRuns`, `index.ts:668-674`) exists to keep a
// teardown from waiting on its own boundary; with no wait there is nothing to
// exclude, and the stack is emptied outright.
//
// **The typert registration is not ported.** TS's constructor registers an
// `agent` lookup and a scoped host context with the typert registry
// (`index.ts:257-270`); the typert registry is not a delivered package, and
// nothing in this stage resolves through it. 0.2.1-rc.2 tags both registrations
// with `resource: 'session'` (the Workspace registry's evidence that the lookup
// resolves against Session ids); that field travels with the same unported
// registration. The constructor's matching new call,
// `installTurnArchiveAdmission(ctx, sessionId => this.get(sessionId))`
// (`index.ts:282`), is not ported either — see `types.mbt` for the reason.
// `agent.spec.ts:42-66` is that registration's only test and is not ported
// here.
//
// **`getTraceable` re-tracing is not ported.** TS resolves the factory through
// the caller's context so a `Service`-backed factory's effects bind to the
// caller (`index.ts:394-397`). The ported `Service` carries no tracker
// (`cordis/service.mbt:8-13`), and the caller's context is already handed to the
// factory as an explicit `owner_ctx` capability, which is the contract the
// re-tracing exists to preserve.
//
// **`internal/status` teardown observation collapses into `ctx.effect`.** TS
// closes the initiator scope when a fiber that owns this service's lifecycle
// starts unloading (`index.ts:271-275`). The ported `Context::effect` already
// runs its disposers when the owning context unloads, so that is the single
// teardown trigger and the ancestor walk (`hasLifecycleAncestor`) has no
// second trigger to disambiguate.
//
// **`logger.warn` is a warning sink.** `ctx.logger` has no port; the
// disposal-listener diagnostics go to a sink the host installs, exactly as the
// session store's does (`session/session.mbt:1789-1800`). The JS `String(error)`
// "Error: " prefix is dropped with it.

///|
/// Everything this service rejects, as one closed enum.
/// Source: the `throw new Error(...)` sites `index.ts:206-208`, `:357`, `:459`,
/// `:464`, `:537`, `:540`, `:621`, `:664`.
pub(all) suberror AgentRegistryError {
  /// `create`/`resume` ran with no factory registered — `index.ts:206`.
  NoFactory
  /// A second factory was registered — `index.ts:357`.
  FactoryAlreadyRegistered
  /// The registered factory rejected — the TS `Reflect.apply` rejection.
  FactoryFailed(String)
  /// An `agent/created` listener rejected, naming the listener's own message
  /// because that is what the awaited creation dispatch rejects with —
  /// `index.ts:547-551`.
  CreatedListenerFailed(String)
  /// The agent's registry and session identities differ — `index.ts:459`.
  AgentIdMismatch(String, String)
  /// The id is already live — `index.ts:464`.
  AgentAlreadyRegistered(String)
  /// The agent is not the live entry for its id — `index.ts:537`.
  AgentNotLive(String)
  /// The entry was already announced — `index.ts:540`.
  AgentAlreadyAnnounced(String)
  /// A boundary opened after the scope was disposed — `index.ts:621`.
  InitiatorScopeDisposed
  /// No initiator boundary is active — `index.ts:207`.
  NoInitiatingAgent
}

///|
/// The rejection message of one registry operation.
/// Source: the message text of each `throw` site, verbatim, so a caller
/// migrating from the TS build reads the same diagnostic.
pub fn AgentRegistryError::message(self : AgentRegistryError) -> String {
  match self {
    NoFactory => "no agent factory registered (load an agent-loop plugin)"
    FactoryAlreadyRegistered => "an agent factory is already registered"
    FactoryFailed(message) => message
    CreatedListenerFailed(message) => message
    AgentIdMismatch(id, session_id) =>
      "agent id \"" + id + "\" does not match session id \"" + session_id + "\""
    AgentAlreadyRegistered(id) => "agent \"" + id + "\" is already registered"
    AgentNotLive(id) => "agent \"" + id + "\" is not live in this registry"
    AgentAlreadyAnnounced(id) => "agent \"" + id + "\" was already announced"
    InitiatorScopeDisposed => "agent initiator scope is disposed"
    NoInitiatingAgent => "no initiating agent is active"
  }
}

///|
/// The rendering of one registry rejection.
pub impl Show for AgentRegistryError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// Whether the initiator scope still accepts new boundaries.
/// Source: `index.ts:250` — the `'active' | 'closing' | 'disposed'` field.
pub(all) enum InitiatorState {
  Active
  Closing
  Disposed
} derive(Eq, Debug)

///|
/// All mutable lifecycle state for one exact registry entry.
/// Source: `index.ts:211-220` `AgentEntry`.
priv struct AgentEntry[V] {
  /// The store key this entry was entered under.
  id : @session.SessionId
  /// The live agent object.
  agent : Agent[V]
  /// Runtime creator-agent ownership; independent of durable session lineage.
  owner : Agent[V]?
  /// The stable scope carrier every dispatch for this agent routes through.
  carrier : @scope.ScopeCarrier[V]
  /// Whether `agent/created` was emitted for this entry.
  mut announced : Bool
  /// Whether a creation dispatch is currently unwinding.
  mut announcing : Bool
  /// Whether a detach was requested while a dispatch was open.
  mut detach_requested : Bool
}

///|
/// The one-shot capability `AgentRegistry::enter` returns.
///
/// TS closes over a local `entered` flag; the port needs the flag to outlive the
/// call, so it lives in this token. Source: `index.ts:476` the `detach` closure.
priv struct DetachToken[V] {
  /// Whether the capability is still armed.
  mut entered : Bool
  /// The entry this capability removes.
  entry : AgentEntry[V]
}

///|
/// Agent service (`ctx.agents`): tracks live agents and carries the initiating
/// Agent through one process-local driver chain. Agent *creation* is provided by
/// whichever plugin implements `AgentFactory`, registered via `set_factory`.
///
/// Initiator methods provide same-process causal attribution only. Ambient
/// presence is neither liveness proof nor authorization; subjects and owners
/// remain explicit, as does identity at worker, process, persistence, and wire
/// boundaries.
/// Source: `index.ts:245-684` `AgentRegistry`.
pub struct AgentRegistry[V] {
  /// The context whose registrations this handle performs.
  priv ctx : @cordis.Context[V]
  /// Live entries by agent id, in registration order.
  priv store : Map[@session.SessionId, AgentEntry[V]]
  /// The registered creation factory, if any. Source: `index.ts:228-231`
  /// `FactorySlot` — the plain holder TS uses to keep Cordis from tracing the
  /// field is not needed here, because nothing traces it.
  priv mut factory : AgentFactory[V]?
  /// The emit-mode half of the event family.
  priv events : AgentEventBus[V, AgentNotification]
  /// The serial-mode half of the event family.
  priv serials : AgentEventBus[V, AgentSerialEvent]
  /// The `agent/pre-step` waterfall.
  priv pre_step : AgentWaterfall[V, PreStepPayload, PreStepDecision]
  /// The `agent/request` waterfall.
  priv request : AgentWaterfall[V, RequestPayload, @llm.LlmCallConfig]
  /// The `agent/request-error` waterfall.
  priv request_error : AgentWaterfall[
    V,
    RequestErrorPayload,
    RequestErrorAction?,
  ]
  /// The lifecycle state of the initiator scope.
  priv mut initiator_state : InitiatorState
  /// The open initiator boundaries, outermost first; an inner `None` is an
  /// explicit clearing boundary that hides the outer value.
  priv initiator_stack : Array[Agent[V]?]
  /// The `turnBoundary` registration this registry was asked to install, or
  /// `None` until the host does. Source: `index.ts` `Service.init` registering
  /// `turnBoundaryProjectionDefinition` (`a9c006f9c3`); the port keeps the
  /// constructor non-registering and exposes the install point instead.
  priv mut turn_boundary : @session_projection.ProjectionHandle?
}

///|
/// Build the registry on a context. Unlike TS's `super(ctx, 'agents')`, the
/// constructor does not register itself: the host's value type decides how the
/// handle is carried, so `register` performs that step.
/// Source: `index.ts:255-280`.
pub fn[V] AgentRegistry::new(ctx : @cordis.Context[V]) -> AgentRegistry[V] {
  let registry : AgentRegistry[V] = {
    ctx,
    store: Map([]),
    factory: None,
    events: AgentEventBus::new(),
    serials: AgentEventBus::new(),
    pre_step: AgentWaterfall::new(),
    request: AgentWaterfall::new(),
    request_error: AgentWaterfall::new(),
    initiator_state: Active,
    initiator_stack: [],
    turn_boundary: None,
  }
  // The initiator scope's teardown, owned by the registering context — the port
  // of the `ctx.effect` composite at `index.ts:276-279` plus the
  // `internal/status` observation at `:271-275` (see the file header).
  let _ = ctx.effect(fn(scope) {
    scope.push(fn() { registry.dispose_initiators() })
  })
  registry
}

///|
/// The service name the registry registers itself under.
/// Source: `index.ts:256` — `super(ctx, 'agents')`.
pub let agent_service : String = "agents"

///|
/// Store this registry as this context's `agents` service.
/// Source: `index.ts:256` — the `super(ctx, 'agents')` registration; the host
/// supplies the wrapper that puts the handle into its value type.
///
/// Named `provide` rather than `register` because the free name belongs to the
/// TS `register(agent)` — `register_agent` below.
pub fn[V] AgentRegistry::provide(
  self : AgentRegistry[V],
  wrap : (AgentRegistry[V]) -> V,
) -> Result[@cordis.Disposable, @cordis.RegistryError] {
  @cordis.Service::new(self.ctx, agent_service).register(wrap(self))
}

///|
/// Resolve the registry this context holds under `agents`.
/// Source: `index.ts:28-30` — `ctx.agents`; `unwrap` is the host's inverse of
/// the `wrap` it registered with.
pub fn[V] AgentRegistry::from_context(
  ctx : @cordis.Context[V],
  unwrap : (V) -> AgentRegistry[V]?,
) -> AgentRegistry[V]? {
  match ctx.get(agent_service) {
    Some(value) => unwrap(value)
    None => None
  }
}

///|
/// Register the `turnBoundary` projection and retain its handle. The host calls
/// this explicitly — the port's constructors never register services — and the
/// registration rides the projection registry's own context effects, so it
/// unwinds with the host's lifecycle. Re-installing replaces the retained
/// handle; the previous registration is not disposed here, matching a
/// re-registration at the same key.
/// Source: `packages/core/agent/src/projection.ts` plus rc.3's owning registry
/// (`a9c006f9c3`, `AgentRegistry` registering the definition in `Service.init`).
pub fn[V] AgentRegistry::install_turn_boundary(
  self : AgentRegistry[V],
  projections : @session_projection.SessionProjectionRegistry[V],
) -> @session_projection.ProjectionHandle raise @session_projection.ProjectionError {
  let handle = projections.register(turn_boundary_projection_definition())
  self.turn_boundary = Some(handle)
  handle
}

///|
/// Read one session's turn-boundary cell through the installed handle, or
/// `None` when the host never installed the projection — the port's
/// `turnBoundaryOf(session)` capability absence.
pub fn[V] AgentRegistry::turn_boundary_of(
  self : AgentRegistry[V],
  session : @session.Session,
) -> Json? raise @session_projection.ProjectionError {
  match self.turn_boundary {
    Some(handle) => Some(handle.state_of(session))
    None => None
  }
}

///|
/// Route contained listener failures to a sink — the port's `ctx.logger.warn`
/// (`index.ts:516`, `:519`).
pub fn[V] AgentRegistry::set_warning_sink(
  self : AgentRegistry[V],
  sink : (String) -> Unit,
) -> Unit {
  self.events.set_warning_sink(sink)
  self.serials.set_warning_sink(sink)
}

// ---------------------------------------------------------------------------
// Event registration. TS spells these `ctx.on(...)`, `ctx.serial(...)`, and
// `ctx.waterfall(...)`; the port's family is hosted on this service, so the
// registration tables are reached through it.
// ---------------------------------------------------------------------------

///|
/// Register an emit-mode listener.
/// Source: `ctx.on('agent/…', listener)` on any of the seven emit members.
pub fn[V] AgentRegistry::on_notification(
  self : AgentRegistry[V],
  listener : (Agent[V], AgentNotification) -> Result[Unit, String],
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.events.on(listener, owner, prepend~, global~)
}

///|
/// Register a serial-mode listener on `agent/created` or
/// `agent/turn-stopping`.
/// Source: `ctx.serial('agent/…', listener)`.
pub fn[V] AgentRegistry::on_serial(
  self : AgentRegistry[V],
  listener : (Agent[V], AgentSerialEvent) -> Result[Unit, String],
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.serials.on(listener, owner, prepend~, global~)
}

///|
/// Register an `agent/pre-step` listener.
/// Source: `ctx.on('agent/pre-step', listener, opts)`.
pub fn[V] AgentRegistry::on_pre_step(
  self : AgentRegistry[V],
  listener : (Agent[V], PreStepPayload, () -> PreStepDecision) -> PreStepDecision,
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.pre_step.on(listener, owner, prepend~, global~)
}

///|
/// Register an `agent/request` listener.
/// Source: `ctx.on('agent/request', listener)`.
///
/// Deprecated in rc.3 (`runtime-types.ts:337`): the step's fixed selection may
/// not be changed here — a listener that moves provider/model/reasoning effort
/// makes the request fail. Use `agent.model().select()` before step
/// preparation. The capability is retained for existing listeners.
pub fn[V] AgentRegistry::on_request(
  self : AgentRegistry[V],
  listener : (Agent[V], RequestPayload, () -> @llm.LlmCallConfig) -> @llm.LlmCallConfig,
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.request.on(listener, owner, prepend~, global~)
}

///|
/// Register an `agent/request-error` listener.
/// Source: `ctx.on('agent/request-error', listener)`.
pub fn[V] AgentRegistry::on_request_error(
  self : AgentRegistry[V],
  listener : (Agent[V], RequestErrorPayload, () -> RequestErrorAction?) -> RequestErrorAction?,
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.request_error.on(listener, owner, prepend~, global~)
}

///|
/// The emit-mode dispatch table, for a dispatcher bound to one agent.
fn[V] AgentRegistry::notification_bus(
  self : AgentRegistry[V],
) -> AgentEventBus[V, AgentNotification] {
  self.events
}

///|
/// The serial-mode dispatch table.
fn[V] AgentRegistry::serial_bus(
  self : AgentRegistry[V],
) -> AgentEventBus[V, AgentSerialEvent] {
  self.serials
}

///|
/// The `agent/pre-step` waterfall.
fn[V] AgentRegistry::pre_step_waterfall(
  self : AgentRegistry[V],
) -> AgentWaterfall[V, PreStepPayload, PreStepDecision] {
  self.pre_step
}

///|
/// The `agent/request` waterfall.
fn[V] AgentRegistry::request_waterfall(
  self : AgentRegistry[V],
) -> AgentWaterfall[V, RequestPayload, @llm.LlmCallConfig] {
  self.request
}

///|
/// The `agent/request-error` waterfall.
fn[V] AgentRegistry::request_error_waterfall(
  self : AgentRegistry[V],
) -> AgentWaterfall[V, RequestErrorPayload, RequestErrorAction?] {
  self.request_error
}

// ---------------------------------------------------------------------------
// Factory seam.
// ---------------------------------------------------------------------------

///|
/// Register the agent-creation factory (the loop calls this on construction,
/// effect-scoped). Throws if a factory is already registered. Returns the
/// disposer; on dispose the factory slot is cleared.
/// Source: `index.ts:355-371` `setFactory`.
pub fn[V] AgentRegistry::set_factory(
  self : AgentRegistry[V],
  factory : AgentFactory[V],
) -> (() -> Unit) raise AgentRegistryError {
  if self.factory is Some(_) {
    raise FactoryAlreadyRegistered
  }
  self.factory = Some(factory)
  // The TS disposer is the Cordis effect itself, so clearing the slot is owned
  // by the registering context and unwinds on unload (`index.ts:356-364`).
  self.ctx.effect(fn(scope) { scope.push(fn() { self.factory = None }) })
}

///|
/// Create and publish a new agent through the registered factory.
/// Source: `index.ts:388-398` `create`.
pub fn[V] AgentRegistry::create(
  self : AgentRegistry[V],
  options : CreateAgentOptions[V],
) -> AgentHandle[V] raise AgentRegistryError {
  let factory = match self.factory {
    None => raise NoFactory
    Some(factory) => factory
  }
  match (factory.create_agent)(self.ctx, options) {
    Ok(handle) => handle
    Err(message) => raise FactoryFailed(message)
  }
}

///|
/// Load a persisted session and resume an agent on it through the registered
/// factory. Source: `index.ts:407-413` `resume`.
pub fn[V] AgentRegistry::resume_agent(
  self : AgentRegistry[V],
  options : ResumeAgentOptions[V],
) -> AgentHandle[V] raise AgentRegistryError {
  let factory = match self.factory {
    None => raise NoFactory
    Some(factory) => factory
  }
  match (factory.resume_agent)(self.ctx, options) {
    Ok(handle) => handle
    Err(message) => raise FactoryFailed(message)
  }
}

// ---------------------------------------------------------------------------
// Live entries.
// ---------------------------------------------------------------------------

///|
/// The scope carrier every dispatch for one agent routes through.
/// Source: `dispatch.ts:94-96` `agentCarrier` — "the carrier passed as the
/// event dispatcher `this` value". TS builds `scopeTarget(agent, agent)`, whose
/// base has no `[Context.filter]`, so the carrier is keyed and unfiltered; the
/// port states that by passing `None` for the base filter.
pub fn[V] agent_carrier(agent : Agent[V]) -> @scope.ScopeCarrier[V] {
  @scope.scope_target(None, @scope.scope_of(agent.ctx()))
}

///|
/// Register a live agent with source `startup`.
/// Source: `index.ts:434-439` `register`. The TS generator effect yields the
/// detach capability and then awaits the announcement, so a rejected creation
/// listener unwinds the entry; the port states the same order explicitly.
pub fn[V] AgentRegistry::register_agent(
  self : AgentRegistry[V],
  agent : Agent[V],
) -> (() -> Unit) raise AgentRegistryError {
  let detach = self.enter(agent, None)
  let owned = self.ctx.effect(fn(scope) { scope.push(detach) })
  match self.announce_core(agent, Startup) {
    Ok(_) => owned
    // The paired disposal for a partially delivered creation.
    Err(error) => {
      owned()
      raise error
    }
  }
}

///|
/// Insert an already-constructed agent without announcing it. This is the
/// advanced ordered-lifecycle primitive the factory uses: it first completes
/// setup while the agent is unpublished, then assigns the returned detach
/// closure into its pre-installed composite teardown before calling `announce`.
/// Ordinary callers use `register_agent`.
/// Source: `index.ts:456-491` `enter`.
pub fn[V] AgentRegistry::enter(
  self : AgentRegistry[V],
  agent : Agent[V],
  owner : Agent[V]?,
) -> (() -> Unit) raise AgentRegistryError {
  let id = agent.id()
  let session_id = agent.session().id()
  if id.value != session_id.value {
    raise AgentIdMismatch(id.value, session_id.value)
  }
  let carrier = agent_carrier(agent)
  // The authoritative collision boundary. Concurrent create/resume operations
  // may both prepare, but only one exact entry can publish.
  if self.store.contains(id) {
    raise AgentAlreadyRegistered(id.value)
  }
  let entry : AgentEntry[V] = {
    id,
    agent,
    owner,
    carrier,
    announced: false,
    announcing: false,
    detach_requested: false,
  }
  self.store[id] = entry
  let token : DetachToken[V] = { entered: true, entry, }
  fn() { self.release(token) }
}

///|
/// The detach capability's body.
/// Source: `index.ts:476-490` the `detach` closure. A creation listener may own
/// the advanced detach capability, so visibility and the paired disposal are
/// deferred until `announce`'s dispatch has settled.
fn[V] AgentRegistry::release(
  self : AgentRegistry[V],
  token : DetachToken[V],
) -> Unit {
  if !token.entered {
    return
  }
  token.entered = false
  let entry = token.entry
  if entry.announcing {
    entry.detach_requested = true
    return
  }
  self.detach_entered(entry)
}

///|
/// Remove one exact entered agent and emit its paired disposal when announced.
/// Source: `index.ts:494-507` `detachEntered`.
fn[V] AgentRegistry::detach_entered(
  self : AgentRegistry[V],
  entry : AgentEntry[V],
) -> Unit {
  entry.detach_requested = false
  // A stale capability can never delete a later same-id lifecycle. The captured
  // agent identity is the final boundary.
  match self.store.get(entry.id) {
    Some(live) => if live.agent.identity() != entry.agent.identity() { return }
    None => return
  }
  self.store.remove(entry.id)
  // An insertion rolled back before announce was never externally created, so
  // emitting disposed would invent an impossible lifecycle edge. Marking
  // happens before the created emit: if a later created listener fails, earlier
  // listeners may already have observed it and must see disposal.
  if !entry.announced {
    return
  }
  self.emit_disposed(entry)
}

///|
/// Emit the paired disposal edge through the entry's stable carrier.
/// Source: `index.ts:510-522` `emitDisposed`. TS dispatches through
/// `ctx.events.dispatch('emit', …)` with the agent's carrier as the receiver,
/// so the emit is scope-filtered regardless of which context called in.
fn[V] AgentRegistry::emit_disposed(
  self : AgentRegistry[V],
  entry : AgentEntry[V],
) -> Unit {
  let id = entry.id.value
  self.events.notify("agent/disposed", entry.carrier, entry.agent, Disposed, warning=fn(
    _name,
    message,
  ) {
    "agent \"" + id + "\": agent/disposed listener failed: " + message
  })
}

///|
/// The live entry for one exact agent, or the rejection TS throws.
/// Source: `index.ts:535-538`.
fn[V] AgentRegistry::live_entry_for(
  self : AgentRegistry[V],
  agent : Agent[V],
) -> Result[AgentEntry[V], AgentRegistryError] {
  match self.store.get(agent.id()) {
    Some(entry) =>
      if entry.agent.identity() == agent.identity() {
        Ok(entry)
      } else {
        Err(AgentNotLive(agent.id().value))
      }
    None => Err(AgentNotLive(agent.id().value))
  }
}

///|
/// Announce an agent previously inserted with `enter`, reporting the rejection
/// rather than raising it — the shape `register_agent` needs to unwind the
/// entry it holds without a catch-all that would erase the error type.
/// Source: `index.ts:534-556` `announce`.
fn[V] AgentRegistry::announce_core(
  self : AgentRegistry[V],
  agent : Agent[V],
  source : SessionStartSource,
) -> Result[Unit, AgentRegistryError] {
  let entry = match self.live_entry_for(agent) {
    Ok(entry) => entry
    Err(error) => return Err(error)
  }
  if entry.announced || entry.announcing {
    return Err(AgentAlreadyAnnounced(entry.id.value))
  }
  // Mark before dispatch so a listener cannot recursively create a second
  // lifecycle edge; detach still pairs a partially delivered first edge.
  entry.announcing = true
  entry.announced = true
  let result = self.serials.await_serial(
    entry.carrier,
    entry.agent,
    Created(source),
  )
  entry.announcing = false
  if entry.detach_requested {
    self.detach_entered(entry)
  }
  match result {
    Ok(_) => Ok(())
    Err(message) => Err(CreatedListenerFailed(message))
  }
}

///|
/// Announce an agent previously inserted with `enter`. TS awaits a serial
/// dispatch, so each listener settles before the next; the port's synchronous
/// serial dispatch is that same loop, and a listener that rejects stops the
/// chain and fails the announcement.
/// Source: `index.ts:534-556`.
pub fn[V] AgentRegistry::announce(
  self : AgentRegistry[V],
  agent : Agent[V],
  source : SessionStartSource,
) -> Unit raise AgentRegistryError {
  match self.announce_core(agent, source) {
    Ok(_) => ()
    Err(error) => raise error
  }
}

///|
/// Look up a live agent.
/// Source: `index.ts:563-565` `get`.
pub fn[V] AgentRegistry::get(
  self : AgentRegistry[V],
  id : @session.SessionId,
) -> Agent[V]? {
  match self.store.get(id) {
    Some(entry) => Some(entry.agent)
    None => None
  }
}

///|
/// Whether a live agent was created through one exact parent agent's scoped
/// context. Runtime ownership is independent of durable session lineage.
/// Source: `index.ts:575-577` `isOwnedBy`.
pub fn[V] AgentRegistry::is_owned_by(
  self : AgentRegistry[V],
  id : @session.SessionId,
  owner : Agent[V],
) -> Bool {
  match self.store.get(id) {
    Some(entry) =>
      match entry.owner {
        Some(current) => current.identity() == owner.identity()
        None => false
      }
    None => false
  }
}

///|
/// All live agents, in registration order.
/// Source: `index.ts:583-585` `list`.
pub fn[V] AgentRegistry::list(self : AgentRegistry[V]) -> Array[Agent[V]] {
  let agents : Array[Agent[V]] = []
  for _, entry in self.store {
    agents.push(entry.agent)
  }
  agents
}

///|
/// All live top-level agents in registration order. A top-level agent was
/// created without an owning agent context; durable session lineage does not
/// affect this runtime relation, so a resumed fork may still be a root.
/// Source: `index.ts:593-597` `roots`.
pub fn[V] AgentRegistry::roots(self : AgentRegistry[V]) -> Array[Agent[V]] {
  let agents : Array[Agent[V]] = []
  for _, entry in self.store {
    if entry.owner is None {
      agents.push(entry.agent)
    }
  }
  agents
}

// ---------------------------------------------------------------------------
// Initiator scope.
// ---------------------------------------------------------------------------

///|
/// Read the Agent that initiated the inherited driver chain. Use this optional
/// form for logging, tracing, metrics, or host attribution that also supports
/// agentless calls. When a parent creates a child, setup reports the causal
/// parent while the setup callback's Agent parameter identifies the child.
/// Source: `index.ts:292-295` `currentInitiator`.
pub fn[V] AgentRegistry::current_initiator(
  self : AgentRegistry[V],
) -> Agent[V]? raise AgentRegistryError {
  self.assert_initiators_readable()
  if self.initiator_stack.is_empty() {
    return None
  }
  self.initiator_stack[self.initiator_stack.length() - 1]
}

///|
/// Read the initiating Agent and fail when no initiator boundary is active.
/// Use this for private helpers contractually below a driver, or for a
/// deployment-owned outbound request whose contract forbids agentless calls.
/// Source: `index.ts:305-309` `requireInitiator`.
pub fn[V] AgentRegistry::require_initiator(
  self : AgentRegistry[V],
) -> Agent[V] raise AgentRegistryError {
  match self.current_initiator() {
    Some(agent) => agent
    None => raise NoInitiatingAgent
  }
}

///|
/// Run an operation with one exact Agent as its process-local initiator.
/// Source: `index.ts:324-326` `withInitiator`.
pub fn[V, T] AgentRegistry::with_initiator(
  self : AgentRegistry[V],
  agent : Agent[V],
  operation : () -> T raise,
) -> T raise {
  self.run_with_initiator(Some(agent), operation)
}

///|
/// Run an operation inside a boundary that hides any inherited initiating
/// Agent. Source: `index.ts:339-341` `withoutInitiator`.
pub fn[V, T] AgentRegistry::without_initiator(
  self : AgentRegistry[V],
  operation : () -> T raise,
) -> T raise {
  self.run_with_initiator(None, operation)
}

///|
/// Establish one tracked initiator or clearing boundary.
/// Source: `index.ts:620-650` `runWithInitiator`, whose two `AsyncLocalStorage`
/// runs and per-boundary run records collapse into the stack push below (see
/// the file header).
fn[V, T] AgentRegistry::run_with_initiator(
  self : AgentRegistry[V],
  agent : Agent[V]?,
  operation : () -> T raise,
) -> T raise {
  if self.initiator_state != Active {
    raise InitiatorScopeDisposed
  }
  self.initiator_stack.push(agent)
  // The boundary closes however the operation leaves, which is what the TS
  // release on both the fulfilled and rejected paths (`index.ts:634-648`)
  // guarantees.
  let outcome : Result[T, Error] = Ok(operation()) catch { error => Err(error) }
  let _ = self.initiator_stack.pop()
  match outcome {
    Ok(value) => value
    Err(error) => raise error
  }
}

///|
/// Reject new initiator boundaries while inherited continuations drain.
/// Source: `index.ts:600-602` `closeInitiators`.
fn[V] AgentRegistry::close_initiators(self : AgentRegistry[V]) -> Unit {
  if self.initiator_state == Active {
    self.initiator_state = Closing
  }
}

///|
/// Close the scope, then invalidate retained references. TS waits for the
/// returned-Promise boundaries to release before invalidating
/// (`index.ts:605-617`); a synchronous boundary has already released by the
/// time its call returns, so the wait has nothing to observe and the stack is
/// cleared outright (see the file header).
fn[V] AgentRegistry::dispose_initiators(self : AgentRegistry[V]) -> Unit {
  if self.initiator_state == Disposed {
    return
  }
  self.close_initiators()
  self.initiator_stack.clear()
  self.initiator_state = Disposed
}

///|
/// Whether the initiator scope still answers reads.
/// Source: `index.ts:663-665` `assertInitiatorsReadable`.
fn[V] AgentRegistry::assert_initiators_readable(
  self : AgentRegistry[V],
) -> Unit raise AgentRegistryError {
  if self.initiator_state == Disposed {
    raise InitiatorScopeDisposed
  }
}
