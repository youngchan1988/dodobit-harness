// Public agent vocabulary: the live `Agent` handle's configuration, lifecycle
// state, and driver seams.
//
// Ported from deepseek-harness `packages/core/agent/src/runtime-types.ts`
// (395 lines) and `packages/core/agent/src/types.ts` (95 lines).
//
// # Deviations from the TS source, all deliberate
//
// **The agent package is generic over the host's service value type.** TS keeps
// every service on the `Context`'s `any`-typed reflect store and reaches
// `agent.ctx` as a `Context`. The port's `Context[V]` is typed by the host's
// value vocabulary (`cordis/service.mbt:25`), so `Agent[V]` carries the same
// parameter, exactly as `SystemPrompt[V]` does
// (`system-prompt/system_prompt.mbt:125`).
//
// **Declaration merging is gone; the port declares the vocabulary where the
// closed enum lives.** `runtime-types.ts:163-243` reopens the `Agent` interface
// with `options`/`session`/`inbox`/`status`/`ctx`/`cancel`/`whenIdle`/
// `runMaintenance`/`send`/`followup`/`steer`/`inject`; `types.ts:80-95` reopens
// `SessionEventMap` with `agent/inbox/spliced`. A MoonBit struct and a MoonBit
// enum are both closed, so the live capabilities are the `Agent` struct's own
// fields (`agent/agent.mbt`) and the splice event is declared at
// `SessionEventData` (`session/types.mbt`), re-exported here.
//
// **`AbortSignal` is `CancelSignal`.** The synchronous port has no scheduler to
// interrupt, but the *contract* the signal carries — one cooperative
// cancellation flag shared by the turn's callbacks — is real and is what
// `installModelSelection` reads (`model-selection.ts:112`). `CancelSignal`
// below is that flag; the `addEventListener`/`reason` surface has no port.
//
// **`whenIdle()` and `runMaintenance()` lose their Promise.** TS returns a
// Promise that settles when the driver quiesces. With no asynchronous driver
// there is nothing to await, so `AgentDriver.when_idle` is the identity and
// `run_maintenance` runs its task to completion synchronously. See the
// `AgentDriver` declaration for the exact statement of each degradation.
//
// **`Inbox` is a capability record, not an interface.** TS declares an
// interface whose storage belongs to the driver. `Agent[V]` is a value every
// host constructs, so the driver's eight operations are function-valued fields
// of one record, and `Inbox::empty()` is the stub a test double reaches for.
// The two live lists are *functions* rather than TS's readonly properties,
// because a property read on a ported struct would freeze a snapshot that goes
// stale the moment the driver claims a message.
//
// **The turn archive admission is not ported (0.2.1-rc.2).** Upstream's new
// `archive-admission.ts` `installTurnArchiveAdmission` answers the Workspace
// registry's `workspace/session-activity` waterfall and `workspace/session-stop`
// fan-out so archiving a Session hides or cancels the turn its own Agent is
// inside. Three facts keep it out of the port: the Workspace registry
// (`@deepseek-ai/dsh-workspace`) is an unported companion service and owns both
// events; the port's Cordis event surface (`cordis/events.mbt`) hosts no
// waterfall middleware (an `async ({ sessionId }, next)` interceptor), so
// neither listener shape exists to install; and the port's agent registry
// registers no bus middleware of its own — the lookup-by-session-id the
// installer needs is the typert registration this package already does not
// port (see `registry.mbt`). The upstream `archive-admission.spec.ts` is that
// Workspace wiring's only test and is not ported here.
//
// **The `SessionActivityKindMap` augmentation is Workspace-owned (0.2.1-rc.2).**
// `types.ts` merges the `turn: true` activity family into
// `@deepseek-ai/dsh-workspace/types` so the archive admission above can report
// it. The port declares no workspace activity vocabulary — the merge target is
// not a delivered package — so there is nothing to augment, and with the
// admission unported the family has no reader either.

///|
/// Merge-extensible agent creation options. Persona belongs to system-prompt
/// sections. Source: `runtime-types.ts:26-35` `AgentOptions`.
pub(all) struct AgentOptions {
  /// Provider route (must have a registered adapter at call time).
  provider : String?
  /// Model id interpreted by the selected provider adapter.
  model : String?
  /// Adapter-owned reasoning effort for the selected provider/model route.
  reasoning_effort : @llm.ReasoningEffortId?
  /// Maximum output tokens for each conversation-model request.
  max_tokens : Int?
} derive(Eq, Debug)

///|
/// No per-agent options — the shape a caller that supplies none gets.
/// Source: `runtime-types.ts:26` — every field is optional, so `{}` is valid.
pub fn AgentOptions::none() -> AgentOptions {
  { provider: None, model: None, reasoning_effort: None, max_tokens: None, }
}

///|
/// Options for `Agent::cancel`. Source: `runtime-types.ts:38-45`.
pub(all) struct CancelOptions {
  /// Preserve queued and steering inbox items instead of discarding them. The
  /// active turn is still aborted, but un-started and pending work survives for
  /// a later turn and no canceled inbox splice is logged.
  keep_inbox : Bool
} derive(Eq, Debug)

///|
/// The default cancellation: pending work is discarded with the turn.
/// Source: `runtime-types.ts:38` — the TS parameter is optional and the
/// absent case discards.
pub fn CancelOptions::discard_inbox() -> CancelOptions {
  { keep_inbox: false, }
}

///|
/// An agent's lifecycle state, emitted on every transition as `agent/status`:
/// `idle` means no driver is active; `running` begins when waking input starts
/// cancellable pre-step processing and lasts while the driver drains, closes,
/// or checkpoints turns. Disposal removes the agent from its registry; it is
/// not a third observable status. Source: `runtime-types.ts:109`.
pub(all) enum AgentStatus {
  Idle
  Running
} derive(Eq, Debug)

///|
/// The wire spelling of one lifecycle state — the `'idle' | 'running'` union
/// the TS field is declared as. Source: `runtime-types.ts:109`.
pub fn AgentStatus::label(self : AgentStatus) -> String {
  match self {
    Idle => "idle"
    Running => "running"
  }
}

///|
/// Why a session lifecycle began; seeded creates are `startup`, while persisted
/// loads are `resume`. Source: `runtime-types.ts:125`.
pub(all) enum SessionStartSource {
  Startup
  Resume
  Clear
  Compact
} derive(Eq, Debug)

///|
/// The admitted step of an `agent/pre-step` decision.
/// Source: `runtime-types.ts:114-119` — the `kind: 'enter'` arm.
pub(all) struct EnterStep {
  /// Messages admitted to this step, in order.
  messages : Array[@llm.Message]
  /// Begin a distinct model-message series before this step's admitted messages.
  starts_request_series : Bool
} derive(Eq, Debug)

///|
/// Whether and with which messages the loop enters a proposed step.
/// Source: `runtime-types.ts:112-119` `PreStepDecision`.
pub(all) enum PreStepDecision {
  /// The step is rejected; the claimed messages end at the inbox boundary.
  Reject
  /// The step runs over exactly these messages.
  Enter(EnterStep)
} derive(Eq, Debug)

///|
/// Action returned by a listener that owns model-request recovery.
/// Source: `runtime-types.ts:122` — `{ kind: 'retry' } | undefined`, where the
/// absent case leaves the failure terminal. `None` is that absent case.
pub(all) enum RequestErrorAction {
  Retry
} derive(Eq, Debug)

///|
/// One cooperative cancellation flag shared by a turn's callbacks.
/// Source: `runtime-types.ts` — the several `AbortSignal` fields. The port
/// keeps the observable contract (`signal.aborted`) and drops the event
/// subscription surface, which has no synchronous consumer.
pub struct CancelSignal {
  priv aborted : Ref[Bool]
} derive(Debug)

///|
/// A fresh, un-aborted signal.
pub fn CancelSignal::new() -> CancelSignal {
  { aborted: { val: false, }, }
}

///|
/// Abort the signal. Idempotent, as `AbortController.abort()` is.
pub fn CancelSignal::abort(self : CancelSignal) -> Unit {
  self.aborted.val = true
}

///|
/// Whether the signal has been aborted.
/// Source: `model-selection.ts:112` `signal.aborted`.
pub fn CancelSignal::is_aborted(self : CancelSignal) -> Bool {
  self.aborted.val
}

///|
/// The durable settlement one assistant-stream attempt reached.
/// Source: `runtime-types.ts:154-160`.
pub(all) enum StreamOutcome {
  /// A durable settlement was committed before this notification.
  Committed(CommittedEventType, @session.SessionSeq)
  /// The attempt was abandoned with no committed record.
  Abandoned
} derive(Eq, Debug)

///|
/// The two durable events an assistant stream settles into.
/// Source: `runtime-types.ts:157` — `'assistant/message' | 'assistant/attempt'`.
pub(all) enum CommittedEventType {
  AssistantMessage
  AssistantAttempt
} derive(Eq, Debug)

///|
/// One process-local live assistant streaming publication.
/// Source: `runtime-types.ts:128-161` `AssistantStreamFrame` — the three arms
/// are `Start`/`Chunk`/`End` with the same fields in the same order.
pub(all) enum AssistantStreamFrame {
  Start(StreamStartFrame)
  Chunk(StreamChunkFrame)
  End(StreamEndFrame)
} derive(Eq, Debug)

///|
/// Source: `runtime-types.ts:129-136` — the `type: 'start'` frame.
pub(all) struct StreamStartFrame {
  attempt_id : @llm.LlmAttemptId
  /// Monotone within one attached Agent lifecycle; replacement restarts at 1.
  revision : Int
  turn : Int
  step : Int
} derive(Eq, Debug)

///|
/// Source: `runtime-types.ts:137-146` — the `type: 'chunk'` frame.
pub(all) struct StreamChunkFrame {
  attempt_id : @llm.LlmAttemptId
  revision : Int
  /// Dense zero-based position within the attempt.
  index : Int
  /// Safe-integer timestamp reused by the durable embedded stream.
  time : Int64
  chunk : @llm.StreamChunk
} derive(Eq, Debug)

///|
/// Source: `runtime-types.ts:147-161` — the `type: 'end'` frame.
pub(all) struct StreamEndFrame {
  attempt_id : @llm.LlmAttemptId
  revision : Int
  /// Number of chunk frames emitted by this attempt.
  index : Int
  outcome : StreamOutcome
} derive(Eq, Debug)

///|
/// The latest step boundary (`step/start` or `step/end`) and its seq.
/// Source: `types.ts:75` — the inline object of `TurnBoundaryProjection`.
pub(all) enum StepBoundaryKind {
  BoundaryStart
  BoundaryEnd
} derive(Eq, Debug)

///|
/// Source: `types.ts:75`.
pub(all) struct StepBoundary {
  kind : StepBoundaryKind
  seq : @session.SessionSeq
} derive(Eq, Debug)

///|
/// Turn and step boundaries folded from one agent session log.
///
/// Reader contract: rc.3's agent package owns the definition and the registry
/// exposes the install point (`AgentRegistry::install_turn_boundary`), but the
/// host must call it — the port's constructors never register. An un-installed
/// registry reports the key absent, and without agent-loop no turn events exist,
/// so readers treat an absent key as "no open turn / no boundaries" — capability
/// absence, not a corrupt state. A reader whose behavior has no safe fallback
/// for that absence (the step-open decision, for example) may fail loud instead.
/// Source: `types.ts:69-78` `TurnBoundaryProjection`.
pub(all) struct TurnBoundaryProjection {
  /// Seq of the open turn's `turn/start`, or `None` between turns.
  open_turn_start_seq : @session.OptionalSessionSeq
  /// Seq of the latest `step/start` event, or `None` before the first step.
  last_step_start_seq : @session.OptionalSessionSeq
  /// The latest step boundary and its seq, or `None` before the first one.
  last_step_boundary : StepBoundary?
  /// Turn number of the latest `turn/start`; 0 before the first turn.
  last_turn : Int
} derive(Eq, Debug)

///|
/// Complete pending Inbox value reconstructed from durable splices.
/// Source: `types.ts:33-36` `InboxState`.
pub(all) struct InboxState {
  next_turn : Array[@llm.Message]
  next_step : Array[@llm.Message]
} derive(Eq, Debug)

///|
/// Wire-JSON pending Inbox value. Each message round-trips the session log
/// losslessly, but the fold state's full `UserMessage` type cannot cross a
/// remote boundary (its source union carries an unmodelled replay field), so
/// the typed projection table keeps this JSON-safe form.
/// Source: `types.ts:44-47` `InboxWireState`.
pub(all) struct InboxWireState {
  next_turn : Array[Json]
  next_step : Array[Json]
} derive(Eq, Debug)

///|
/// One of the two ordered pending-message lists owned by an agent.
/// Source: `types.ts:30` `InboxTarget` — declared at the session event it names
/// (see `agent/inbox/spliced` in `session/types.mbt`) and re-exported here.
pub type InboxTarget = @session.InboxTarget

///|
/// Payload of the `agent/inbox/spliced` session event.
/// Source: `types.ts:87-94`.
pub type InboxSplicedData = @session.InboxSplicedData

///|
/// The wire spelling of one pending list. The method is `@session`'s
/// (`session/types.mbt:616`), reached through the alias above — a package
/// cannot declare an inherent method on a foreign type.
/// Source: `types.ts:33-35` — the payload field names of `InboxState`.
pub fn inbox_target_label(target : InboxTarget) -> String {
  target.label()
}

///|
/// Agent-owned access to pending work; concrete storage belongs to the driver.
/// Source: `runtime-types.ts:48-100` `Inbox`.
///
/// The two live lists are functions rather than properties: TS reads
/// `inbox.nextTurn` on each access, and a ported struct field would hand out the
/// list as it was when the record was built.
///
/// **Every operation may raise.** TS's `Inbox` members return promises that
/// reject: the durable splice write is a session append (`inbox.ts:60-118`), so
/// a refused append leaves the pending lists untouched and surfaces to the
/// caller. The record typed them as total because this stage had no driver to
/// bind; the loop's `ReactLoopInbox` facade (`agent-loop/inbox.mbt`) is that
/// driver and does raise, so the fields carry `raise` — the binding stage 11
/// handed to stage 12. A host composing an `Inbox` from non-raising operations
/// is unaffected: a total function is a `raise`-ing one.
pub(all) struct Inbox {
  /// Prompts awaiting individual turns.
  next_turn : () -> Array[@llm.Message] raise
  /// Input awaiting the next step boundary.
  next_step : () -> Array[@llm.Message] raise
  /// Durably cancel all pending input, clearing next-step before next-turn.
  clear : () -> Unit raise
  /// Append one message to a pending list.
  append : (InboxTarget, @llm.Message) -> Unit raise
  /// Prepend one message to a pending list.
  prepend : (InboxTarget, @llm.Message) -> Unit raise
  /// Replace one pending message in place; reports whether it was still pending.
  replace : (@llm.MessageId, @llm.Message) -> Bool raise
  /// Remove one pending message; reports whether it was still pending.
  remove : (@llm.MessageId) -> Bool raise
  /// Apply standard splice semantics and durably record the normalized result,
  /// returning the removed messages.
  splice : (InboxTarget, Int, Int, Array[@llm.Message]) -> Array[@llm.Message] raise
}

///|
/// Build one inbox capability record from the driver's eight operations.
/// Source: `runtime-types.ts:48-100`.
pub fn Inbox::new(
  next_turn~ : () -> Array[@llm.Message] raise,
  next_step~ : () -> Array[@llm.Message] raise,
  clear~ : () -> Unit raise,
  append~ : (InboxTarget, @llm.Message) -> Unit raise,
  prepend~ : (InboxTarget, @llm.Message) -> Unit raise,
  replace~ : (@llm.MessageId, @llm.Message) -> Bool raise,
  remove~ : (@llm.MessageId) -> Bool raise,
  splice~ : (InboxTarget, Int, Int, Array[@llm.Message]) -> Array[@llm.Message] raise,
) -> Inbox {
  { next_turn, next_step, clear, append, prepend, replace, remove, splice, }
}

///|
/// Prompts awaiting individual turns. Source: `runtime-types.ts:49`.
pub fn Inbox::next_turn(self : Inbox) -> Array[@llm.Message] raise {
  (self.next_turn)()
}

///|
/// Input awaiting the next step boundary. Source: `runtime-types.ts:51`.
pub fn Inbox::next_step(self : Inbox) -> Array[@llm.Message] raise {
  (self.next_step)()
}

///|
/// Durably cancel all pending input, clearing next-step before next-turn.
/// Source: `runtime-types.ts:54`.
pub fn Inbox::clear(self : Inbox) -> Unit raise {
  (self.clear)()
}

///|
/// Append one message to a pending list. Source: `runtime-types.ts:62`.
pub fn Inbox::append(
  self : Inbox,
  target : InboxTarget,
  message : @llm.Message,
) -> Unit raise {
  (self.append)(target, message)
}

///|
/// Prepend one message to a pending list. Source: `runtime-types.ts:69`.
pub fn Inbox::prepend(
  self : Inbox,
  target : InboxTarget,
  message : @llm.Message,
) -> Unit raise {
  (self.prepend)(target, message)
}

///|
/// Replace one pending message in place, reporting whether it was still
/// pending. Source: `runtime-types.ts:77`.
pub fn Inbox::replace(
  self : Inbox,
  message_id : @llm.MessageId,
  new_message : @llm.Message,
) -> Bool raise {
  (self.replace)(message_id, new_message)
}

///|
/// Remove one pending message, reporting whether it was still pending.
/// Source: `runtime-types.ts:84`.
pub fn Inbox::remove(self : Inbox, message_id : @llm.MessageId) -> Bool raise {
  (self.remove)(message_id)
}

///|
/// Apply standard splice semantics and durably record the normalized result.
/// Source: `runtime-types.ts:94-99`.
pub fn Inbox::splice(
  self : Inbox,
  target : InboxTarget,
  start : Int,
  delete_count : Int,
  inserted : Array[@llm.Message],
) -> Array[@llm.Message] raise {
  (self.splice)(target, start, delete_count, inserted)
}

///|
/// An inbox that owns nothing: both lists are always empty and every mutation
/// is refused.
///
/// The TS test double supplies `{ nextTurn: [], nextStep: [] }` and leaves the
/// operations to the driver (`agent.spec.ts:24-27`). This is that double, for
/// a host composing an agent whose driver has not been attached yet.
pub fn Inbox::empty() -> Inbox {
  {
    next_turn: fn() { [] },
    next_step: fn() { [] },
    clear: fn() { () },
    append: fn(_target, _message) { () },
    prepend: fn(_target, _message) { () },
    replace: fn(_id, _message) { false },
    remove: fn(_id) { false },
    splice: fn(_target, _start, _delete_count, _inserted) { [] },
  }
}

///|
/// The driver operations one live agent exposes, as the capability record the
/// driver attaches to `Agent`.
/// Source: `runtime-types.ts:183-241` — the `Agent` interface's method members.
///
/// **`when_idle` is the identity.** TS resolves a Promise once the whole-agent
/// activity quiesces. A synchronous driver has already quiesced by the time it
/// returns, so there is no state to await and the port says so by doing
/// nothing; this is a degradation of the *timing* contract, not a stub that
/// pretends a wait happened.
///
/// **`run_maintenance` runs its task synchronously.** TS returns a Promise that
/// settles with the task, and rejects synchronously when turn-driving or
/// another maintenance task already owns the agent. The port's task is a
/// synchronous thunk, so ownership rejection has no caller to report to and is
/// left to the driver (`agent-loop`, stage 10); what this record guarantees is
/// that the task ran to completion before the call returned.
///
/// **`cancel`/`send`/`followup`/`steer`/`inject` are driver-owned.** Their
/// behaviour is defined by the loop (inbox boundaries, turn opening, step
/// claims), which is not part of this stage. `AgentDriver::unattached()` routes
/// them to `Inbox`-less no-ops so a host can compose an agent before its driver
/// exists, without the package claiming behaviour it does not implement.
///
/// **Every operation may raise**, for the same reason the `Inbox` fields do:
/// the driver these route to is `ReactLoopAgent`, whose `cancel`/`send`/
/// `followup`/`steer`/`inject`/`run_maintenance` all raise, and the loop
/// latches that failure onto the caller rather than dropping it. A host whose
/// driver is total is unaffected.
pub(all) struct AgentDriver {
  /// Abort the active turn — unless `keepInbox` preserves pending work.
  cancel : (@session.AgentCancelCause, CancelOptions) -> Unit raise
  /// Resolve once no active driver or maintenance task remains.
  when_idle : () -> Unit raise
  /// Run one non-turn maintenance task to completion.
  run_maintenance : (() -> Unit raise) -> Unit raise
  /// Route identified input to an inbox boundary and optionally wake the driver.
  send : (@llm.Message, InboxTarget, Bool) -> Unit raise
  /// Queue an ordinary follow-up turn and wake the driver.
  followup : (@llm.Message) -> Unit raise
  /// Submit steering for the nearest step.
  steer : (@llm.Message) -> Unit raise
  /// Queue model-facing context for the next pre-step without waking.
  inject : (@llm.Message) -> Unit raise
}

///|
/// The driver record of an agent whose loop is not attached: quiescence holds,
/// maintenance runs inline, and the five action methods do nothing.
/// See the `AgentDriver` declaration for why each entry degrades the way it
/// does rather than throwing.
pub fn AgentDriver::unattached() -> AgentDriver {
  {
    cancel: fn(_cause, _options) { () },
    when_idle: fn() { () },
    run_maintenance: fn(task) raise { task() },
    send: fn(_message, _target, _wakeup) { () },
    followup: fn(_message) { () },
    steer: fn(_message) { () },
    inject: fn(_message) { () },
  }
}
