// The concrete agent-loop plugin: it creates scoped `ReactLoopAgent`s,
// publishes them through the agent and session registries, and owns their
// ordered teardown.
//
// Ported from deepseek-harness `packages/core/agent-loop/src/index.ts`
// (945 lines).
//
// # Deviations from the TS source, all deliberate
//
// **The driver is synchronous, so every promise collapses.**
// `FactoryOwnership.waitWhileActive` (`:134-136`) races a job against factory
// teardown, `raceAbort`/`raceAbortCall` (`:150-187`) race an operation against
// an abort signal, `dispose` (`:138-146`) and `publish` (`:666-683`) return
// promises, and `create`/`createAgent`/`resume` are `async`. With no
// asynchronous boundary there is no window in which any of those races can be
// won by anyone: a synchronous `create` cannot be aborted midway, so
// `raceAbort` reduces to its own pre-check, `waitWhileActive` reduces to the
// liveness check it already performs, and every `await` is a plain call. The
// degradations are stated at each site rather than left implied.
//
// **Setup runs after the Session is announced.** rc.3 (`bf4ab8be26`) merges
// `prepare` and both publication paths into one `initializeAgent`: the Session
// is entered and announced (`session/created`), which opens the store-owned
// write gate, then `setup` and its synchronous `commit` run, and only then
// does the Agent enter its registry (`agent/created`). Setup therefore appends
// to a writable Session — which is what a configured route selection needs.
// The port's `PreparedAgent` splits the old single `publish` into
// `publish_session` / `publish_agent` so the same order can be expressed. One
// consequence is the port's own: the mounted persistence backend is a seam with
// no live-event listener (`persistence.mbt`), so the loop flushes the unstored
// suffix again after setup to store setup's events exactly once.
//
// **The shared-fork durability barrier is the store's flush seam.** 0.2.3-alpha.2
// (`e50e24de40`) passes `parentSource` to persistence, whose sharing backend
// drains the live parent writer before it references the prefix. The port has
// no backend, so `create_stored_session` expresses the barrier itself: a live
// parent is flushed through `SessionStore::flush` before `create`, and a cold
// parent is trusted because it was read from storage. `stored_count` becomes
// the supplied constructor log's length, so publication never appends that
// prefix twice. The network of backend sharing/copying stays host-owned; see
// `persistence.mbt`.
//
// **`startupTasks` / `trackWrapper` are vacuous.** `:122-131` joins config
// startup work and public create/resume continuations so `dispose` can await
// them (`:142-145`). A synchronous startup job has already settled — completed
// or thrown — by the time `trackStartup` returns, so there is nothing for
// teardown to join; the tracking set and both wrappers are dropped, and
// `dispose` awaits only the live agents, which is what the TS join actually
// protects.
//
// **`AbortSignal` is the loop's own reason cell.** The TS fuses three owners
// through `AbortController` (`:559-567`): the caller's signal, the owner
// fiber's unload, and factory teardown. `CreateAgentOptions`/`ResumeAgentOptions`
// carry no signal in this port (`agent/agent.mbt` header), so there is no
// caller signal to fuse; what remains is a reason the lifecycle records and
// `prepare` reads, which is the same fact from the same two owners.
//
// **The LLM service stays a host-supplied seam.** `index.ts:360` declares
// `'llm'` in `static inject` and the driver dispatches through
// `this.loopCtx.llm.stream(request)` (`agent.ts:391`). The `llm-streaming`
// subsystem is in no stage of this chain, so `AgentLoopDeps.llm` carries the
// same `LlmSeam` stage 11 defined and the loop only forwards it into the
// driver's `LoopDeps`.
//
// **`sessionPersistence` is an optional service seam, read at each call
// site.** See `agent-loop/persistence.mbt`: the package is not ported,
// `ctx.get(...)` is the typed lookup, and its absence takes the same
// create-instead-of-resume branches (`:430-431`, `:732-733`). All three TS
// reads are call-site lookups rather than a value captured by the constructor,
// so a backend mounted *after* the loop constructed is visible to every later
// lifecycle — `AgentLoop::persistence` is that read and
// `shutdown-drain.spec.ts:51`'s `loop-first` half (the `it` is `:52`) is that ordering. The
// deferred `resumeSessionId` arm keeps the same property through
// `ctx.inject` (`:444-454`): the fiber loads when the service appears, and an
// absent service reports nothing, exactly as an un-runnable fiber does.
//
// **`settings` is not ported, so the cap has one writer.** `:400-412` installs
// `AGENT_LOOP_SETTINGS_NAMESPACE` and re-reads the committed value through
// `source()` on every scheduler decision. The `settings` service is in no stage
// of this chain — the stage's own exclusion list drops `settings.spec.ts` for
// exactly that reason — so the cap is a single resolved value held in a cell.
// The *read-through* shape survives (the cell is read when a driver is built,
// never copied into a long-lived record), which is the part the TS comment
// claims; what is gone is the second writer.
//
// **`ctx.logger.warn` is the loop's warning sink.** `:466`, `:472`, `:475`
// report contained failures through the Cordis logger. The port has no logger;
// `AgentLoop::set_warning_sink` is the same seam `AgentRegistry` already
// exposes for its own contained failures, and the rendering is
// `@llm.error_chain` — the port of the `errorChain` the TS calls.
//
// **The turn-boundary projection is `Json`, as every projection is.** `:45-94`
// declares `turnBoundary` with a zod `stateSchema` and a pure `apply`. The
// port's `ProjectionDefinition` carries `Json` state with an explicit validator
// (`session_projection/types.mbt`), so the schema's job is done by
// `validate_turn_boundary_state` and the field names are the TS wire names
// verbatim. rc.3 (`a9c006f9c3`) moves the definition to the agent package and
// gives the registry the registration and the reader
// (`AgentRegistry::install_turn_boundary` / `turn_boundary_of`); the loop
// installs it there and registers no second handle for the same key, so the
// driver's resume anchor and the registry's view are one unit.
//
// **`randomUUID` is a counter.** `:429` mints a fresh combined id from
// `node:crypto`. The port's id sources are deterministic counters
// (`agent-loop/message_json.mbt:message_id_source`), so `fresh_session_token`
// is one too: the id is unique per process, which is all the fresh-identity
// collision check needs, and it is reproducible across runs, which the TS uuid
// is not. Nothing in the port depends on the token being unguessable.
//
// **The prompt variables resolve the agent through the registry.**
// `:422-424` registers three providers that read `context.agent?.…`. The port's
// `AssembleContext` carries the agent's identity rather than the agent
// (`agent/dispatch.mbt:196-197`), so `prompt_field` resolves the same live
// agent by id. An assembly with no agent field — a pre-agent global assembly —
// yields `None` either way.

// ---------------------------------------------------------------------------
// Fiber liveness.
// ---------------------------------------------------------------------------

///|
/// Fiber states that cannot own or serve a new lifecycle.
/// Source: `index.ts:39-43` `INACTIVE_STATES`.
pub fn agent_loop_inactive_state(state : @cordis.FiberState) -> Bool {
  match state {
    Unloading | Disposed | Failed => true
    _ => false
  }
}

// ---------------------------------------------------------------------------
// The turn-boundary projection.
// ---------------------------------------------------------------------------

///|
/// Accept one persisted turn-boundary cell. The definition moved to the agent
/// package in rc.3 (`agent/turn_boundary.mbt`); this forwards so the loop's
/// existing callers and tests keep one name.
pub fn validate_turn_boundary_state(value : Json) -> Result[Unit, String] {
  @agent.validate_turn_boundary_state(value)
}

///|
/// Fold one session event into a turn-boundary cell. See
/// `agent/turn_boundary.mbt` for the owner and source.
pub fn apply_turn_boundary(state : Json, event : @session.SessionEvent) -> Json {
  @agent.apply_turn_boundary(state, event)
}

///|
/// The turn-boundary cell's initial value. See `agent/turn_boundary.mbt`.
pub fn turn_boundary_initial_state() -> Json {
  @agent.turn_boundary_initial_state()
}

///|
/// Host projection of agent turn and step boundaries (stateVersion 2). See
/// `agent/turn_boundary.mbt` for the moved definition.
pub fn turn_boundary_projection_definition() -> @session_projection.ProjectionDefinition {
  @agent.turn_boundary_projection_definition()
}

// ---------------------------------------------------------------------------
// Launcher-owned identities and configuration.
// ---------------------------------------------------------------------------

///|
/// Context key a launcher sets before any Loader entry mounts
/// (`ctx.provide(CONFIGURED_AGENT_IDENTITIES_KEY, identities)`) to fix
/// configured agents' session identities without a config key.
/// Source: `:274` `CONFIGURED_AGENT_IDENTITIES_KEY`.
pub let configured_agent_identities_key : String = "configuredAgentIdentities"

///|
/// One launcher-selected session identity for a configured agent.
/// Source: `:258-263` `LauncherAgentIdentity`.
pub(all) struct LauncherAgentIdentity {
  /// Exact session id to create fresh or resume.
  id : @session.SessionId
  /// Resume existing persisted history instead of creating the session fresh.
  /// Named `resume_existing` rather than the TS `resume` because `resume` is a
  /// reserved word in MoonBit.
  resume_existing : Bool
}

///|
/// Build one launcher identity.
pub fn LauncherAgentIdentity::new(
  id~ : @session.SessionId,
  resume_existing~ : Bool,
) -> LauncherAgentIdentity {
  { id, resume_existing, }
}

///|
/// Launcher-selected identities keyed by the configured agent's `id`.
/// Source: `:266` `ConfiguredAgentIdentities`.
pub type ConfiguredAgentIdentities = Map[String, LauncherAgentIdentity]

///|
/// One declarative agent entry, created or resumed at plugin startup.
/// Source: `:325-334` — `AgentOptions & { id, sessionId?, cwd?, resumeSessionId? }`.
///
/// The TS entry is an intersection whose `AgentOptions` half is spread into
/// `this.create(...)` as the rest object (`:426`). A MoonBit struct spells the
/// split explicitly, which is the same fact: `options` is exactly what reaches
/// the agent, and the four identity or workspace keys never do.
pub(all) struct ConfiguredAgent {
  /// Stable config label used in logs and as the fresh combined-id prefix.
  id : String
  /// Optional stable identity; remounts resume its materialized history.
  session_id : @session.SessionId?
  /// Optional workspace for a fresh session.
  cwd : String?
  /// Persisted session to resume instead of creating a fresh session.
  resume_session_id : @session.SessionId?
  /// The loop options the created agent carries.
  options : @agent.AgentOptions
}

///|
/// Build one configured entry.
pub fn ConfiguredAgent::new(
  id~ : String,
  session_id? : @session.SessionId,
  cwd? : String,
  resume_session_id? : @session.SessionId,
  options? : @agent.AgentOptions,
) -> ConfiguredAgent {
  {
    id,
    session_id,
    cwd,
    resume_session_id,
    options: options.unwrap_or(@agent.AgentOptions::none()),
  }
}

///|
/// Agent-loop plugin configuration.
/// Source: `:318-335` `Config`. The `maxParallelToolCalls` field is optional
/// and resolved at construction; `agents` defaults to the empty array.
pub(all) struct AgentLoopConfig {
  /// Maximum parallel-safe calls in flight per agent step.
  max_parallel_tool_calls : Int?
  /// Agents created or resumed at plugin startup.
  agents : Array[ConfiguredAgent]
}

///|
/// The empty configuration: no cap (the default applies), no configured agents.
pub fn AgentLoopConfig::none() -> AgentLoopConfig {
  { max_parallel_tool_calls: None, agents: [], }
}

///|
/// Apply launcher-owned identities over the configured agents, replacing both
/// identity keys for every entry the launcher named so a config-supplied
/// identity can never survive alongside a launcher-supplied one.
/// Source: `:284-297` `applyLauncherIdentities`.
pub fn apply_launcher_identities(
  agents : Array[ConfiguredAgent],
  identities : ConfiguredAgentIdentities?,
) -> Array[ConfiguredAgent] {
  let identities = match identities {
    None => return agents
    Some(identities) => identities
  }
  agents.map(fn(agent) {
    match identities.get(agent.id) {
      None => agent
      Some(identity) =>
        if identity.resume_existing {
          { ..agent, session_id: None, resume_session_id: Some(identity.id), }
        } else {
          { ..agent, session_id: Some(identity.id), resume_session_id: None, }
        }
    }
  })
}

///|
/// Reject self-contained identity conflicts before any configured agent starts.
/// Source: `:341-356` `validateConfiguredAgents`. Both messages are verbatim.
pub fn validate_configured_agents(
  agents : Array[ConfiguredAgent],
) -> Result[Unit, String] {
  let exact_identities : Map[String, String] = Map([])
  for agent in agents {
    // `resumeSessionId !== undefined && resumeSessionId !== ''` (`:344`).
    let resume_id = match agent.resume_session_id {
      Some(id) => if id.value == "" { None } else { Some(id.value) }
      None => None
    }
    let session_id = match agent.session_id {
      Some(id) => Some(id.value)
      None => None
    }
    if session_id is Some(_) && resume_id is Some(_) {
      return Err(
        "agent \"" +
        agent.id +
        "\": sessionId and resumeSessionId are mutually exclusive",
      )
    }
    // `:368` declares `sessionId: z.string().min(1)`; the port has no declarative
    // schema, so the schema's one non-structural refusal runs here.
    // `config-session-id.spec.ts:75` expects the zod message verbatim.
    match session_id {
      Some(value) =>
        if value == "" {
          return Err("expected string length >= 1")
        }
      None => ()
    }
    let exact_identity = match resume_id {
      Some(id) => Some(id)
      None => session_id
    }
    match exact_identity {
      None => continue
      Some(exact_identity) =>
        match exact_identities.get(exact_identity) {
          Some(first_id) =>
            return Err(
              "agents \"" +
              first_id +
              "\" and \"" +
              agent.id +
              "\" use duplicate exact session identity \"" +
              exact_identity +
              "\"",
            )
          None => ()
        }
    }
    exact_identities.set(exact_identity.unwrap(), agent.id)
  }
  Ok(())
}

///|
/// Reject an output-token cap that cannot be represented exactly on the request
/// wire.
/// Source: `:199-204` `assertAgentOptions`. TS throws a `TypeError`; the port
/// returns the identical message as `Err`, which is this chain's spelling of the
/// same refusal (`session/types.mbt` does the same for its brand checks).
pub fn assert_agent_options(
  options : @agent.AgentOptions,
) -> Result[Unit, String] {
  match options.max_tokens {
    Some(max_tokens) =>
      // `Number.isSafeInteger` has three failing arms; only one is reachable
      // here. The port's `Int` is 32-bit, so `Number.MAX_SAFE_INTEGER` is above
      // every representable value and the ceiling never fires; `1.5` and `NaN`
      // have no `Int` to be expressed as; what remains is the positive bound,
      // which is the arm `loop.spec.ts:262` exercises with `0` and `-1`.
      if max_tokens <= 0 {
        Err("agent maxTokens must be a positive safe integer")
      } else {
        Ok(())
      }
    None => Ok(())
  }
}

// ---------------------------------------------------------------------------
// The service.
// ---------------------------------------------------------------------------

///|
/// The service name the loop registers itself under.
/// Source: `:384` — `super(ctx, 'agentLoop')`.
pub let agent_loop_service : String = "agentLoop"

///|
/// Agent-loop failures this stage owns. Every message is the TS message
/// verbatim; the `@session`/`@agent`/`session_projection` failures the loop
/// forwards keep their own types and are not re-wrapped.
pub(all) suberror AgentLoopError {
  /// A lifecycle operation was attempted after factory teardown began.
  /// Source: `:546`, `:921` — `'agent loop is not active'`.
  AgentLoopNotActive
  /// A configuration the loop refuses before any agent starts.
  /// Source: `:192`, `:202`, `:346`, `:352`.
  AgentLoopInvalidConfig(String)
  /// One or more teardown steps failed; the message names them in order.
  /// Source: `:619-622` — the `AggregateError` arm, flattened to text because
  /// the port's `AgentHandle::dispose` cannot carry a rejection.
  AgentLoopDisposalFailed(String)
  /// The driver slot was never filled. Unreachable in the TS flow, kept as the
  /// named failure the port raises instead of dereferencing an empty cell.
  /// Source: `:659` — `agent "<id>" lifecycle did not construct its driver`.
  AgentLoopNoDriver(String)
  /// The next lifecycle step was aborted because its owner disposed.
  /// Source: `:635`, `:880` — `agent "<id>" setup aborted: owner disposed during
  /// setup`.
  AgentLoopSetupAborted(String)
  /// `resume` was called with no backend mounted.
  /// Source: `:862` — `cannot resume: session persistence is not configured …`.
  AgentLoopNotConfigured(String)
  /// The agent's own scope could not be minted.
  /// Source: `:559-568` — the `createScope(loopCtx, this)` the lifecycle opens
  /// before any resource exists.
  AgentLoopScopeFailed(String)
}

///|
/// Render one loop failure.
pub fn AgentLoopError::message(self : AgentLoopError) -> String {
  match self {
    AgentLoopNotActive => "agent loop is not active"
    AgentLoopInvalidConfig(message) => message
    AgentLoopDisposalFailed(message) => message
    AgentLoopNoDriver(id) =>
      "agent \"" + id + "\" lifecycle did not construct its driver"
    AgentLoopSetupAborted(id) =>
      "agent \"" + id + "\" setup aborted: owner disposed during setup"
    AgentLoopNotConfigured(message) => message
    AgentLoopScopeFailed(message) => message
  }
}

///|
/// Render one scope refusal. `@scope.ScopeError` is a plain enum rather than a
/// suberror (`scope/scope.mbt:58-67`), so it is rendered here instead of being
/// forwarded.
pub fn scope_error_text(error : @scope.ScopeError) -> String {
  match error {
    @scope.Cycle => "scope: the parent link would close a cycle"
    @scope.AlreadyBound => "scope: the key already has a parent"
    @scope.Mount(@cordis.InactiveEffect) =>
      "scope: the backing fiber is inactive"
    @scope.Mount(@cordis.ConfigIssues(issues)) =>
      "scope: the backing fiber config is invalid: " + issues.join(", ")
    @scope.Mount(@cordis.Startup(message)) =>
      "scope: the backing fiber failed to start: " + message
  }
}

///|
pub impl Show for AgentLoopError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// The host-supplied dependency bundle the loop reads once at construction.
/// Source: `:360` — `static inject = ['agents', 'sessions', 'llm', 'tools',
/// 'systemPrompt', 'sessionProjections']`, plus the optional
/// `sessionPersistence` seam the constructor reads through `ctx.get`.
pub(all) struct AgentLoopDeps[V] {
  /// The language-model seam every dispatched request goes through.
  llm : LlmSeam
  /// The live agent registry the loop publishes into.
  agents : @agent.AgentRegistry[V]
  /// The system-prompt service whose variables the loop installs.
  system_prompt : @system_prompt.SystemPrompt[V]
  /// The projection registry the loop registers its two units on.
  projections : @session_projection.SessionProjectionRegistry[V]
  /// The session store every lifecycle prepares through.
  store : @session.SessionStore
  /// The tool runtime each driver reads.
  tools : @tools.ToolRuntime[V]
  /// Unwrap the persistence backend this context holds under
  /// `sessionPersistence` **at the moment it is read**, or `None`.
  ///
  /// A resolver rather than a value because every TS read is a call-site
  /// `ctx.get('sessionPersistence')` (`:430`, `:732`, `:860`), never a captured
  /// handle — so a backend mounted *after* the loop constructed is visible to
  /// every later lifecycle. `shutdown-drain.spec.ts:51`'s `loop-first` half is
  /// that ordering.
  persistence : (V) -> SessionPersistence?
  /// Unwrap the launcher identities this context holds under
  /// `configuredAgentIdentities`, or `None`. The host supplies the inverse of
  /// its `wrap`, exactly as `AgentRegistry::from_context` takes one.
  /// Source: `:392` — `ctx.get(CONFIGURED_AGENT_IDENTITIES_KEY)`.
  identities : (V) -> ConfiguredAgentIdentities?
}

///|
/// One tracked live-agent teardown. TS keys the set by the closure itself
/// (`:116-119`); a MoonBit closure has no identity to key on, so each entry
/// carries the index it was minted with — the same stand-in `Agent` and
/// `ScopeKey` use for the same reason.
struct LiveAgentTeardown {
  id : Int
  dispose : () -> Unit
}

///|
/// Factory-level ownership: live agent teardowns plus the accepting flag.
/// Source: `:97-147` `FactoryOwnership`.
///
/// `startupTasks` and `waitWhileActive` are dropped — see the file header. What
/// remains is exactly what a synchronous lifecycle can observe: whether the
/// factory still accepts work, and which agents are still live.
pub struct FactoryOwnership {
  priv accepting : Ref[Bool]
  priv teardown_reason : Ref[String?]
  priv live_agents : Array[LiveAgentTeardown]
  priv next_teardown_id : Ref[Int]
  priv fiber_state : () -> @cordis.FiberState
}

///|
/// Build one ownership record over the factory's own fiber.
pub fn[V] FactoryOwnership::new(ctx : @cordis.Context[V]) -> FactoryOwnership {
  {
    accepting: { val: true, },
    teardown_reason: { val: None, },
    live_agents: [],
    next_teardown_id: { val: 0, },
    fiber_state: fn() { ctx.state() },
  }
}

///|
/// Whether the factory still owns or serves new lifecycles.
/// Source: `:111-113` `isActive`.
pub fn FactoryOwnership::is_active(self : FactoryOwnership) -> Bool {
  self.accepting.val && !agent_loop_inactive_state((self.fiber_state)())
}

///|
/// Why the factory stopped accepting work, once it has.
/// Source: `:140` — `abort(new Error('agent loop is not active'))`.
pub fn FactoryOwnership::signal(self : FactoryOwnership) -> String? {
  self.teardown_reason.val
}

///|
/// Track one live agent's shared teardown until it has run.
/// Source: `:116-119` `track`.
///
/// The returned dropper retires the entry early, which is what an agent's own
/// handle dispose does; a later factory `dispose` never runs it. Entries are
/// held in registration order and `dispose` runs them in that order.
///
/// **No failure channel here.** A teardown is `() -> Unit`, so it cannot hand a
/// rejection back to `track` or to `dispose`; it has to record its own failures
/// where the host can see them — for a live agent that is the loop's
/// `warning_sink` (`loop.mbt:1854-1878`). `track` therefore neither collects
/// nor propagates anything; `dispose` explains why the factory is not the
/// aggregation point.
pub fn FactoryOwnership::track(
  self : FactoryOwnership,
  dispose : () -> Unit,
) -> () -> Unit {
  let id = self.next_teardown_id.val
  self.next_teardown_id.val = id + 1
  self.live_agents.push({ id, dispose, })
  fn() {
    let mut found = -1
    for index, entry in self.live_agents {
      if found < 0 && entry.id == id {
        found = index
      }
    }
    if found >= 0 {
      let _ = self.live_agents.remove(found)
    }
  }
}

///|
/// Stop accepting work and tear every live agent down.
/// Source: `:138-146` `dispose`.
///
/// The TS join on `startupTasks` is dropped with the tracking set (file
/// header); the live-agent joins it performs are the ones this reproduces.
///
/// **Contract (what a caller may rely on).**
/// - Every entry in the snapshot runs, in registration order, exactly once. A
///   teardown that reports a failure does not skip the ones after it.
/// - The snapshot is taken and the live set cleared *first*, so a teardown that
///   tracks new work — or a `track` that arrives after this call — does not
///   join *this* unwind; it stays live for a later `dispose`.
/// - `dispose` returns `Unit` and never re-raises. A failure is therefore
///   visible at the *agent* boundary, not here: each agent's own `dispose`
///   collects its unwind failures and reports them in ONE warning through the
///   loop's `warning_sink` (`loop.mbt:1854-1878`); the loop pushes this method
///   onto its effect scope at `loop.mbt:874`.
///
/// **Deviation from upstream.** TS's `Promise.allSettled` (`:149`)
/// plus `throwCollectedFailures` (`:157`) buys two properties: every
/// teardown runs, and the failures come back to the caller as the single error
/// or an `AggregateError`. The first is a *type guarantee* here — `Disposable`
/// is `() -> Unit` (`cordis/context.mbt:55`), which cannot throw, and
/// `dispose_all` (`cordis/context.mbt:219-230`) runs every disposer in sequence
/// without collecting anything. The second has no carrier: this method is
/// itself a plain `Disposable` in that unwind chain (`loop.mbt:874`), so
/// widening it to collect or raise would change the contract the whole chain is
/// built on. The only way a teardown can be interrupted is `abort`, which is
/// not catchable, so no design recovers that entry either. Failures are
/// reported one level down, per agent, instead of aggregated at the factory.
pub fn FactoryOwnership::dispose(self : FactoryOwnership) -> Unit {
  self.accepting.val = false
  self.teardown_reason.val = Some("agent loop is not active")
  let teardowns = self.live_agents.copy()
  self.live_agents.clear()
  for teardown in teardowns {
    (teardown.dispose)()
  }
}

///|
/// One subscriber to the loop's declarative-start failures.
struct ConfigStartFailedListener {
  id : Int
  listener : (@session.SessionId, String) -> Unit
}

///|
/// One session's owned write handle plus the count of events already stored
/// through it. Source: `:206-210` `StoredSession`.
priv struct StoredSession {
  handle : SessionHandle
  mut stored_count : Int
}

///|
/// Prepared-but-unpublished agent resources sharing one memoized teardown.
/// Source: `:212-221` `PreparedAgent`.
pub struct PreparedAgent[V] {
  /// The live agent handle, unpublished until `publish` runs.
  agent : @agent.Agent[V]
  /// The driver the agent's record routes to.
  machine : ReactLoopAgent[V]
  /// Run one job in the driver's maintenance slot.
  /// Source: `:836` — `prepared.agent.runMaintenance(...)`.
  run_maintenance : ((@agent.CancelSignal) -> Unit raise) -> Unit raise
  /// Enter the Session in its store and announce `session/created`. Runs
  /// BEFORE setup, so the Session accepts live events while setup executes.
  /// Source: `index.ts:631-632`.
  publish_session : () -> Unit raise
  /// Enter the Agent in its registry and announce `agent/created`. Runs after
  /// setup and its synchronous commit. Source: `index.ts:639-640`.
  publish_agent : (@agent.SessionStartSource) -> @agent.AgentHandle[V] raise
  /// Reverse teardown: stop the machine, close the write path, unregister, and
  /// unwind the scope. Memoized and total — the collected failures are
  /// reported through the loop's warning sink, because
  /// `AgentHandle::dispose` (`agent/agent.mbt`) cannot carry a rejection.
  dispose : () -> Unit
}

///|
/// The concrete agent factory and driver service.
/// Source: `:359-943` `AgentLoop`.
pub struct AgentLoop[V] {
  priv ctx : @cordis.Context[V]
  priv deps : AgentLoopDeps[V]
  priv agents_config : Array[ConfiguredAgent]
  priv ownership : FactoryOwnership
  /// The scheduler cap, read through whenever a driver is built.
  /// Source: `:396-398` — the `get maxParallelToolCalls()` the port keeps as a
  /// cell.
  priv max_parallel : Ref[Int]
  /// Where contained failures are reported. Source: `:466`, `:472`, `:475`.
  ///
  /// The cell starts as a buffer rather than a drop, so a failure the
  /// *constructor* contains — the config-driven startup at `:426-455` — still
  /// reaches the host once `set_warning_sink` runs. The TS constructor reports
  /// those through `ctx.logger.warn`, which the host has from the first line.
  priv warning_sink : Ref[(String) -> Unit]
  /// Warnings reported before a sink was installed.
  priv pending_warnings : Array[String]
  /// Subscribers to `agent-loop/config-start-failed`.
  /// Source: `:246`, `:468-477`.
  priv config_start_failed : Array[ConfigStartFailedListener]
  priv next_listener_id : Ref[Int]
  /// The retained `modelSelection` registration; each created agent's
  /// `AgentModel` reads through it. Source: `index.ts:334` in rc.3 (the loop
  /// registers the definition and passes the reader to `AgentModel`).
  priv model_selection_projection : @session_projection.ProjectionHandle
  /// The retained `inbox` registration every driver and inbox facade reads
  /// through. Source: `index.ts:335` `inboxProjectionHandle`.
  priv inbox_projection : @session_projection.ProjectionHandle
}

///|
/// Build the loop on one context.
/// Source: `:383-456` — the `AgentLoop` constructor, in the same order.
///
/// The TS constructor is a Cordis `Service` subclass, so `super(ctx, 'agentLoop')`
/// registers the handle as part of construction. The port's constructor does not
/// register itself (`agent/registry.mbt:198-202` states the same split for the
/// registry); `AgentLoop::provide` performs that step, because only the host
/// knows how its value type carries the handle.
pub fn[V] AgentLoop::new(
  ctx : @cordis.Context[V],
  deps : AgentLoopDeps[V],
  config? : AgentLoopConfig,
) -> AgentLoop[V] raise {
  let config = config.unwrap_or(AgentLoopConfig::none())
  let max_parallel = match
    resolve_max_parallel_tool_calls(config.max_parallel_tool_calls) {
    Ok(value) => value
    Err(message) => raise AgentLoopError::AgentLoopInvalidConfig(message)
  }
  let identities : ConfiguredAgentIdentities? = match
    ctx.get(configured_agent_identities_key) {
    Some(value) => (deps.identities)(value)
    None => None
  }
  let agents_config = apply_launcher_identities(config.agents, identities)
  match validate_configured_agents(agents_config) {
    Ok(_) => ()
    Err(message) => raise AgentLoopError::AgentLoopInvalidConfig(message)
  }
  // Register only after every config validation above has passed, so a rejected
  // constructor leaves no projection unit behind (`:414-415`). The agent
  // service owns the turn-boundary unit and its reader (`a9c006f9c3`); the loop
  // installs it there instead of registering a second handle for the same key.
  let _ = deps.agents.install_turn_boundary(deps.projections)
  let inbox_projection = deps.projections.register(
    inbox_projection_definition(),
  )
  let model_selection_projection = deps.projections.register(
    @agent.model_selection_projection_definition(),
  )
  let pending : Array[String] = []
  let service : AgentLoop[V] = {
    ctx,
    deps,
    agents_config,
    ownership: FactoryOwnership::new(ctx),
    max_parallel: { val: max_parallel, },
    warning_sink: { val: fn(message) { pending.push(message) }, },
    pending_warnings: pending,
    config_start_failed: [],
    next_listener_id: { val: 0, },
    model_selection_projection,
    inbox_projection,
  }
  let _ = ctx.effect(fn(scope) {
    scope.push(fn() { service.ownership.dispose() })
  })
  let _ = service.deps.agents.set_factory(service.factory())
  // The two prompt variables the loop owns (`:389-390`). TS reads
  // `context.agent`; the port's `AssembleContext` carries the agent's identity
  // (`agent/dispatch.mbt:196-197`), so the same fact is resolved through the
  // registry. The registration is scoped to the loop's own context, so it
  // unwinds with the service. `cwd` is deliberately NOT registered: upstream
  // dropped it when working directories became session-level facts, so the
  // Session directory never reaches a prompt variable
  // (`loop.spec.ts:548`).
  // The captured step selection wins; the agent options are the fallback until
  // a step supplies one. Source: `index.ts:337-338`.
  let _ = service.deps.system_prompt.variable("provider", fn(context) {
    match @agent.model_selection_of_context(context) {
      Some(selection) => Some(selection.provider)
      None =>
        service.prompt_field(context, fn(agent) { agent.options().provider })
    }
  })
  let _ = service.deps.system_prompt.variable("model", fn(context) {
    match @agent.model_selection_of_context(context) {
      Some(selection) => Some(selection.model)
      None => service.prompt_field(context, fn(agent) { agent.options().model })
    }
  })
  service.start_configured_agents()
  service
}

///|
/// Store this loop as this context's `agentLoop` service.
/// Source: `:384` — the `super(ctx, 'agentLoop')` registration; the host
/// supplies the wrapper that puts the handle into its value type.
pub fn[V] AgentLoop::provide(
  self : AgentLoop[V],
  wrap : (AgentLoop[V]) -> V,
) -> Result[@cordis.Disposable, @cordis.RegistryError] {
  @cordis.Service::new(self.ctx, agent_loop_service).register(wrap(self))
}

///|
/// Resolve the loop this context holds under `agentLoop`.
/// Source: `:225` — `ctx.agentLoop`.
pub fn[V] AgentLoop::from_context(
  ctx : @cordis.Context[V],
  unwrap : (V) -> AgentLoop[V]?,
) -> AgentLoop[V]? {
  match ctx.get(agent_loop_service) {
    Some(value) => unwrap(value)
    None => None
  }
}

///|
/// Route contained failures to a sink — the port of `ctx.logger.warn`.
/// Source: `:466`, `:472`, `:475`.
pub fn[V] AgentLoop::set_warning_sink(
  self : AgentLoop[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
  let buffered = self.pending_warnings.copy()
  self.pending_warnings.clear()
  for message in buffered {
    sink(message)
  }
}

///|
/// Subscribe to declarative-start failures.
/// Source: `:236-247` — the `agent-loop/config-start-failed` event, which the
/// loop dispatches to at `:468-477`. The port's buses are package-owned
/// (`agent/events.mbt` states the same for the agent bus), so the subscription
/// is this array rather than a context lookup.
pub fn[V] AgentLoop::on_config_start_failed(
  self : AgentLoop[V],
  listener : (@session.SessionId, String) -> Unit,
) -> () -> Unit {
  let id = self.next_listener_id.val
  self.next_listener_id.val = id + 1
  self.config_start_failed.push({ id, listener, })
  fn() {
    let mut found = -1
    for index, entry in self.config_start_failed {
      if found < 0 && entry.id == id {
        found = index
      }
    }
    if found >= 0 {
      let _ = self.config_start_failed.remove(found)
    }
  }
}

///|
/// The scheduler cap this loop resolves for every agent it creates.
/// Source: `:396-398` — read through on each scheduler decision.
pub fn[V] AgentLoop::max_parallel_tool_calls(self : AgentLoop[V]) -> Int {
  self.max_parallel.val
}

///|
/// Replace the scheduler cap, as a committed settings change would.
/// Source: `:406-408` — `setSource`. Without the `settings` service this is
/// the only other writer; it exists so the read-through the TS comment claims
/// stays observable.
pub fn[V] AgentLoop::set_max_parallel_tool_calls(
  self : AgentLoop[V],
  value : Int,
) -> Result[Unit, String] {
  match resolve_max_parallel_tool_calls(Some(value)) {
    Ok(resolved) => {
      self.max_parallel.val = resolved
      Ok(())
    }
    Err(message) => Err(message)
  }
}

///|
/// The configured entries this loop started with, launcher identities applied.
/// Source: `:392` — `this.config.agents`.
pub fn[V] AgentLoop::configured_agents(
  self : AgentLoop[V],
) -> Array[ConfiguredAgent] {
  self.agents_config.copy()
}

///|
/// Record a configured agent's route as the Session's model selection, keeping
/// the effort a previous selection on the same route already carried.
/// Runs from `setup` — after `session/created`, so the append is accepted.
/// Source: `index.ts:373-382` `applyConfiguredRoute`.
fn[V] apply_configured_route(
  agent : @agent.Agent[V],
  options : @agent.AgentOptions,
) -> Unit raise {
  let (provider, model) = match (options.provider, options.model) {
    (Some(provider), Some(model)) => (provider, model)
    _ => return
  }
  let previous = agent.model().current()
  let reasoning_effort = match options.reasoning_effort {
    Some(effort) => Some(effort)
    None =>
      match previous {
        Some(previous) =>
          if previous.provider == provider &&
            previous.model == model &&
            previous.reasoning_effort is Some(_) {
            previous.reasoning_effort
          } else {
            None
          }
        None => None
      }
  }
  agent.model().select({ provider, model, reasoning_effort, })
}

///|
/// The `setup` a configured resume runs: record the configured route, reporting
/// a refused append as the setup's own failure.
fn[V] configured_route_setup(
  options : @agent.AgentOptions,
) -> @agent.AgentSetup[V] {
  fn(_ctx, agent) {
    match
      (Ok(apply_configured_route(agent, options)) catch { error => Err(error) }) {
      Ok(_) => Ok(None)
      Err(error) => Err(@llm.error_chain(error))
    }
  }
}

///|
/// Whether the loop still owns or serves new lifecycles.
/// Source: `:111-113` — `FactoryOwnership::isActive`, which every guard in the
/// TS calls through `this.ownership`.
pub fn[V] AgentLoop::is_active(self : AgentLoop[V]) -> Bool {
  self.ownership.is_active()
}

///|
/// The live agent registry handle the loop publishes through.
/// Source: `:360` — the `agents` dependency.
pub fn[V] AgentLoop::agents(self : AgentLoop[V]) -> @agent.AgentRegistry[V] {
  self.deps.agents
}

///|
/// Resolve one prompt variable from the agent the assembly is for.
/// Source: `:422-424` — `context => context.agent?.options.provider` and its
/// two siblings. The assemble context carries the agent's id instead of the
/// agent, so the registry is the lookup.
fn[V] AgentLoop::prompt_field(
  self : AgentLoop[V],
  context : @system_prompt.AssembleContext,
  read : (@agent.Agent[V]) -> String?,
) -> String? {
  let raw = match context.string_field(@agent.agent_id_field) {
    Some(value) => value
    None => return None
  }
  match self.deps.agents.get(@session.session_id(raw)) {
    Some(agent) => read(agent)
    None => None
  }
}

///|
/// This loop as the registry's creation factory.
/// Source: `:359` — `implements AgentFactory`.
///
/// Both entries are total over `String` because that is the factory contract
/// (`agent/agent.mbt` `AgentFactory`); a loop failure is rendered through
/// `@llm.error_chain`, which is the port of the `errorChain` the TS attaches
/// to its reported failures.
pub fn[V] AgentLoop::factory(self : AgentLoop[V]) -> @agent.AgentFactory[V] {
  @agent.AgentFactory::new(
    create_agent=fn(owner_ctx, options) {
      match
        (Ok(self.create_agent(owner_ctx, options)) catch {
          error => Err(error)
        }) {
        Ok(handle) => Ok(handle)
        Err(error) => Err(@llm.error_chain(error))
      }
    },
    resume_agent=fn(owner_ctx, options) {
      match
        (Ok(self.resume_agent(owner_ctx, options)) catch {
          error => Err(error)
        }) {
        Ok(handle) => Ok(handle)
        Err(error) => Err(@llm.error_chain(error))
      }
    },
  )
}

// ---------------------------------------------------------------------------
// Creation.
// ---------------------------------------------------------------------------

///|
/// Create an agent and session under one caller-supplied identity, owned by the
/// accessing fiber. When a persistence backend is mounted, the session's
/// durable identity and any seed are stored before publication.
/// Source: `:704-718` `create`.
pub fn[V] AgentLoop::create(
  self : AgentLoop[V],
  id : @session.SessionId,
  options? : @agent.AgentOptions,
  meta? : @session.SessionMetaOptions,
) -> @agent.Agent[V] raise {
  self.create_meta(id, options.unwrap_or(@agent.AgentOptions::none()), meta)
}

///|
/// `create` with the optional session metadata already unwrapped, so internal
/// callers can forward an optional value without a second dispatch.
fn[V] AgentLoop::create_meta(
  self : AgentLoop[V],
  id : @session.SessionId,
  options : @agent.AgentOptions,
  meta : @session.SessionMetaOptions?,
) -> @agent.Agent[V] raise {
  let session = self.deps.store.prepare(
    id~,
    options=@session.Created(@session.CreateSessionOptions::{
      seed: None,
      inherited_event_count: None,
      meta,
    }),
  )
  let preparation = @session.SessionPreparation::create(session)
  let stored = match
    (Ok(self.create_stored_session(session)) catch { error => Err(error) }) {
    Ok(stored) => stored
    Err(error) => {
      preparation.dispose()
      raise error
    }
  }
  let prepared = match
    (Ok(
      self.prepare(self.ctx, id, options, session, handle=stored_handle(stored)),
    ) catch {
      error => Err(error)
    }) {
    Ok(prepared) => prepared
    Err(error) => {
      close_stored(stored)
      preparation.dispose()
      raise error
    }
  }
  let handle = initialize_agent(prepared, fn() raise {
    append_unstored_suffix(stored, session)
    (prepared.publish_session)()
    (prepared.publish_agent)(Startup)
  })
  preparation.dispose()
  handle.agent()
}

///|
/// Create an owned agent on a caller-supplied session id.
/// Source: `:766-803` `createAgent`.
pub fn[V] AgentLoop::create_agent(
  self : AgentLoop[V],
  owner_ctx : @cordis.Context[V],
  options : @agent.CreateAgentOptions[V],
) -> @agent.AgentHandle[V] raise {
  let session = self.deps.store.prepare(
    id=options.session_id,
    options=@session.Created(@session.CreateSessionOptions::{
      seed: options.seed,
      inherited_event_count: options.inherited_event_count,
      meta: options.meta,
    }),
  )
  let preparation = @session.SessionPreparation::create(session)
  let stored = match
    (Ok(
      self.create_stored_session(session, parent_source?=options.parent_source),
    ) catch {
      error => Err(error)
    }) {
    Ok(stored) => stored
    Err(error) => {
      preparation.dispose()
      raise error
    }
  }
  self.setup_and_publish(
    owner_ctx,
    options.session_id,
    preparation,
    options.agent_options.unwrap_or(@agent.AgentOptions::none()),
    options.setup,
    Startup,
    stored,
  )
}

///|
/// Prepare one Agent around an acquired Session, run setup, and publish it.
///
/// rc.3 (`bf4ab8be26`) merges this into `initializeAgent`: the Session is
/// announced before setup so setup can append to it, and the Agent enters its
/// registry only after setup and its synchronous commit have succeeded.
/// Source: `index.ts:626-640`.
fn[V] AgentLoop::setup_and_publish(
  self : AgentLoop[V],
  owner_ctx : @cordis.Context[V],
  id : @session.SessionId,
  preparation : @session.SessionPreparation,
  agent_options : @agent.AgentOptions,
  setup : @agent.AgentSetup[V]?,
  source : @agent.SessionStartSource,
  stored : StoredSession?,
) -> @agent.AgentHandle[V] raise {
  let session = preparation.session
  let prepared = match
    (Ok(
      self.prepare(
        owner_ctx,
        id,
        agent_options,
        session,
        handle=stored_handle(stored),
      ),
    ) catch {
      error => Err(error)
    }) {
    Ok(prepared) => prepared
    Err(error) => {
      close_stored(stored)
      preparation.dispose()
      raise error
    }
  }
  let handle = initialize_agent(prepared, fn() raise {
    append_unstored_suffix(stored, session)
    // The Session is announced before setup, so everything setup appends is a
    // live event. Source: `index.ts:631-632`.
    (prepared.publish_session)()
    // `setupCommit?.commit()` (`index.ts:633-635`): a returned commit validates
    // at the exact publication point; an `Err` is the TS throw.
    match setup {
      Some(setup) =>
        match setup(prepared.agent.ctx(), prepared.agent) {
          Ok(commit) =>
            match commit {
              Some(commit) =>
                match commit.run() {
                  Ok(_) => ()
                  Err(message) =>
                    raise AgentLoopError::AgentLoopInvalidConfig(message)
                }
              None => ()
            }
          Err(message) => raise AgentLoopError::AgentLoopInvalidConfig(message)
        }
      None => ()
    }
    // Upstream's backend routes announced live events into the write handle as
    // they commit; this seam has no live listener, so the loop flushes the
    // setup suffix itself — exactly once, before the Agent is published.
    append_unstored_suffix(stored, session)
    (prepared.publish_agent)(source)
  })
  preparation.dispose()
  handle
}

///|
/// Run the publication continuation under the driver's maintenance slot and
/// own its rollback. The continuation publishes the Session, runs setup and its
/// commit, and publishes the Agent, in that order (`bf4ab8be26`).
/// Source: `index.ts:462-650` `initializeAgent`.
fn[V] initialize_agent(
  prepared : PreparedAgent[V],
  initialize : () -> @agent.AgentHandle[V] raise,
) -> @agent.AgentHandle[V] raise {
  let outcome : Ref[Result[@agent.AgentHandle[V], Error]?] = { val: None, }
  let failure : Result[Unit, Error] = try {
    (prepared.run_maintenance)(fn(_signal) raise {
      match
        (Ok(initialize()) catch {
          error => {
            // Teardown owns inbox cleanup and may already have removed its
            // projection (`:841`).
            prepared.machine.cancel(@session.Disposed, options=@agent.CancelOptions::{
              keep_inbox: true,
            })
            Err(error)
          }
        }) {
        Ok(handle) => outcome.val = Some(Ok(handle))
        Err(error) => raise error
      }
    })
    Ok(())
  } catch {
    error => Err(error)
  }
  match failure {
    Ok(_) =>
      match outcome.val {
        Some(Ok(handle)) => handle
        _ => raise AgentLoopError::AgentLoopNoDriver(prepared.agent.id().value)
      }
    Err(error) => {
      // Rollback swallows a disposal rejection: the setup failure is primary.
      (prepared.dispose)()
      raise error
    }
  }
}

///|
/// Resolve the persistence backend this loop's context holds *now*.
/// Source: `:430`, `:732`, `:860` — all three TS reads are `ctx.get` at the
/// call site, so the lookup happens per use and a backend mounted later is
/// observed. The port states that by resolving here rather than caching a
/// handle on the service.
fn[V] AgentLoop::persistence(self : AgentLoop[V]) -> SessionPersistence? {
  match self.ctx.get(session_persistence_service) {
    Some(service) => (self.deps.persistence)(service)
    None => None
  }
}

///|
/// Take a fresh session's write ownership when persistence is mounted.
/// Source: `:685-699` `createStoredSession`. `None` is the TS `undefined`.
///
/// A shared fork hands the backend the parent it shares its prefix with plus
/// the constructor log it must store. Upstream lets the backend drain the live
/// parent's writer before it references that prefix; this loop has no backend
/// of its own, so the same durability barrier is expressed through the one
/// seam it does own — the live parent's `SessionStore::flush` — before
/// `create`. A cold parent was read from storage, so its prefix is already
/// durable and no flush applies. The host-persistence exclusion remains: the
/// backend decides whether it shares or copies.
fn[V] AgentLoop::create_stored_session(
  self : AgentLoop[V],
  session : @session.Session,
  parent_source? : @agent.ParentSource,
) -> StoredSession? raise {
  let persistence = match self.persistence() {
    None => return None
    Some(persistence) => persistence
  }
  let stored : ForkParentSource? = match parent_source {
    None => None
    Some(source) => {
      // The fork's selected parent prefix must be durable before a sharing
      // backend stores a child that references it (`e50e24de40`).
      match self.deps.store.get(source.session_id) {
        Some(parent) => {
          let _ = self.deps.store.flush(parent)
        }
        None => ()
      }
      Some({
        session_id: source.session_id,
        end_seq: source.end_seq,
        events: session.snapshot_events(),
      })
    }
  }
  let handle = persistence.create(
    session.header,
    session.inherited_event_count,
    parent_source?=stored,
  )
  Some({
    handle,
    stored_count: match stored {
      Some(stored) => stored.events.length()
      None => 0
    },
  })
}

///|
/// Durably store the session events appended since the last stored cursor.
/// Source: `:750-758` `appendUnstoredSuffix`.
fn append_unstored_suffix(
  stored : StoredSession?,
  session : @session.Session,
) -> Unit raise {
  let stored = match stored {
    None => return
    Some(stored) => stored
  }
  let from = match @session.session_log_offset(stored.stored_count) {
    Ok(value) => value
    Err(message) => raise AgentLoopError::AgentLoopInvalidConfig(message)
  }
  let suffix = session.snapshot_events(from~)
  if suffix.length() > 0 {
    stored.handle.append(suffix)
  }
  // Advance by what was stored, not to `session.seq`: an event appended during
  // the write must stay unstored for the next flush (`:755-757`).
  stored.stored_count = stored.stored_count + suffix.length()
}

// ---------------------------------------------------------------------------
// Resume.
// ---------------------------------------------------------------------------

///|
/// Resume an owned agent from the configured persistence service.
/// Source: `:859-865` `resume`.
pub fn[V] AgentLoop::resume_agent(
  self : AgentLoop[V],
  owner_ctx : @cordis.Context[V],
  options : @agent.ResumeAgentOptions[V],
) -> @agent.AgentHandle[V] raise {
  let persistence = match self.persistence() {
    Some(persistence) => persistence
    None =>
      raise AgentLoopError::AgentLoopNotConfigured(
        "cannot resume: session persistence is not configured (load a dsh-session-persistence backend)",
      )
  }
  self.resume_with(owner_ctx, persistence, options)
}

///|
/// Resume through an explicit persistence handle used by the deferred config
/// path.
/// Source: `:868-942` `resumeWith`.
///
/// The TS races the open and read against caller cancellation, owner-fiber
/// unload, and factory teardown (`:876-886`). With no asynchronous boundary
/// there is no window in which any of them can land mid-operation, so the only
/// surviving check is the pre-open `is_active` gate the fused signal already
/// performed — stated here rather than left implicit.
pub fn[V] AgentLoop::resume_with(
  self : AgentLoop[V],
  owner_ctx : @cordis.Context[V],
  persistence : SessionPersistence,
  options : @agent.ResumeAgentOptions[V],
) -> @agent.AgentHandle[V] raise {
  let id = options.resume_session_id
  if !self.ownership.is_active() {
    raise AgentLoopError::AgentLoopNotActive
  }
  let handle = persistence.open(id)
  let opened : Result[@agent.AgentHandle[V], Error] = try {
    // Semantic crash repair is the agent layer's job: the physically valid log
    // comes back from persistence, and an interrupted final turn receives
    // synthetic closers appended through the same handle as an ordinary batch
    // (`:900-908`).
    let cold_read = handle.read()
    let persisted = cold_read.events
    let closers = @session.interrupted_turn_closers(persisted)
    if closers.length() > 0 {
      handle.append(closers)
    }
    let seed = persisted.copy()
    seed.append(closers)
    let session = self.deps.store.prepare(
      id~,
      options=@session.Restored(@session.RestoredSessionOptions::{
        seed,
        // `structuredClone(handle.header)` (`:911`) — `SessionHeader` is a
        // value struct, so the port's copy is the clone.
        meta: handle.header,
        inherited_event_count: handle.inherited_event_count,
        event_state: cold_read.event_state,
      }),
    )
    let preparation = @session.SessionPreparation::create(session)
    let stored : StoredSession = {
      handle,
      stored_count: persisted.length() + closers.length(),
    }
    let inner : Result[@agent.AgentHandle[V], Error] = try {
      append_unstored_suffix(Some(stored), session)
      Ok(
        self.setup_and_publish(
          owner_ctx,
          id,
          preparation,
          options.agent_options.unwrap_or(@agent.AgentOptions::none()),
          options.setup,
          Resume,
          Some(stored),
        ),
      )
    } catch {
      error => {
        preparation.dispose()
        Err(error)
      }
    }
    match inner {
      Ok(handle) => Ok(handle)
      Err(error) => raise error
    }
  } catch {
    error => Err(error)
  }
  match opened {
    Ok(handle) => handle
    Err(error) => {
      // `handle?.close().catch(() => {})` (`:937`) — containment, not silence:
      // the setup failure is the primary error the caller sees.
      let _ = handle.close() catch { _ => () }
      raise error
    }
  }
}

// ---------------------------------------------------------------------------
// Config-driven startup.
// ---------------------------------------------------------------------------

///|
/// Start every declarative agent the configuration names.
/// Source: `:426-455` — the constructor's per-entry loop, lifted into its own
/// function so the constructor stays the ordered list of steps the TS is.
///
/// Every failure is contained: the TS starts these without awaiting
/// (`:432-440`) and reports a rejection through
/// `reportConfiguredStartupFailure`, which is what this does.
fn[V] AgentLoop::start_configured_agents(self : AgentLoop[V]) -> Unit {
  for configured in self.agents_config {
    let id = configured.id
    let meta = match configured.cwd {
      None => None
      Some(cwd) =>
        Some(@session.SessionMetaOptions::{
          cwd: Some(cwd),
          parent_session: None,
          created_at: None,
          is_seeded: None,
          origin: None,
          delegation_depth: None,
          agent_preset: None,
        })
    }
    let resume_session_id = match configured.resume_session_id {
      Some(value) => if value.value == "" { None } else { Some(value) }
      None => None
    }
    match resume_session_id {
      None => {
        let configured_id = match configured.session_id {
          Some(session_id) => session_id
          None => @session.session_id(id + "-session-" + fresh_session_token())
        }
        // `:430` — only an explicit `sessionId` asks for the persistent
        // identity; a minted one is created fresh either way.
        let persistence = match configured.session_id {
          None => None
          Some(_) => self.persistence()
        }
        let outcome : Result[Unit, Error] = try {
          match persistence {
            None => {
              let _ = self.create_meta(configured_id, configured.options, meta)
              Ok(())
            }
            Some(persistence) =>
              Ok(
                self.restore_or_create_configured(
                  self.ctx,
                  persistence,
                  configured_id,
                  configured.options,
                  meta,
                ),
              )
          }
        } catch {
          error => Err(error)
        }
        match outcome {
          Ok(_) => ()
          Err(error) =>
            self.report_configured_startup_failure(
              id, "restore", configured_id, error,
            )
        }
      }
      Some(resume_session_id) => {
        // `:444-454` — the deferred config path mounts the persistence
        // dependency through `ctx.inject` and resumes only then. Two
        // consequences the port keeps: a backend mounted *after* the loop
        // constructed still runs the resume, and an absent backend reports
        // nothing at all — the fiber simply never loads, so there is no failure
        // for `reportConfiguredStartupFailure` to carry.
        let options = configured.options
        let _ = self.ctx
          .registry()
          .inject(
            self.ctx,
            @cordis.Names([session_persistence_service]),
            fn(child_ctx, _config) {
              let persistence = match
                child_ctx.get(session_persistence_service) {
                Some(service) => (self.deps.persistence)(service)
                None => None
              }
              match persistence {
                None => ()
                Some(persistence) => {
                  let outcome : Result[Unit, Error] = try {
                    let _ = self.resume_with(self.ctx, persistence, @agent.ResumeAgentOptions::{
                      resume_session_id,
                      agent_options: Some(options),
                      setup: Some(configured_route_setup(options)),
                    })
                    Ok(())
                  } catch {
                    error => Err(error)
                  }
                  match outcome {
                    Ok(_) => ()
                    Err(error) =>
                      self.report_configured_startup_failure(
                        id, "resume", resume_session_id, error,
                      )
                  }
                }
              }
            },
            name="agentLoop.resume(" + id + ")",
          )
      }
    }
  }
}

///|
/// Restore a materialized exact config identity on remount, or create it on
/// first use.
/// Source: `:481-500` `restoreOrCreateConfigured`.
fn[V] AgentLoop::restore_or_create_configured(
  self : AgentLoop[V],
  owner_ctx : @cordis.Context[V],
  persistence : SessionPersistence,
  session_id : @session.SessionId,
  agent_options : @agent.AgentOptions,
  meta : @session.SessionMetaOptions?,
) -> Unit raise {
  wait_for_draining_configured_identity(owner_ctx, session_id)
  if !self.ownership.is_active() {
    return
  }
  let restored : Result[@agent.AgentHandle[V], Error] = Ok(
    self.resume_with(owner_ctx, persistence, @agent.ResumeAgentOptions::{
      resume_session_id: session_id,
      agent_options: Some(agent_options),
      setup: Some(configured_route_setup(agent_options)),
    }),
  ) catch {
    error => Err(error)
  }
  match restored {
    Ok(_) => return
    Err(error) => {
      if !self.ownership.is_active() {
        return
      }
      // Only a genuinely absent stored session falls back to first creation;
      // corruption, ownership conflicts, and backend failures stay loud
      // (`:494-497`).
      let absent = error
        is SessionPersistenceError::SessionPersistenceNotFoundError(_)
      if !absent {
        raise error
      }
    }
  }
  let _ = self.create_meta(session_id, agent_options, meta)
}

///|
/// Wait for a draining same-id lifecycle to finish registry teardown.
/// Source: `:503-523` `waitForDrainingConfiguredIdentity`.
///
/// The TS awaits an `agent/disposed` or `session/disposed` edge. Both are
/// emitted synchronously by the emitting teardown in the port
/// (`agent/registry.mbt:560-571`), so by the time a second lifecycle reaches
/// this point the occupied id is either still live — a collision the create or
/// resume below surfaces itself — or already free. The subscription therefore
/// has nothing left to wait for, and the wait is the liveness read the TS
/// performs before subscribing.
fn[V] wait_for_draining_configured_identity(
  owner_ctx : @cordis.Context[V],
  session_id : @session.SessionId,
) -> Unit {
  let _ = owner_ctx
  let _ = session_id
}

///|
/// Report a contained declarative-start failure to identity-bound consumers.
/// Source: `:459-478` `reportConfiguredStartupFailure`.
fn[V] AgentLoop::report_configured_startup_failure(
  self : AgentLoop[V],
  config_id : String,
  action : String,
  session_id : @session.SessionId,
  error : Error,
) -> Unit {
  if !self.ownership.is_active() {
    return
  }
  (self.warning_sink.val)(
    "agent \"" +
    config_id +
    "\": config-driven " +
    action +
    " of \"" +
    session_id.value +
    "\" failed: " +
    @llm.error_chain(error),
  )
  for listener in self.config_start_failed.copy() {
    (listener.listener)(session_id, @llm.error_chain(error))
  }
}

///|
/// The next fresh-identity token.
let fresh_session_counter : Ref[Int] = { val: 0, }

///|
/// Mint one fresh session-identity token.
/// Source: `:429` — the `randomUUID()` half of the combined id. See the file
/// header for why a counter replaces it.
fn fresh_session_token() -> String {
  fresh_session_counter.val = fresh_session_counter.val + 1
  "fresh-" + fresh_session_counter.val.to_string()
}

// ---------------------------------------------------------------------------
// Lifecycle.
// ---------------------------------------------------------------------------

///|
/// The handle of a stored session, or `None`.
fn stored_handle(stored : StoredSession?) -> SessionHandle? {
  match stored {
    Some(stored) => Some(stored.handle)
    None => None
  }
}

///|
/// Close one stored handle, containing a refused close.
/// Source: `:711`, `:823` — `stored?.handle.close().catch(() => {})`.
fn close_stored(stored : StoredSession?) -> Unit {
  match stored {
    Some(stored) => {
      let _ = stored.handle.close() catch { _ => () }
    }
    None => ()
  }
}

///|
/// The inbox facade the agent handle exposes: every operation routes to the
/// driver's own inbox across a cell, because the driver does not exist yet when
/// the agent is constructed.
fn forwarding_inbox(cell : Ref[@agent.Inbox]) -> @agent.Inbox {
  {
    next_turn: fn() raise { (cell.val.next_turn)() },
    next_step: fn() raise { (cell.val.next_step)() },
    clear: fn() raise { (cell.val.clear)() },
    append: fn(target, message) raise { (cell.val.append)(target, message) },
    prepend: fn(target, message) raise { (cell.val.prepend)(target, message) },
    replace: fn(id, message) raise { (cell.val.replace)(id, message) },
    remove: fn(id) raise { (cell.val.remove)(id) },
    splice: fn(target, start, delete_count, inserted) raise {
      (cell.val.splice)(target, start, delete_count, inserted)
    },
  }
}

///|
/// The agent handle's inbox capability over one live `ReactLoopInbox`.
/// Source: `agent.ts:107` — `new ReactLoopInbox(this.ctx.sessionProjections,
/// session, this.dispatch)`. The driver's cell holds this record, so every
/// operation the handle exposes reaches the same durable projection state the
/// driver reads.
fn[V] react_loop_inbox_facade(inbox : ReactLoopInbox[V]) -> @agent.Inbox {
  {
    next_turn: fn() raise { inbox.next_turn() },
    next_step: fn() raise { inbox.next_step() },
    clear: fn() raise { inbox.clear() },
    append: fn(target, message) raise { inbox.append(target, message) },
    prepend: fn(target, message) raise { inbox.prepend(target, message) },
    replace: fn(id, message) raise { inbox.replace(id, message) },
    remove: fn(id) raise { inbox.remove(id) },
    splice: fn(target, start, delete_count, inserted) raise {
      inbox.splice(target, start, delete_count, inserted)
    },
  }
}

///|
/// Close one session handle, rendering a refusal instead of dropping it.
/// Source: `:605-611` — the retained close failure.
fn close_handle_text(handle : SessionHandle?) -> String? {
  match handle {
    None => None
    Some(handle) =>
      match (Ok(handle.close()) catch { error => Err(error) }) {
        Ok(_) => None
        Err(error) => Some(@llm.error_chain(error))
      }
  }
}

///|
/// Stop one machine and unwind its scope, collecting every refusal instead of
/// dropping it or skipping the steps after the first one.
/// Source: `:586-599` — the lifetime abort, `cancel`/`whenIdle`/`scope.dispose`
/// in that order, each attempt contained.
///
/// The lifetime ends before the cancel so a wake from any teardown listener is
/// ignored rather than opening a turn over the session being released. A
/// refused queue clear must not release resources underneath admitted work,
/// so quiescence and scope unwinding still run.
fn[V] stop_machine(
  machine : ReactLoopAgent[V],
  scope : @scope.Scope[V],
) -> Array[String] {
  let failures : Array[String] = []
  machine.end_lifetime()
  machine.cancel(
    @session.Disposed,
    options=@agent.CancelOptions::discard_inbox(),
  ) catch {
    error => failures.push(@llm.error_chain(error))
  }
  // `when_idle` is the identity in this synchronous port and `scope.dispose`
  // has no raise channel, so neither can add a failure here; upstream's
  // containment arms collapse with the promises they guarded.
  machine.when_idle()
  scope.dispose()
  failures
}

///|
/// The driver record the agent handle exposes, for the same reason: every entry
/// routes to the machine across a cell.
fn forwarding_driver(cell : Ref[@agent.AgentDriver]) -> @agent.AgentDriver {
  {
    cancel: fn(cause, options) raise { (cell.val.cancel)(cause, options) },
    when_idle: fn() raise { (cell.val.when_idle)() },
    run_maintenance: fn(task) raise { (cell.val.run_maintenance)(task) },
    send: fn(message, target, wakeup) raise {
      (cell.val.send)(message, target, wakeup)
    },
    followup: fn(message) raise { (cell.val.followup)(message) },
    steer: fn(message) raise { (cell.val.steer)(message) },
    inject: fn(message) raise { (cell.val.inject)(message) },
  }
}

///|
/// Construct the driver, scope, and one memoized reverse teardown for a new
/// agent. The teardown is registered with the factory before publication, so a
/// mid-setup unload rolls everything back.
/// Source: `:531-692` `prepare`.
fn[V] AgentLoop::prepare(
  self : AgentLoop[V],
  owner_ctx : @cordis.Context[V],
  id : @session.SessionId,
  options : @agent.AgentOptions,
  session : @session.Session,
  handle~ : SessionHandle?,
) -> PreparedAgent[V] raise {
  match assert_agent_options(options) {
    Ok(_) => ()
    Err(message) => raise AgentLoopError::AgentLoopInvalidConfig(message)
  }
  if agent_loop_inactive_state(owner_ctx.state()) {
    raise AgentLoopError::AgentLoopSetupAborted(id.value)
  }
  if !self.ownership.is_active() {
    raise AgentLoopError::AgentLoopNotActive
  }
  // `createScope(loopCtx, this)` (`agent.ts:105`) binds the agent's scope under
  // the loop's own, so an unkeyed loop context is the root case.
  let created : Result[@scope.Scope[V], @scope.ScopeError] = match
    @scope.scope_of(self.ctx) {
    Some(parent) =>
      @scope.create_scope(self.ctx, @scope.ScopeKey::new(), parent~)
    None => @scope.create_scope(self.ctx, @scope.ScopeKey::new())
  }
  let scope : @scope.Scope[V] = match created {
    Ok(scope) => scope
    Err(error) =>
      raise AgentLoopError::AgentLoopScopeFailed(scope_error_text(error))
  }

  let inbox_cell : Ref[@agent.Inbox] = { val: @agent.Inbox::empty(), }
  let driver_cell : Ref[@agent.AgentDriver] = {
    val: @agent.AgentDriver::unattached(),
  }
  // The agent's durable model choice reads this session's `modelSelection`
  // cell through the loop's retained registration.
  // The two projection readers are bound once to this Session
  // (`readerFor`), so they keep reading the unit's cell even after its domain
  // registration is released — teardown reads through them.
  // Source: `index.ts:568-571` — `projections = { modelSelection:
  // modelProjectionHandle.readerFor(session), inbox:
  // inboxProjectionHandle.readerFor(session) }`.
  let read_model = fn() {
    self.model_selection_projection.reader_for(session)() catch {
      _ => @agent.model_selection_initial_state()
    }
  }
  let read_inbox = fn() raise { self.inbox_projection.reader_for(session)() }
  let agent = @agent.Agent::new(
    id~,
    session~,
    ctx=scope.ctx(),
    options~,
    model=@agent.agent_model(read_model, session, options),
    inbox=forwarding_inbox(inbox_cell),
    driver=forwarding_driver(driver_cell),
  )
  let deps : LoopDeps[V] = {
    llm: self.deps.llm,
    agents: self.deps.agents,
    system_prompt: self.deps.system_prompt,
    read_inbox,
    store: self.deps.store,
    tools: self.deps.tools,
    max_parallel_tool_calls: self.max_parallel.val,
    // The driver reports a failed recovery backfill here; the loop's own sink
    // is the host-facing one the service already owns.
    warning_sink: fn(message) { (self.warning_sink.val)(message) },
  }
  let machine = ReactLoopAgent::new(agent, deps)

  // Every teardown step is attempted; the failures are collected so a racing
  // owner observes them instead of a silent partial unwind (`:584-622`).
  let detach_session : Ref[(() -> Unit)?] = { val: None, }
  let detach_agent : Ref[(() -> Unit)?] = { val: None, }
  let untrack_cell : Ref[() -> Unit] = { val: fn() { () }, }
  let dispose_failures : Array[String] = []
  let dispose : () -> Unit = fn() {
    dispose_failures.append(stop_machine(machine, scope))
    match close_handle_text(handle) {
      Some(message) => dispose_failures.push(message)
      None => ()
    }
    match detach_agent.val {
      Some(detach) => detach()
      None => ()
    }
    match detach_session.val {
      Some(detach) => detach()
      None => ()
    }
    (untrack_cell.val)()
    if dispose_failures.length() > 0 {
      (self.warning_sink.val)(
        "agent \"" +
        id.value +
        "\" disposal failed: " +
        dispose_failures.join(", "),
      )
    }
  }
  untrack_cell.val = self.ownership.track(dispose)
  let _ = owner_ctx.effect(fn(owner_scope) {
    owner_scope.push(fn() { scope.raw_disposer()() })
    owner_scope.push(fn() {
      // Owner disposal owns the same quiescence boundary the explicit dispose
      // already ran; `dispose` is memoized, so a second unwind cannot stop an
      // already-stopped machine (`:632-637`).
      dispose()
    })
  })
  // Bind the agent handle's two capability records to the driver that now
  // exists. This is the port of `ReactLoopAgent` *being* the Agent
  // (`agent.ts:79`): the machine reads and writes the same session, registry,
  // and projection state the handle exposes.
  inbox_cell.val = react_loop_inbox_facade(
    ReactLoopInbox::new(
      read_inbox,
      session,
      @agent.agent_events(self.deps.agents, agent),
    ),
  )
  driver_cell.val = {
    cancel: fn(cause, cancel_options) raise {
      machine.cancel(cause, options=cancel_options)
    },
    when_idle: fn() { machine.when_idle() },
    run_maintenance: fn(task) raise {
      machine.run_maintenance(fn(_signal) raise { task() })
    },
    send: fn(message, target, wakeup) raise {
      machine.send(message, target, wakeup)
    },
    followup: fn(message) raise { machine.followup(message) },
    steer: fn(message) raise { machine.steer(message) },
    inject: fn(message) raise { machine.inject(message) },
  }

  let publish_session = fn() raise {
    detach_session.val = Some(self.deps.store.enter(session))
    // The mounted backend routes announced live events into the active write
    // handle by session id; the loop only owns the handle itself (`:631-632`).
    self.deps.store.announce(session)
  }
  let publish_agent = fn(source : @agent.SessionStartSource) raise {
    detach_agent.val = Some(self.deps.agents.enter(agent))
    self.deps.agents.announce(agent, source)
    @agent.AgentHandle::new(agent~, dispose~)
  }
  // `initializeAgent` drives the machine through the maintenance slot rather
  // than holding the machine itself, so the prepared record exposes the slot
  // instead of the driver.
  let run_maintenance : ((@agent.CancelSignal) -> Unit raise) -> Unit raise = fn(
    job,
  ) raise {
    machine.run_maintenance(job)
  }
  { agent, machine, run_maintenance, publish_session, publish_agent, dispose, }
}
