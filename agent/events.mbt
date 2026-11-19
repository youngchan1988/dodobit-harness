// The `agent/*` event family: its twelve members, their dispatch modes, and the
// two typed containers that deliver them under a scope carrier.
//
// Declared in TS on the cordis `Events` interface by declaration merging
// (`packages/core/agent/src/runtime-types.ts:245-395`); the declaration sites
// and the modes are:
//
//   serial    `agent/created` :261, `agent/turn-stopping` :381
//   emit      `agent/disposed` :270, `agent/status` :280,
//             `agent/inbox/inserted` :288, `agent/inbox/claimed` :299,
//             `agent/inbox/discarded` :307, `agent/assistant-stream` :363,
//             `agent/error` :393
//   waterfall `agent/pre-step` :320, `agent/request` :337,
//             `agent/request-error` :353
//
// # Deviations from the TS source, all deliberate
//
// **The family is hosted here, not on the ported cordis bus.** The delivered
// kernel carries `EventValue` as a closed enum
// (`cordis/events.mbt:39-44`) because a MoonBit bus is one payload type per bus
// and a listener return is a value, not a callback that can carry a
// `PreStepDecision` or an `LlmCallConfig`. `system-prompt/waterfall.mbt:10-25`
// already established the pattern for the one waterfall that package owns; this
// package owns twelve events across two shapes, so the two shapes are two
// containers. Dispatch still consults the scope package — `ScopeCarrier::admits`
// decides which listeners see a dispatch, and `check_scoped_dispatch` is the
// same declared-event check the scope invariant performs
// (`scope/invariant.mbt:91`), run here as the dispatch's precondition.
//
// **A payload is one typed enum per dispatch mode, not twelve payload types.**
// TS's declaration merging gives every event its own argument tuple and the
// compiler separates them by name. A MoonBit container is instantiated once, so
// the emit-mode events share `AgentNotification` and the serial-mode events
// share `AgentSerialEvent`; the event name each arm dispatches under is
// `event_name`. A waterfall keeps one payload *type* per event because its
// listeners must be able to read and replace a typed result
// (`AgentWaterfall[V, P, R]` is instantiated three times).
//
// **A listener's failure is its `Err`, and there is one word for it.** TS
// distinguishes a synchronous `throw` from a rejected returned Promise
// (`dispatch.ts:127-136`) and warns with a different word for each. A
// synchronous listener has no second failure channel, so both are the single
// `Err` arm and the diagnostic names it once. The containment contract — a
// notification cannot veto lifecycle progress or starve a later observer — is
// exactly preserved.
//
// **The agent subject is injected, not passed.** `agentEvents` in TS fuses the
// subject into the payload so the scope key and the payload's `agent` cannot
// diverge (`dispatch.ts:113-118`). Here the container's listener already
// receives the subject as its own first parameter, so a payload that happens to
// carry an agent field cannot override it — the fusion is structural.

///|
/// One emit-mode agent notification. Source: the `@mode emit` members of
/// `runtime-types.ts:245-395`.
pub(all) enum AgentNotification {
  /// An agent left the registry. Source: `:270`.
  Disposed
  /// Agent status changed (`idle` ⇄ `running`). Source: `:280`.
  Status(AgentStatus)
  /// One message entered the live inbox. Source: `:288`.
  InboxInserted(@llm.Message)
  /// One message left the inbox inside its open turn. Source: `:299`.
  InboxClaimed(@llm.Message, Int)
  /// One message was discarded from the live inbox. Source: `:307`.
  InboxDiscarded(@llm.Message)
  /// Process-local assistant-stream publication. Source: `:363`.
  AssistantStream(AssistantStreamFrame)
  /// A step or turn errored. Source: `:393`.
  Error(Int, Int, String)
} derive(Eq, Debug)

///|
/// The event name one notification dispatches under.
/// Source: the `Events` member each arm is declared by.
pub fn AgentNotification::event_name(self : AgentNotification) -> String {
  match self {
    Disposed => "agent/disposed"
    Status(_) => "agent/status"
    InboxInserted(_) => "agent/inbox/inserted"
    InboxClaimed(_, _) => "agent/inbox/claimed"
    InboxDiscarded(_) => "agent/inbox/discarded"
    AssistantStream(_) => "agent/assistant-stream"
    Error(_, _, _) => "agent/error"
  }
}

///|
/// One serial-mode agent event: dispatched in registration order, each listener
/// awaited before the next, and the first failure stops the chain and is
/// reported to the dispatcher.
/// Source: the `@mode serial` members of `runtime-types.ts:245-395`.
pub(all) enum AgentSerialEvent {
  /// An entered agent is ready for per-agent initialization. Source: `:261`.
  Created(SessionStartSource)
  /// The turn is about to close: the model owes no response.
  /// Source: `:381` — payload `{ agent, turn, signal }`. The agent is the
  /// dispatch subject (the carrier already binds it), so only the turn and the
  /// signal are carried — the same split `PreStepPayload`, `RequestPayload`
  /// and `RequestErrorPayload` take for their own `signal`.
  TurnStopping(Int, CancelSignal)
} derive(Debug)

///|
/// Serial events compare by their durable payload. `TurnStopping`'s signal is a
/// mutable cell with no identity to compare, and two events that differ only in
/// it name the same boundary, so the turn is the whole comparison.
pub impl Eq for AgentSerialEvent with fn equal(self, other) {
  match (self, other) {
    (Created(left), Created(right)) => left == right
    (TurnStopping(left, _), TurnStopping(right, _)) => left == right
    _ => false
  }
}

///|
/// The event name one serial event dispatches under.
pub fn AgentSerialEvent::event_name(self : AgentSerialEvent) -> String {
  match self {
    Created(_) => "agent/created"
    TurnStopping(_, _) => "agent/turn-stopping"
  }
}

///|
/// One registered listener of a non-waterfall agent event.
/// Source: `events.ts:120-123` `Hook` (owner and global flag), plus the id the
/// port registers and disposes by, since MoonBit cannot compare closures.
priv struct AgentHook[V, P] {
  id : Int
  owner : @cordis.Context[V]
  global : Bool
  callback : (Agent[V], P) -> Result[Unit, String]
}

///|
/// A container for one dispatch-mode half of the agent event family: the
/// `emit`-mode notifications and the `serial`-mode events share this shape, and
/// differ only in which dispatch entry point a caller uses.
/// Source: `events.ts:131-319` `EventsService` for the registration and
/// filtering machinery; the containment policy is `dispatch.ts:120-137`.
pub struct AgentEventBus[V, P] {
  priv hooks : Array[AgentHook[V, P]]
  priv mut next_id : Int
  priv mut warning_sink : (String) -> Unit
}

///|
/// Create an empty container whose contained failures are discarded.
pub fn[V, P] AgentEventBus::new() -> AgentEventBus[V, P] {
  { hooks: [], next_id: 0, warning_sink: fn(_message) { () }, }
}

///|
/// Route contained failures to a sink — the port's `ctx.logger.warn`
/// (`dispatch.ts:132`). The default discards them; a host that wants the
/// diagnostics installs one.
pub fn[V, P] AgentEventBus::set_warning_sink(
  self : AgentEventBus[V, P],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink = sink
}

///|
/// Register a listener. `owner` is the context the registration belongs to; it
/// is consulted only when a dispatch passes a carrier's filter.
/// Source: `events.ts:288-302` `on`, with the `{ prepend, global }` options the
/// agent dispatch sites pass.
pub fn[V, P] AgentEventBus::on(
  self : AgentEventBus[V, P],
  listener : (Agent[V], P) -> Result[Unit, String],
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  let id = self.next_id
  self.next_id = id + 1
  let hook : AgentHook[V, P] = { id, owner, global, callback: listener, }
  if prepend {
    self.hooks.insert(0, hook)
  } else {
    self.hooks.push(hook)
  }
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.hooks.remove(found)
      true
    }
  }
}

///|
/// Whether a listener owned by `hook_owner` may observe a dispatch through
/// `carrier`. Source: `events.ts:165-175` — `global` hooks bypass the filter,
/// and the filter is the carrier's own admission predicate
/// (`scope/scope.mbt:304`).
fn[V] admits(
  carrier : @scope.ScopeCarrier[V],
  hook_owner : @cordis.Context[V],
  hook_global : Bool,
) -> Bool {
  if hook_global {
    true
  } else {
    carrier.admits(hook_owner)
  }
}

///|
/// Fire-and-forget dispatch. Every visible listener is invoked, and a listener
/// that returns `Err` neither vetoes lifecycle progress nor starves a later
/// observer: the failure goes to the warning sink and the loop continues.
/// Source: `dispatch.ts:120-137` `emit`.
pub fn[V, P] AgentEventBus::notify(
  self : AgentEventBus[V, P],
  name : String,
  carrier : @scope.ScopeCarrier[V],
  agent : Agent[V],
  payload : P,
  warning? : (String, String) -> String,
) -> Unit {
  let describe = match warning {
    // The generic dispatcher's diagnostic — `agentEvents.emit` in TS.
    None =>
      fn(name : String, message : String) {
        "agent event \"" + name + "\" listener failed: " + message
      }
    // A caller with its own diagnostic, such as the registry's paired
    // disposal (`index.ts:516`, whose TS text names the agent, not the event).
    Some(describe) => describe
  }
  for hook in self.hooks {
    if admits(carrier, hook.owner, hook.global) {
      match (hook.callback)(agent, payload) {
        Err(message) => (self.warning_sink)(describe(name, message))
        Ok(_) => ()
      }
    }
  }
}

///|
/// Awaited in-order dispatch: listeners run in registration order, each to
/// completion before the next, and the first `Err` is returned and stops the
/// chain.
/// Source: `dispatch.ts:138-142` `serial` together with the cordis serial mode
/// (`events.ts:204-209`), which the port's synchronous kernel already runs as
/// this same loop (`cordis/events.mbt:309-316`).
///
/// No `name` parameter, unlike `notify`: a serial listener's failure carries its
/// own message to the dispatcher rather than being contained here, so there is
/// no diagnostic for this container to label.
pub fn[V, P] AgentEventBus::await_serial(
  self : AgentEventBus[V, P],
  carrier : @scope.ScopeCarrier[V],
  agent : Agent[V],
  payload : P,
) -> Result[Unit, String] {
  for hook in self.hooks {
    if admits(carrier, hook.owner, hook.global) {
      match (hook.callback)(agent, payload) {
        Err(message) => return Err(message)
        Ok(_) => ()
      }
    }
  }
  Ok(())
}

///|
/// One registered listener of an agent waterfall event.
/// Source: `events.ts:120-123` `Hook` plus the `next` continuation a waterfall
/// listener receives (`events.ts:234-243`).
priv struct AgentWaterfallHook[V, P, R] {
  id : Int
  owner : @cordis.Context[V]
  global : Bool
  callback : (Agent[V], P, () -> R) -> R
}

///|
/// Around-middleware dispatch for one agent waterfall event, composed around a
/// caller-supplied continuation.
/// Source: `dispatch.ts:143-147` `waterfall` and the cordis waterfall mode
/// (`events.ts:234-243`). Every listener receives the same stateful `next`,
/// which hands out the next registration and falls back to the caller's
/// continuation once they are exhausted; a listener that returns without calling
/// it short-circuits the rest, and the outermost return is the result.
///
/// `P` is the event's payload, minus the injected agent subject. `R` is the
/// event's result: `PreStepDecision`, `LlmCallConfig`, or
/// `RequestErrorAction?`.
pub struct AgentWaterfall[V, P, R] {
  priv hooks : Array[AgentWaterfallHook[V, P, R]]
  priv mut next_id : Int
}

///|
/// Create an empty waterfall.
pub fn[V, P, R] AgentWaterfall::new() -> AgentWaterfall[V, P, R] {
  { hooks: [], next_id: 0, }
}

///|
/// Register a listener. `prepend` is the option `installModelSelection` passes
/// to claim the nearest step boundary before any provider-level listener
/// (`model-selection.ts:120`).
/// Source: `events.ts:288-302` `on`.
pub fn[V, P, R] AgentWaterfall::on(
  self : AgentWaterfall[V, P, R],
  listener : (Agent[V], P, () -> R) -> R,
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  let id = self.next_id
  self.next_id = id + 1
  let hook : AgentWaterfallHook[V, P, R] = {
    id,
    owner,
    global,
    callback: listener,
  }
  if prepend {
    self.hooks.insert(0, hook)
  } else {
    self.hooks.push(hook)
  }
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.hooks.remove(found)
      true
    }
  }
}

///|
/// Dispatch one waterfall event under a scope carrier.
/// Source: `dispatch.ts:143-147`. The carrier decides both the routing (which
/// listeners run) and, through `check_scoped_dispatch`, that the dispatch is
/// declared: every member of this family names its routing subject, so a
/// carrier keyed to a different scope than the arguments name is a dispatch bug
/// rather than a silent miss.
pub fn[V, P, R] AgentWaterfall::dispatch(
  self : AgentWaterfall[V, P, R],
  event_name : String,
  carrier : @scope.ScopeCarrier[V],
  agent : Agent[V],
  payload : P,
  default : () -> R,
) -> Result[R, String] {
  match
    @scope.check_scoped_dispatch(
      event_name,
      @scope.DispatchReceiver::of(Some(carrier)),
      @scope.scope_of(agent.ctx()),
    ) {
    Err(error) => return Err(scoped_dispatch_message(error))
    Ok(_) => ()
  }
  let hooks : Array[AgentWaterfallHook[V, P, R]] = []
  for hook in self.hooks {
    if admits(carrier, hook.owner, hook.global) {
      hooks.push(hook)
    }
  }
  let mut index = 0
  // `cell` holds `chain` so the closure can pass itself as the listeners' next.
  let cell : Array[() -> R] = []
  let chain = fn() -> R {
    let current = index
    index = current + 1
    match hooks.get(current) {
      Some(hook) => (hook.callback)(agent, payload, cell[0])
      None => default()
    }
  }
  cell.push(chain)
  Ok(chain())
}

///|
/// Payload of the `agent/pre-step` waterfall.
/// Source: `runtime-types.ts:320` — the payload minus the injected `agent`.
pub(all) struct PreStepPayload {
  /// The turn that will own the step.
  turn : Int
  /// The step proposed by the loop.
  step : Int
  /// Messages removed from the inbox for this step.
  messages : Array[@llm.Message]
  /// The current turn's cancellation signal.
  signal : CancelSignal
  /// Captured step selection, retained across retries; omitted effort uses
  /// adapter defaults. Source: `runtime-types.ts:320` `payload.modelSelection`.
  model_selection : ModelSelection
}

///|
/// Payload of the `agent/request` waterfall.
/// Source: `runtime-types.ts:337`.
pub(all) struct RequestPayload {
  /// The open turn number.
  turn : Int
  /// The step whose request this is.
  step : Int
  /// The current turn's explicit abort signal.
  signal : CancelSignal
}

///|
/// Payload of the `agent/request-error` waterfall.
/// Source: `runtime-types.ts:353`.
pub(all) struct RequestErrorPayload {
  /// The turn containing the failed request.
  turn : Int
  /// The step containing the failed request attempt.
  step : Int
  /// The provider selected for the failed request.
  provider : String
  /// Serializable facts normalized at the final adapter boundary.
  failure : @llm.LlmFailure
  /// The policy of the adapter registration that served the failed request.
  ///
  /// TS types this `ResolvedRetryPolicy | undefined`, from the retry-policy
  /// module that belongs to the unported llm-streaming subsystem. The slot is
  /// kept — a listener must be able to tell "no policy" from "a policy it
  /// cannot read" — and typed as opaque JSON until that module lands.
  retry_policy : Json?
  /// The turn abort signal.
  signal : CancelSignal
}

///|
/// Describe a rejected scoped dispatch.
/// Source: `packages/core/scope/src/invariant.ts:18-31` — the two `fail(...)`
/// texts, each naming the event it rejected.
fn scoped_dispatch_message(error : @scope.ScopedDispatchError) -> String {
  match error {
    MissingCarrier(event) =>
      "\"" +
      event +
      "\" is a scope-filtered event but was dispatched without a scope carrier — " +
      "pass scopeTarget(base, subject) as the dispatch thisArg"
    SubjectMismatch(event) =>
      "\"" +
      event +
      "\" was dispatched with a scope carrier keyed to a DIFFERENT subject than its arguments name — " +
      "the carrier key and the event's subject must be the same object"
  }
}
