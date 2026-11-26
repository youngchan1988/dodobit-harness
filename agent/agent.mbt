// The live agent handle and the creation seam the loop implements.
//
// Ported from deepseek-harness `packages/core/agent/src/index.ts:36-203`
// (`AgentSetupCommit`, `AgentSetup`, `CreateAgentOptions`, `ResumeAgentOptions`,
// `AgentHandle`, `AgentFactory`) and `types.ts:13-16` (`Agent`), whose live
// members `runtime-types.ts:163-243` adds by declaration merging.
//
// # Deviations from the TS source, all deliberate
//
// **`Agent` is one struct with the merged members as fields.** TS's `Agent` is
// an interface `types.ts:13` reopens from `runtime-types.ts:163`, and each
// construction site is a structural object literal (`agent.spec.ts:20-38`).
// A MoonBit struct is closed, so the identity, the live session, the model and
// inbox capabilities, the agent-scoped context, the status cell, and the driver
// record are all declared here.
//
// **`status` is a cell, not a plain field.** TS re-reads `agent.status` after
// every `agent/status` transition. A ported field would be a snapshot, so the
// state lives in a `Ref` the registry writes and every holder observes.
//
// **The creation callbacks are synchronous.** TS's `AgentSetup` returns
// `AgentSetupCommit | Promise<AgentSetupCommit | void> | void` and the factory
// awaits it (`index.ts:50-53`). With no asynchronous setup to await, the port's
// setup returns `Result[AgentSetupCommit?, String]`: the `Err` arm is exactly
// the throw/rejection that rolls the unpublished scope back, and the `Ok` arm
// carries the optional synchronous publication commit unchanged.
//
// **`parentSource` is a value record.** TS declares the fork parent inline on
// `CreateAgentOptions` (`index.ts:102-111`); MoonBit names it `ParentSource`,
// the vocabulary the loop and the persistence seam both consume.
//
// **`AbortSignal` is dropped from every option record.** `signal` on
// `CreateAgentOptions`/`ResumeAgentOptions` is a creation-only cancellation
// channel (`index.ts:99`, `:133`). A synchronous creation has no window in
// which a caller could observe or abort it, so the field has no port and no
// caller can mistake an unobserved signal for a live one.
//
// **`AgentFactory` is a trait.** TS declares an interface a loop class
// implements and the registry re-traces through Cordis's service tracker
// (`index.ts:394-397`). MoonBit traits are the port's implements-relation, and
// there is no tracker to defeat: the factory receives the caller's context as
// an explicit capability (`owner_ctx`), which is the contract the TS doc states
// and the re-tracing exists to preserve.

///|
/// The next agent identity.
let agent_identity_counter : Ref[Int] = { val: 0, }

///|
/// Mint a fresh agent identity.
///
/// TS compares two agents with `===` (`index.ts:536`, `:576`). A MoonBit value
/// has no identity to compare and `Agent` carries closures that no `Eq` can
/// traverse, so a minted `Int` is the comparison — the same stand-in
/// `ScopeKey` uses for the same reason (`scope/scope.mbt:36-40`).
fn mint_agent_identity() -> Int {
  agent_identity_counter.val = agent_identity_counter.val + 1
  agent_identity_counter.val
}

///|
/// Public live-agent handle. Source: `types.ts:13-16` `Agent`, with the live
/// capabilities `runtime-types.ts:163-243` merges in.
///
/// `V` is the host's service value type, because `ctx` is a `Context[V]`.
pub struct Agent[V] {
  /// A per-construction identity, which is this struct's `===`.
  priv identity : Int
  /// Session-backed Agent identity; equal to `session.id()`.
  id : @session.SessionId
  /// The provider route and model this agent's requests use.
  options : AgentOptions
  /// The live session this agent drives; its log is the durable source of truth.
  session : @session.Session
  /// Agent-owned access to durable model selection for future steps.
  /// Source: `runtime-types.ts:163-243` — the merged `readonly model: Model`.
  model : Model
  /// Agent-owned access to durable pending work.
  inbox : Inbox
  /// Agent-scoped context; its contributions are agent-local, unwind on
  /// disposal, and reject registration afterward.
  ctx : @cordis.Context[V]
  /// The current lifecycle state, mirrored on every `agent/status` transition.
  priv status : Ref[AgentStatus]
  /// The driver operations the loop attaches.
  priv driver : AgentDriver
}

///|
/// Compose one live agent around an already-created session.
/// Source: `runtime-types.ts:163-243` — the structural object every construction
/// site spells out. The identity is *not* validated here: `AgentRegistry::enter`
/// is the authoritative collision boundary and the id/session agreement it
/// checks (`index.ts:457-460`) is checked there, once.
///
/// `model` defaults to `Model::none()` — no recorded selection and no durable
/// writes — for tests and construction sites that own no projection reader.
/// The loop builds the real projection-backed model (`AgentLoop::create_agent`).
pub fn[V] Agent::new(
  id~ : @session.SessionId,
  session~ : @session.Session,
  ctx~ : @cordis.Context[V],
  options? : AgentOptions = AgentOptions::none(),
  model? : Model = Model::none(),
  inbox? : Inbox = Inbox::empty(),
  driver? : AgentDriver = AgentDriver::unattached(),
) -> Agent[V] {
  {
    identity: mint_agent_identity(),
    id,
    options,
    session,
    model,
    inbox,
    ctx,
    status: { val: Idle, },
    driver,
  }
}

///|
/// This agent's construction identity — the port's `===`.
/// Source: `index.ts:536` `entry.agent !== agent`.
pub fn[V] Agent::identity(self : Agent[V]) -> Int {
  self.identity
}

///|
/// This agent's session identity.
pub fn[V] Agent::id(self : Agent[V]) -> @session.SessionId {
  self.id
}

///|
/// This agent's configured per-agent options.
pub fn[V] Agent::options(self : Agent[V]) -> AgentOptions {
  self.options
}

///|
/// This agent's live session.
pub fn[V] Agent::session(self : Agent[V]) -> @session.Session {
  self.session
}

///|
/// This agent's durable model selection. Source: `runtime-types.ts` `Model`.
pub fn[V] Agent::model(self : Agent[V]) -> Model {
  self.model
}

///|
/// This agent's inbox capability.
pub fn[V] Agent::inbox(self : Agent[V]) -> Inbox {
  self.inbox
}

///|
/// This agent's scoped context.
pub fn[V] Agent::ctx(self : Agent[V]) -> @cordis.Context[V] {
  self.ctx
}

///|
/// This agent's current lifecycle state.
pub fn[V] Agent::status(self : Agent[V]) -> AgentStatus {
  self.status.val
}

///|
/// Move this agent to a new lifecycle state and report it.
///
/// The status is written before the `agent/status` notification is dispatched,
/// so a listener that reads `agent.status` observes the state it was told about
/// (`runtime-types.ts:270-280`: "the status just entered").
pub fn[V] Agent::set_status(self : Agent[V], status : AgentStatus) -> Unit {
  self.status.val = status
}

///|
/// This agent's driver record.
pub fn[V] Agent::driver(self : Agent[V]) -> AgentDriver {
  self.driver
}

///|
/// Synchronous finalizer returned by unpublished Agent setup when its
/// contributions need validation at the exact publication commit point.
/// Source: `index.ts:32-42` `AgentSetupCommit`.
pub struct AgentSetupCommit {
  /// Validate and commit the prepared setup immediately before publication.
  /// `Err` is the TS `throw`, which rolls the unpublished Agent back.
  commit : () -> Result[Unit, String]
}

///|
/// Build one publication commit from its validation step.
/// Source: `index.ts:36-42` — the structural object a setup callback returns.
pub fn AgentSetupCommit::new(
  commit~ : () -> Result[Unit, String],
) -> AgentSetupCommit {
  { commit, }
}

///|
/// Run the publication validation. `Err` is the TS throw that rolls the
/// unpublished Agent back.
pub fn AgentSetupCommit::run(self : AgentSetupCommit) -> Result[Unit, String] {
  (self.commit)()
}

///|
/// Compose an unpublished Agent scope and optionally return its publication
/// commit. Source: `index.ts:44-53` `AgentSetup`.
///
/// The callback is trusted same-process code and receives the full scoped
/// context, so "setup composes, it never drives" (`index.ts:115`) is a contract
/// rather than a runtime restriction.
pub type AgentSetup[V] = (@cordis.Context[V], Agent[V]) -> Result[
  AgentSetupCommit?,
  String,
]

///|
/// The parent a seeded fork shares its prefix with.
/// Source: `index.ts:102-111` — `CreateAgentOptions.parentSource`.
pub(all) struct ParentSource {
  /// Parent Session identity.
  session_id : @session.SessionId
  /// Exclusive parent prefix length within `seed`, excluding read-time repairs.
  end_seq : @session.SessionLogOffset
}

///|
/// Build one fork parent source.
/// Source: `index.ts:102-111`.
pub fn ParentSource::new(
  session_id~ : @session.SessionId,
  end_seq~ : @session.SessionLogOffset,
) -> ParentSource {
  { session_id, end_seq, }
}

///|
/// Options for programmatically creating an agent through the registry factory
/// (`AgentRegistry::create`). The caller supplies the single live `session_id`
/// shared by the agent registry and session log, plus optional session metadata
/// (the validated `cwd`, fork lineage).
/// Source: `index.ts:62-119` `CreateAgentOptions`.
pub(all) struct CreateAgentOptions[V] {
  /// The live agent/session identity.
  session_id : @session.SessionId
  /// Session creation metadata. The field set is `@session.SessionMetaOptions`
  /// exactly, because the TS inline type mirrors `CreateSessionOptions.meta`
  /// minus the internal-only `createdAt` a factory caller never sets
  /// (`index.ts:78-85`) — and that is the type the session boundary already
  /// validates and snapshots.
  meta : @session.SessionMetaOptions?
  /// Exact fork-inherited prefix length when the session metadata sets
  /// `isSeeded`.
  inherited_event_count : @session.SessionLogOffset?
  /// Initial replay or restored history, contiguous from seq 0 with
  /// lossless-JSON data. The factory validates and snapshots these events
  /// before publication. A fork supplies the parent's stored prefix through
  /// `end_seq` as a live log or a persistence read returned it, then the
  /// child's own events.
  seed : Array[@session.SessionEvent]?
  /// The parent a seeded fork shares its prefix with. The persistence backend
  /// stores the first `end_seq` seed events by reference or copy and rejects a
  /// parent whose stored history is shorter than `end_seq`.
  parent_source : ParentSource?
  /// Per-agent options (model, …).
  agent_options : AgentOptions?
  /// Creation-time composition of the agent's scoped world.
  setup : AgentSetup[V]?
}

///|
/// The minimal create request: one identity and nothing else.
/// Source: `agent.spec.ts:306` — `ctx.agents.create({ sessionId })`.
pub fn[V] CreateAgentOptions::of(
  session_id : @session.SessionId,
) -> CreateAgentOptions[V] {
  {
    session_id,
    meta: None,
    inherited_event_count: None,
    seed: None,
    parent_source: None,
    agent_options: None,
    setup: None,
  }
}

///|
/// Options for resuming an agent on a persisted session
/// (`AgentRegistry::resume`). Source: `index.ts:125-144` `ResumeAgentOptions`.
pub(all) struct ResumeAgentOptions[V] {
  /// The persisted session id to load and use as the live agent/session
  /// identity.
  resume_session_id : @session.SessionId
  /// Per-agent options (model, …).
  agent_options : AgentOptions?
  /// Resume-time composition of the agent's fresh scoped world.
  setup : AgentSetup[V]?
}

///|
/// The minimal resume request: one persisted identity and nothing else.
pub fn[V] ResumeAgentOptions::of(
  resume_session_id : @session.SessionId,
) -> ResumeAgentOptions[V] {
  { resume_session_id, agent_options: None, setup: None, }
}

///|
/// An owned agent plus its disposer. The disposer is a CAPABILITY: among
/// consumers, only the holder can tear this agent down. The registered factory
/// provider is also a structural owner because the scoped agent depends on that
/// provider's service API; provider unload stops and drains every live handle it
/// made.
/// Source: `index.ts:160-163` `AgentHandle`; the `Promise<void>` disposer
/// (`index.ts:162`) is synchronous here for the same reason `when_idle` is —
/// the port has no asynchronous teardown to await.
pub struct AgentHandle[V] {
  agent : Agent[V]
  dispose : () -> Unit
}

///|
/// Build one owned handle around an agent and its disposer.
/// Source: `index.ts:160-163`.
pub fn[V] AgentHandle::new(
  agent~ : Agent[V],
  dispose~ : () -> Unit,
) -> AgentHandle[V] {
  { agent, dispose, }
}

///|
/// The owned agent of a handle.
pub fn[V] AgentHandle::agent(self : AgentHandle[V]) -> Agent[V] {
  self.agent
}

///|
/// Tear this exact agent down. Single-shot by contract, as the TS disposer is.
pub fn[V] AgentHandle::dispose(self : AgentHandle[V]) -> Unit {
  (self.dispose)()
}

///|
/// The agent-creation factory the loop implementation provides to the registry
/// via `AgentRegistry::set_factory`. Kept on the agent seam so consumers
/// (e.g. a bridge) program against `ctx.agents` without depending on the
/// concrete loop package.
/// Source: `index.ts:171-203` `AgentFactory`.
///
/// A MoonBit trait cannot carry a type parameter, and this seam must be
/// instantiated at the host's `V`, so the two operations are a capability
/// record — the same substitution `Inbox` and `AgentDriver` make
/// (`agent/types.mbt`). Each operation receives the caller's context as its
/// first argument, which is the explicit `ownerCtx` capability the TS doc
/// describes (`index.ts:186-187`).
pub struct AgentFactory[V] {
  /// Create a new agent on a caller-supplied session id, returning the owned
  /// handle after setup and both creation announcements complete.
  /// Source: `index.ts:190`.
  create_agent : (@cordis.Context[V], CreateAgentOptions[V]) -> Result[
    AgentHandle[V],
    String,
  ]
  /// Resume an agent on a persisted session. Must be called after session
  /// persistence exists.
  /// Source: `index.ts:202`.
  resume_agent : (@cordis.Context[V], ResumeAgentOptions[V]) -> Result[
    AgentHandle[V],
    String,
  ]
}

///|
/// Build one factory record from the loop's two operations.
/// Source: `index.ts:171-203`.
pub fn[V] AgentFactory::new(
  create_agent~ : (@cordis.Context[V], CreateAgentOptions[V]) -> Result[
    AgentHandle[V],
    String,
  ],
  resume_agent~ : (@cordis.Context[V], ResumeAgentOptions[V]) -> Result[
    AgentHandle[V],
    String,
  ],
) -> AgentFactory[V] {
  { create_agent, resume_agent, }
}
