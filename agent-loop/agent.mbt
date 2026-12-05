// Default Agent driver over queued turns and step-boundary input. Every request
// is derived from the session log.
//
// Ported from deepseek-harness `packages/core/agent-loop/src/agent.ts`
// (620 lines), the `ReactLoopAgent` class.
//
// # Deviations from the TS source, all deliberate
//
// **The LLM service is a host-supplied seam.** `:391` dispatches through
// `this.loopCtx.llm.stream(request)` and `:542` resolves the config through
// `this.loopCtx.llm.prepareCall(config, signal)`. The `llm-streaming` subsystem
// — adapters, retry policy, `GenerateOptions`, `PreparedLlmCall`, `LlmError` —
// appears in NO stage of this chain: stage 1 took the `packages/llm/llm`
// vocabulary subset only and says so in its delivery note. `LlmSeam` below is
// the port's stand-in.
//
// **What `LoopRequest` drops, and why the two seam halves differ.** The struct
// is the subset of `GenerateOptions` (`index.ts:455-485`) a loop-built request
// actually sets — the route, the four optional config fields, `messages`, and
// `tools`. TS's request literal (`:611-617`) also carries `sessionId` and
// `signal`, and the two drops are not the same kind of thing:
//
// - `sessionId` is recovered structurally. The port's loop always drives one
//   `Session`, which every caller of `ReactLoopAgent` already holds, so the
//   request does not need to name it.
// - `signal` on **`prepareCall` is faithful**. `LlmSeam::prepare_call` takes
//   the `@agent.CancelSignal` the driver passes at `:542`, so the resolution
//   half sees cancellation exactly as TS does.
// - `configure` on **`prepareCall` is carried, not applied here.**
//   `LlmSeam::prepare_call` takes the `ConfigureCall?` `index.ts:958` declares,
//   because the port's seam *is* the runtime surface and a host cannot be
//   handed a control hook it has no way to receive. The driver itself passes
//   `None` at its one `prepare_call` site, matching `agent.ts:604`, which names
//   no callback: per-turn configuration is not a loop feature. The seam doc
//   states the contract a host owes when it does pass `Some`.
// - `signal` on **`stream` is a real degradation, and it is stated here rather
//   than implied**. TS hands the adapter the request object itself, whose
//   `signal` (`:611-617`) lets it abandon an in-flight request when the turn is
//   cancelled. `LlmSeam::stream` answers a whole request with a whole chunk
//   array, so there is no in-flight request for a signal to reach: an adapter
//   that would have stopped mid-stream runs to completion. The driver still
//   checks the signal immediately before and after the call (`signal_check`),
//   so cancellation is observed at the call's boundaries — which is what makes
//   the interruptible-*stream* cases unportable, not what makes cancellation
//   unobservable.
//
// `markAgentLoopRequest` has no port either: it stamps the request object so
// the runtime's reconstruction invariant can recognize a loop-built one, and
// that invariant belongs to the unported runtime.
//
// **The phase union is a tagged record.** `:41-49` declares three arms whose
// fields differ. A MoonBit enum cannot carry `mut` fields, and the driver
// rebinds `phase.turn` / `phase.step` / `phase.wakeRequested` in place
// (`:283`, `:304`, `:348`), so `Phase` is one record with a kind tag and the
// union of the arms' fields; the fields an arm does not use are inert for its
// lifetime. The record sits behind a `Ref` so the closures the step builds —
// the revision allocator and the frame publisher — observe the same cell the
// driver mutates.
//
// **The lifetime signal is the driver's own `CancelSignal`.** TS fuses the
// caller's creation signal, owner unload, and factory teardown into one
// `AbortController` (`:559-567`) and hands `abort.signal` to the driver; the
// fused abort makes `wakeDriver` ignore every late wake (`:233`). The port's
// creation signal is dropped (`agent/agent.mbt` header), so the driver owns a
// `CancelSignal` that its disposal entry (`end_lifetime`) aborts before
// `cancel`, and `wake_driver` short-circuits on it. That is the same
// late-wake guard from the one remaining owner.
//
// **System prompts are admitted, not projected.** 0.2.3-alpha.2
// (`101f26de4e`) deletes `SystemPromptProjection`: `step` appends
// `assembly.system_updates(!firstAttempt)` without yielding before each
// attempt, and a retry keeps only the rebuild compaction requires. Stage 4's
// `PromptAssembly::system_updates` is that seam; the assembly must carry its
// Session, which `assemble_context_for` now does.
//
// **The driver is synchronous, so the promises collapse.** `:199-208` starts
// the driver and hands its promise to `activityDone`; `whenIdle` (`:211-216`)
// waits for that promise to stop changing; `runMaintenance` (`:157-178`)
// returns the job's promise. With no asynchronous boundary there is nothing to
// wait for: `wake_driver` runs `kick` to completion before returning,
// `when_idle` is the identity, and `run_maintenance` runs its job inline. That
// is the same degradation the agent package already took for
// `AgentDriver.when_idle` / `run_maintenance` (`agent/types.mbt`) — and the
// maintenance phase still gates `wake_driver` exactly as `:189-198` does.
//
// **`signal.throwIfAborted()` is `signal_check`.** The TS signal throws its
// `reason` — the `AgentCancelCause` a caller passed to `cancel`. The port's
// `CancelSignal` carries no reason (`agent/types.mbt`), so the driver records
// the cause itself and `signal_check` raises a named failure; the abort branch
// at `:324-326` reads the recorded cause, which is the same fact from the same
// source.
//
// **The interrupted-prefix settlement is kept, and it is reachable.** `:403-421`
// commits the visible prefix a cancelled attempt had produced as an
// `interrupted: true` assistant message, and `:422-426` falls back to
// `assistant/attempt` when there is no visible prefix. The abort reaches the
// push loop through the frame publisher: `(self.emit)(frame)` (`:387`) calls
// `AgentEventDispatch::emit` (`agent/dispatch.mbt:93-101`), whose listeners are
// ordinary closures typed `(Agent[V], P) -> Result[Unit, String]`
// (`agent/events.mbt:117`). Such a closure captures the driver and calls
// `cancel` (a `try`/`catch` inside the listener body contains the raise that
// `ReactLoopAgent::cancel` declares), which sets the very signal `signal_check`
// reads on the next push — `cancel.spec.ts:520` aborts from exactly that path.
// The consequence of dropping the branch is not cosmetic: `assistant/attempt`
// projects to NO surface message (`session/surface.mbt`, `deriveEventMessage`),
// so a cancelled prefix would never reach the next request and
// `cancel.spec.ts:484`'s "the model sees what the user saw" chain would break.
//
// **What the restored settlement cannot carry.** TS records `signal.reason` on
// the turn ending and the port records the cause itself (see the `signal_check`
// note above); the interrupted message itself carries `content`, `usage`,
// `stream`, and the terminal `replayState` exactly as `:404-421` does. The one
// field the port cannot reproduce is `sourceEventSeqs` — TS omits it here and
// so does the port, since the commit is an append with no cited replacement.
//
// **Freezing is structural, and the frozen-message set is gone.** `:604-610`
// walks the derived history adding each message to a `WeakSet` after
// `deepFreeze`. MoonBit structs are values whose fields cannot be reassigned
// through a binding (`tools/registry.mbt` file header makes the same
// argument), so `derive_messages` already hands out values no caller can
// mutate in place. The `WeakSet` exists only to skip re-freezing.
//
// **`ctx.agentLoop.config.maxParallelToolCalls` is a host field.** `:132`
// reads the live cap the `AgentLoop` service owns. That service is stage 12's;
// this stage carries the resolved value on `LoopDeps` and nothing here reads
// it, for the reason `tool_calls.mbt`'s file header gives.
//
// **`ExecutorHelper`'s two structural guards are gone.** `:242` throws when a
// private caller reaches `preStep` outside the running phase and `:355` does
// the same for `step`. Both are `v8 ignore`d in TS. They are kept as `abort`s
// rather than deleted, because a phase invariant violation is a programming
// error no caller can recover from.

///|
/// The subset of `GenerateOptions` a loop-built request sets.
/// Source: `index.ts:455-485`.
pub(all) struct LoopRequest {
  /// Registered provider route selecting the adapter instance.
  provider : String
  /// Model id interpreted by the selected provider adapter.
  model : String
  /// Adapter-owned reasoning effort selected for this exact model.
  reasoning_effort : @llm.ReasoningEffortId?
  /// Sampling temperature.
  temperature : Double?
  /// Maximum output tokens.
  max_tokens : Int?
  /// Stop sequences.
  stop : Array[String]?
  /// Ordered conversation messages, exactly as the provider sees them.
  messages : Array[@llm.Message]
  /// Logged tool declarations plus the developer updates that changed them
  /// since the last declaration reset. The provider route projects this
  /// against its own `tool_update` mode before the adapter sees the request.
  /// Source: `agent.ts:665` `toolHistory: session.toolHistory()`.
  tool_history : @llm.ToolHistory
  /// Tool schemas, when the step advertises any.
  tools : Array[@llm.ToolSchema]?
}

///|
/// One resolved call bound to the adapter that will serve it.
/// Source: `index.ts:166-187` `PreparedLlmCall`, narrowed to what the loop
/// reads. `retryPolicy` and `inputModalities` stay on the seam's side: the
/// first is forwarded to the `agent/request-error` waterfall as an opaque value
/// (`:455`) the port's payload types as `Json?`, and the second is never read
/// by `agent.ts` at all.
pub(all) struct PreparedLoopCall {
  /// Detached config with any adapter-owned default materialized.
  config : @llm.LlmCallConfig
  /// Config fields materialized by the captured adapter.
  adapter_defaults : @llm.LlmCallConfigAdapterDefaults
  /// Adapter-declared system-prompt update mode.
  system_prompt_update : @llm.SystemPromptUpdate?
  /// Adapter-declared context window, when it names one.
  context_window : Int?
  /// Exact model tool-update mode captured with the adapter dispatch
  /// generation. `None` means the route declares the complete tool list on
  /// every request and can carry no in-history tool-update blocks.
  /// Source: `index.ts:181` `toolUpdate`.
  tool_update : @llm.ToolUpdate?
  /// Dispatch this call once through the registration captured during
  /// preparation.
  stream : (LoopRequest) -> Array[@llm.StreamChunk] raise
}

///|
/// Why a proposed config could not be prepared.
/// Source: `:544-548` — the two arms are TS's `LlmError` with code
/// `NO_ADAPTER` (tolerated, the proposed config stands) and every other
/// `LlmError` (re-raised).
pub(all) suberror LoopLlmError {
  /// Middleware may serve an unregistered route; terminal dispatch still
  /// requires an adapter, so the loop keeps the proposed config and lets
  /// whichever seam serves the request decide.
  NoAdapter(String)
  /// Any other prepared-call failure, carrying its structured facts.
  CallFailure(@llm.LlmFailure)
}

///|
/// The host's language-model service, as this driver consumes it.
pub(all) struct LlmSeam {
  /// Resolve one proposed config against the live adapter registrations.
  /// Source: `:542` `this.loopCtx.llm.prepareCall(proposedConfig, signal)`,
  /// widened to `index.ts:956-960`
  /// `prepareCall(config, signal?, configure?)`.
  ///
  /// **Host contract for the third argument.** The loop always passes `None`
  /// (`agent.ts:604`, which names no `configure`); a host that does pass
  /// `Some(configure)` takes on the `LlmRuntime.prepareCall` wiring the port
  /// has no runtime for:
  ///
  /// - resolve the captured route's `LlmResolvedModelInfo` first — the
  ///   metadata the callback reads is the model the registration produced,
  ///   not a caller-supplied description;
  /// - call `(configure.apply)(config.controls(), model)` exactly once,
  ///   after route resolution and before adapter defaults and validation;
  /// - treat the returned controls as control selection only. They cannot
  ///   change the route: `provider`/`model` stay the captured values the
  ///   callback's inputs did not carry (`index.ts:965-967` widens the result
  ///   back to `{ provider, model }`), so the prepared `config` keeps the
  ///   route the caller proposed;
  /// - defaults and validation apply to the configured controls, and a
  ///   callback failure rejects preparation before dispatch, so no request
  ///   is sent from a config the callback rejected.
  ///
  /// Marked `?` in the port's `Option` because TS's `configure` is optional;
  /// `None` and `Some` differ only in whether the callback runs.
  prepare_call : (@llm.LlmCallConfig, @agent.CancelSignal, @llm.ConfigureCall?) -> Result[
    PreparedLoopCall?,
    LoopLlmError,
  ]
  /// Dispatch one request, returning its whole chunk sequence.
  /// Source: `:391` `this.loopCtx.llm.stream(request)`.
  ///
  /// **Host contract for tool updates.** The loop hands over the log-derived
  /// request verbatim: `tools` is the live declaration list and `tool_history`
  /// carries the recorded developer updates. The runtime — not the loop — owns
  /// `project_tool_updates` (`llm/index.ts:1107`), which re-expands an
  /// in-history route's declarations from the history and strips developer
  /// messages a route cannot carry. A host that skips that projection would
  /// send the model tool-change blocks it never declared support for.
  stream : (LoopRequest) -> Array[@llm.StreamChunk] raise
}

///|
/// Everything one driver reads from its host, already narrowed out of Cordis.
/// See `tool_calls.mbt`'s file header for why the port narrows at the call
/// site rather than reading through the context.
pub(all) struct LoopDeps[V] {
  /// The language-model service.
  llm : LlmSeam
  /// The registry that supplies the initiating-Agent boundary.
  agents : @agent.AgentRegistry[V]
  /// The system-prompt assembly service.
  system_prompt : @system_prompt.SystemPrompt[V]
  /// Read this driver's session inbox cell through the registration the host
  /// retained for it. Source: `agent.ts:112` `readInbox`, reached through the
  /// `inboxProjectionHandle` `index.ts:337` keeps; carried here rather than as
  /// a constructor argument because this port narrows host services into
  /// `LoopDeps` (see `tool_calls.mbt`'s header for the same substitution).
  read_inbox : () -> Json raise
  /// The store whose event feed the runtime-context projection follows.
  store : @session.SessionStore
  /// The tool registry the scheduler runs calls through.
  tools : @tools.ToolRuntime[V]
  /// The cycle's parallel-call cap, resolved by the host. Carried but never
  /// read; see the file header.
  max_parallel_tool_calls : Int
  /// Where failures that must not displace an already-raised error are
  /// reported. The recovery backfill uses it: a failed pending-result write
  /// keeps the original scheduler error and names the write failure here.
  /// Source: the `AggregateError` cause chain at `agent.ts:303-307`, which the
  /// port reports instead of widening the raised error type.
  warning_sink : (String) -> Unit
}

///|
/// Which arm of the TS phase union the driver is in.
/// Source: `:41-49` `Phase`'s three `kind` tags.
priv enum PhaseKind {
  IdleK
  MaintenanceK
  RunningK
}

///|
/// The driver's phase. Source: `:41-49` `Phase`, flattened — see the file
/// header.
priv struct Phase {
  mut kind : PhaseKind
  /// The activity's cancellation flag.
  mut abort : @agent.CancelSignal
  /// The cause the current activity was cancelled with, as `signal.reason`
  /// carried it in TS. Meaningful only once `abort` is set.
  mut cancel_cause : @session.AgentCancelCause
  /// The last completed turn; meaningful while idle and maintenance.
  mut last_turn : Int
  /// The turn in flight; meaningful while running.
  mut turn : Int
  /// The step in flight; meaningful while running.
  mut step : Int
  /// Whether a wake was latched for replay at convergence.
  mut wake_requested : Bool
}

///|
/// Where one step's model exchange ended.
/// Source: `:51` `StepEndReason`, plus the `null` a continuing step yields.
pub enum StepEnd {
  Completed
  MaxTokens
  /// The step ran tool calls that did not conclude the turn; another step
  /// follows in the same turn.
  Continuing
}

///|
/// One prepared step, or the decision to reject it.
/// Source: `:53-60` `PreparedStep`.
priv enum PreparedStep {
  StepReject
  StepEnter(EnteredStep)
}

///|
/// One admitted step.
/// Source: `:55-59` — the `kind: 'enter'` arm.
priv struct EnteredStep {
  messages : Array[@llm.Message]
  starts_request_series : Bool
  assembly : @system_prompt.PromptAssembly
  /// The step's captured route; every attempt of this step uses it.
  /// Source: `agent.ts:55-59` `selection`.
  selection : @agent.ModelSelection
  /// Admission shared by this step's declarations and dispatch; the turn
  /// disposes it after `step/end`. Source: `agent.ts:65-66` `toolSet`.
  tool_set : @tools.ResolvedToolSet
}

///|
/// One prepared request: the resolved config and the bound adapter when there
/// is one.
priv struct PreparedRequest {
  config : @llm.LlmCallConfig
  prepared : PreparedLoopCall?
}

///|
/// Remove adapter-derived values before plugins propose the next request
/// config. Source: `:63-69` `requestProposal`.
pub fn request_proposal(header : @session.EpochHeader) -> @llm.LlmCallConfig {
  match header.adapter_defaults {
    None => header.config
    Some(defaults) =>
      {
        ..header.config,
        reasoning_effort: if defaults.reasoning_effort {
          None
        } else {
          header.config.reasoning_effort
        },
        max_tokens: if defaults.max_tokens {
          None
        } else {
          header.config.max_tokens
        },
      }
  }
}

///|
/// A large splice coordinate that clamps to the end of any list. TS writes
/// `Infinity` at `:133`; MoonBit's `Int` is bounded, and every consumer of the
/// coordinate clamps it to `inbox.length` (`inbox.mbt`), so any value above a
/// reachable length is the same request.
let append_at_end : Int = 1073741824

///|
/// Drives one session through turn and step boundaries.
/// Source: `:72` `ReactLoopAgent`.
pub struct ReactLoopAgent[V] {
  /// The live Agent handle whose session, options, and notifications this
  /// driver owns.
  priv handle : @agent.Agent[V]
  priv deps : LoopDeps[V]
  priv dispatch : @agent.AgentEventDispatch[V]
  priv ids : MessageIdSource
  /// Whether this loop instance has appended its initial/resume request anchor.
  priv mut request_header_logged : Bool
  /// Surface generation at attachment or the preceding built request.
  priv mut request_surface_generation : Int
  priv runtime_context : RuntimeContextProjection
  /// Process-local revision of assistant frames for this attached Session.
  priv assistant_stream_revision : Ref[Int]
  priv mut assistant_attempt_counter : Int
  /// This driver's lifetime cell. Aborted when its owner begins disposal, so a
  /// late wake cannot open a turn over a session being torn down
  /// (`agent.ts:233`, `if (this.lifetimeSignal.aborted) return`). The TS
  /// signal also fuses the caller's creation signal, which this port drops
  /// (`agent/agent.mbt` header), so disposal is the one remaining owner.
  priv lifetime : @agent.CancelSignal
  priv phase : Ref[Phase]
}

///|
/// Build one driver over an attached Agent handle.
///
/// `handle` carries the options the driver resolves its route from; the host
/// composes both, as `AgentLoop` does in TS (`index.ts:430-470`).
pub fn[V] ReactLoopAgent::new(
  handle : @agent.Agent[V],
  deps : LoopDeps[V],
  ids? : MessageIdSource,
) -> ReactLoopAgent[V] raise {
  let ids = ids.unwrap_or(message_id_source(prefix="loop"))
  let session = handle.session()
  // The Agent service owns the turn-boundary registration, so the driver reads
  // it through that service rather than re-registering the key. Source:
  // `agent.ts:108` `loopCtx.agents.turnBoundaryOf(session).lastTurn`.
  let last_turn = match deps.agents.turn_boundary_of(session) {
    Some(state) => turn_boundary_last_turn(state)
    None => 0
  }
  let dispatch = @agent.agent_events(deps.agents, handle)
  let runtime_context = RuntimeContextProjection::new(deps.store, session, ids~)
  {
    handle,
    deps,
    dispatch,
    ids,
    request_header_logged: false,
    request_surface_generation: surface_generation(session),
    runtime_context,
    assistant_stream_revision: { val: 0, },
    assistant_attempt_counter: 0,
    lifetime: @agent.CancelSignal::new(),
    phase: {
      val: {
        kind: IdleK,
        abort: @agent.CancelSignal::new(),
        cancel_cause: @session.User,
        last_turn,
        turn: 0,
        step: 0,
        wake_requested: false,
      },
    },
  }
}

///|
/// The agent handle this driver owns.
pub fn[V] ReactLoopAgent::handle(self : ReactLoopAgent[V]) -> @agent.Agent[V] {
  self.handle
}

///|
/// The session this driver writes.
pub fn[V] ReactLoopAgent::session(self : ReactLoopAgent[V]) -> @session.Session {
  self.handle.session()
}

///|
/// The driver's externally visible status. Source: `:114-116` `get status`.
pub fn[V] ReactLoopAgent::status(
  self : ReactLoopAgent[V],
) -> @agent.AgentStatus {
  match self.phase.val.kind {
    IdleK | MaintenanceK => @agent.Idle
    RunningK => @agent.Running
  }
}

///|
/// Whether an activity currently owns the driver.
fn[V] ReactLoopAgent::is_active(self : ReactLoopAgent[V]) -> Bool {
  match self.phase.val.kind {
    IdleK => false
    MaintenanceK | RunningK => true
  }
}

///|
/// One session's current surface generation, or `0` when the surface cannot
/// fold. Source: `:102` `session.surface.contentGeneration`.
///
/// The TS getter throws; the port's `SurfaceManager::content_generation`
/// returns the failure (`session/surface.mbt:960`). The driver reads this on
/// every step, where a failure means the surface cannot be read at all — the
/// request that follows fails on `derive_messages` — so collapsing it to `0`
/// changes nothing a caller can observe and keeps the comparison total.
fn surface_generation(session : @session.Session) -> Int {
  match session.surface().content_generation() {
    Ok(generation) => generation
    Err(_) => 0
  }
}

///|
/// The `lastTurn` field of one serialized turn-boundary cell.
/// Source: `agent.ts:108` — the `TurnBoundaryProjection.lastTurn` the loop
/// reads. The definition moved to `agent/turn_boundary.mbt` in rc.3.
pub fn turn_boundary_last_turn(state : Json) -> Int {
  @agent.turn_boundary_last_turn(state)
}

///|
/// Commit a phase and publish its externally visible status transition.
/// Source: `:119-126` `setPhase`.
fn[V] ReactLoopAgent::set_phase(
  self : ReactLoopAgent[V],
  kind : PhaseKind,
) -> Unit {
  let previous = self.status()
  self.phase.val.kind = kind
  let status = self.status()
  if status != previous {
    self.dispatch.emit(@agent.Status(status))
  }
}

///|
/// The driver-owned inbox over this session's durable projection.
fn[V] ReactLoopAgent::inbox(self : ReactLoopAgent[V]) -> ReactLoopInbox[V] {
  ReactLoopInbox::new(self.deps.read_inbox, self.session(), self.dispatch)
}

///|
/// Queue input for the driver.
///
/// Waking input cannot join an aborted activity, so it starts the next turn.
/// The classification is captured before the insertion so a reentrant cancel
/// from a splice observer cannot reclassify it. Source: `:128-135` `send`.
pub fn[V] ReactLoopAgent::send(
  self : ReactLoopAgent[V],
  message : @llm.Message,
  target : @session.InboxTarget,
  wakeup : Bool,
) -> Unit raise {
  let waking_after_abort = wakeup &&
    self.is_active() &&
    self.phase.val.abort.is_aborted()
  let resolved = if waking_after_abort { @session.NextTurn } else { target }
  let _ = self.inbox().splice(resolved, append_at_end, 0, [message])
  if wakeup {
    self.wake_driver(waking_after_abort)
  }
}

///|
/// Queue a prompt for the next turn and wake the driver.
/// Source: `:137-139` `followup`.
pub fn[V] ReactLoopAgent::followup(
  self : ReactLoopAgent[V],
  input : @llm.Message,
) -> Unit raise {
  self.send(input, NextTurn, true)
}

///|
/// Queue a prompt for the next step boundary and wake the driver.
/// Source: `:141-143` `steer`.
pub fn[V] ReactLoopAgent::steer(
  self : ReactLoopAgent[V],
  input : @llm.Message,
) -> Unit raise {
  self.send(input, NextStep, true)
}

///|
/// Queue context for the next step boundary without waking the driver.
/// Source: `:145-147` `inject`.
pub fn[V] ReactLoopAgent::inject(
  self : ReactLoopAgent[V],
  input : @llm.Message,
) -> Unit raise {
  self.send(input, NextStep, false)
}

///|
/// Cancel the current activity. Source: `:149-157` `cancel`.
///
/// Queue persistence must not prevent cancellation of admitted work: a refused
/// inbox clear still arms the active activity's abort, and the refusal reaches
/// the caller after the abort has landed.
pub fn[V] ReactLoopAgent::cancel(
  self : ReactLoopAgent[V],
  cause : @session.AgentCancelCause,
  options? : @agent.CancelOptions,
) -> Unit raise {
  let options = options.unwrap_or({ keep_inbox: false, })
  let cleared : Result[Unit, Error] = try {
    if !options.keep_inbox {
      self.inbox().clear()
    }
    Ok(())
  } catch {
    error => Err(error)
  }
  if self.is_active() {
    if !options.keep_inbox {
      self.phase.val.wake_requested = false
    }
    self.phase.val.cancel_cause = cause
    self.phase.val.abort.abort()
  }
  match cleared {
    Ok(_) => ()
    Err(error) => raise error
  }
}

///|
/// End this driver's lifetime. After this every wake is ignored: the owner is
/// tearing the Agent down and the registries are about to drop it, so starting
/// a turn would write into a session already being released.
/// Source: `:233` — the fused signal's abort in `teardown`.
pub fn[V] ReactLoopAgent::end_lifetime(self : ReactLoopAgent[V]) -> Unit {
  self.lifetime.abort()
}

///|
/// Whether this driver's lifetime has ended.
pub fn[V] ReactLoopAgent::lifetime_ended(self : ReactLoopAgent[V]) -> Bool {
  self.lifetime.is_aborted()
}

///|
/// Run one maintenance job while no model turn is active.
/// Source: `:157-178` `runMaintenance`.
///
/// The job returns when it is done; the phase returns to idle either way, and
/// a latched wake is replayed unless the activity was disposed.
pub fn[V] ReactLoopAgent::run_maintenance(
  self : ReactLoopAgent[V],
  job : (@agent.CancelSignal) -> Unit raise,
) -> Unit raise {
  if self.is_active() {
    raise @llm.harness_error("agent already has active work", "BUSY")
  }
  let previous_last_turn = self.phase.val.last_turn
  let abort = @agent.CancelSignal::new()
  self.phase.val.abort = abort
  self.phase.val.cancel_cause = @session.User
  self.phase.val.wake_requested = false
  self.set_phase(MaintenanceK)
  let failure = try {
    job(abort)
    None
  } catch {
    error => Some(error)
  }
  self.set_phase(IdleK)
  self.phase.val.last_turn = previous_last_turn
  let disposed = self.phase.val.cancel_cause is Disposed
  if !disposed && self.phase.val.wake_requested && self.inbox().has_pending() {
    self.wake_driver(false)
  }
  match failure {
    Some(error) => raise error
    None => ()
  }
}

///|
/// Start one driver, or latch its wake behind maintenance or a running
/// activity. Source: `:188-209` `wakeDriver`.
///
/// A wake sent while idle always opens its turn boundary, even when its
/// message was cleared; only a latched replay is suppressed when the queue no
/// longer holds the wake.
pub fn[V] ReactLoopAgent::wake_driver(
  self : ReactLoopAgent[V],
  wake_after_abort : Bool,
) -> Unit raise {
  if self.lifetime.is_aborted() {
    return
  }
  if self.is_active() {
    // Maintenance and aborted drivers cannot deliver the wake: latch it for
    // replay at convergence. Live drivers claim queued work themselves;
    // disposal never latches, so teardown waits on no model turn.
    let disposed = self.phase.val.cancel_cause is Disposed
    let latchable = self.phase.val.kind is MaintenanceK || wake_after_abort
    if !disposed && latchable {
      self.phase.val.wake_requested = true
    }
    return
  }
  let last_turn = self.phase.val.last_turn
  self.phase.val.abort = @agent.CancelSignal::new()
  self.phase.val.cancel_cause = @session.User
  self.phase.val.turn = last_turn
  self.phase.val.step = 0
  self.phase.val.wake_requested = false
  self.set_phase(RunningK)
  self.kick()
}

///|
/// Wait for the driver to quiesce.
/// Source: `:211-216` `whenIdle`. The synchronous driver runs each activity to
/// completion inside `wake_driver`, so the identity is the whole contract.
pub fn[V] ReactLoopAgent::when_idle(self : ReactLoopAgent[V]) -> Unit {
  let _ = self
  ()
}

///|
/// Report one failure at its live boundary, then preserve it for driver
/// containment. Source: `:219-224` `throwError`.
fn[V] ReactLoopAgent::throw_error(
  self : ReactLoopAgent[V],
  error : Error,
) -> Unit raise {
  let turn = match self.phase.val.kind {
    RunningK => self.phase.val.turn
    _ => self.phase.val.last_turn
  }
  let step = match self.phase.val.kind {
    RunningK => self.phase.val.step
    _ => 0
  }
  // TS emits the error value itself (`:222`); the port's notification carries
  // text, so it carries the same rendering `turn_end_for` flattens an unknown
  // failure to (`:334` `errorChain`).
  self.dispatch.emit(@agent.Error(turn, step, @llm.error_chain(error)))
  raise error
}

///|
/// Drain the queued turns. Reported failures and cancellation are contained at
/// this boundary. Source: `:226-239` `kick`.
fn[V] ReactLoopAgent::kick(self : ReactLoopAgent[V]) -> Unit raise {
  let mut looping = true
  while looping {
    looping = self.turn() catch { _ => false }
  }
  if self.phase.val.kind is RunningK {
    let turn = self.phase.val.turn
    let wake_requested = self.phase.val.wake_requested
    self.set_phase(IdleK)
    self.phase.val.last_turn = turn
    if wake_requested && self.inbox().has_pending() {
      self.wake_driver(false)
    }
  }
}

///|
/// Stop the current activity when its signal has been aborted.
///
/// The port's stand-in for `signal.throwIfAborted()` (`:247`, `:257`, `:302`,
/// `:315`, `:357`, `:392`, `:399`) — see the file header.
fn signal_check(signal : @agent.CancelSignal) -> Unit raise {
  if signal.is_aborted() {
    raise @llm.harness_error("agent activity aborted", "ABORTED")
  }
}

///|
/// Claim one step's input and assemble its context.
/// Source: `:241-260` `preStep`.
fn[V] ReactLoopAgent::pre_step(
  self : ReactLoopAgent[V],
  target : @session.InboxTarget,
  turn : Int,
  step : Int,
) -> PreparedStep raise {
  if !(self.phase.val.kind is RunningK) {
    abort("pre-step outside running phase")
  }
  let signal = self.phase.val.abort
  let claimed = self.inbox().claim(target, turn)
  signal_check(signal)
  // The step fixes its route once; retries reuse the captured selection.
  // Source: `agent.ts:273-279`.
  let selection = match self.handle.model().current() {
    Some(selection) => selection
    None =>
      raise @llm.harness_error(
        "agent \"\{self.session().id().value}\" has no provider/model: set AgentOptions.provider and AgentOptions.model or record a model selection",
        "NO_ROUTE",
      )
  }
  // Admission for this step, resolved BEFORE assembly so the same set decides
  // the declared schemas and every dispatch the step's batch runs. A raised
  // condition ends preparation as a `ToolActivationError` and never as normal
  // unavailability. Source: `agent.ts:285` `loopCtx.tools.resolve(...)`.
  let agent_scope = match agent_scope_key(self.handle) {
    Some(key) => key
    None => abort("pre-step outside an agent scope")
  }
  let tool_set = match
    self.deps.tools.resolve(agent_scope, selection, signal~) {
    Ok(tool_set) => tool_set
    Err(error) =>
      raise @llm.harness_error(
        @tools.ToolActivationError::message(error) +
        ": " +
        @tools.ToolActivationError::cause(error),
        @tools.ToolActivationError::code(error),
      )
  }
  // Every exit below either hands the set to the step (which disposes it after
  // `step/end`) or closes it here: a rejected or failed preparation opens no
  // step to own it. Source: `agent.ts:286-310`.
  // Any raise before the step takes ownership closes admission here.
  errdefer tool_set.dispose()
  let prepared : PreparedStep = {
    let assembly = match
      self.deps.system_prompt.assemble(
        context=@agent.assemble_context_for(
          self.handle,
          signal~,
          model_selection=selection,
        ).with_tool_provider(fn() {
          self.deps.tools.wire_schemas(scope=agent_scope, tool_set~)
        }),
      ) {
      Ok(assembly) => assembly
      Err(message) => raise @llm.harness_error(message, "ASSEMBLY_FAILED")
    }
    signal_check(signal)
    let sections = match @system_prompt.render_context_sections(assembly) {
      Ok(sections) => sections
      Err(message) => raise @llm.harness_error(message, "ASSEMBLY_FAILED")
    }
    let context = self.runtime_context.project(sections)
    let payload : @agent.PreStepPayload = {
      turn,
      step,
      messages: claimed,
      signal,
      model_selection: selection,
    }
    let decision = match
      self.dispatch.waterfall_pre_step(payload, fn() {
        let admitted = match context {
          Some(message) => {
            let with_context = claimed.copy()
            with_context.push(message)
            with_context
          }
          None => claimed
        }
        @agent.Enter({ messages: admitted, starts_request_series: false, })
      }) {
      Ok(decision) => decision
      Err(message) => raise @llm.harness_error(message, "PRE_STEP_FAILED")
    }
    signal_check(signal)
    match decision {
      Reject => StepReject
      Enter(entered) =>
        StepEnter({
          messages: entered.messages,
          starts_request_series: entered.starts_request_series,
          assembly,
          selection,
          tool_set,
        })
    }
  }
  if prepared is StepReject {
    tool_set.dispose()
  }
  prepared
}

///|
/// Turn one raised failure into the turn ending the log records.
/// Source: `:328-335` — an `LlmError` keeps its facts, a tool activation
/// failure keeps its `TOOL_ACTIVATION_FAILED` code, anything else flattens to
/// `errorChain` text under the `UNKNOWN` code.
///
/// `pre_step` raises the activation failure as a `HarnessError` carrying that
/// code (its own suberror has no chain carrier here), so the `HarnessError` arm
/// below is the one that preserves it.
fn turn_end_for(error : Error) -> @session.TurnEndReason {
  match error {
    LoopLlmError::CallFailure(failure) => @session.Error(failure)
    @llm.HarnessError(message, code, _) =>
      @session.Error({
        message,
        code,
        status: None,
        provider_retry_after_ms: None,
        request_id: None,
        offload_images: None,
      })
    _ =>
      @session.Error({
        message: @llm.error_chain(error),
        code: "UNKNOWN",
        status: None,
        provider_retry_after_ms: None,
        request_id: None,
        offload_images: None,
      })
  }
}

///|
/// Append one turn's closing event, reporting a failure at the driver
/// boundary. Source: `:337-344` — the `finally` arm.
fn[V] ReactLoopAgent::append_turn_end(
  self : ReactLoopAgent[V],
  turn : Int,
  reason : @session.TurnEndReason,
) -> Unit raise {
  try {
    let _ = self.session().append(TurnEnd({ turn, reason, }))
  } catch {
    error => self.throw_error(error)
  }
}

///|
/// Open one turn before claiming its first proposed step.
/// Source: `:270-351` `turn`.
fn[V] ReactLoopAgent::turn(self : ReactLoopAgent[V]) -> Bool raise {
  if !(self.phase.val.kind is RunningK) {
    self.throw_error(
      @llm.harness_error("turn without driver reservation", "PHASE"),
    )
  }
  let signal = self.phase.val.abort
  signal_check(signal)
  let turn = self.phase.val.turn + 1
  // `:278-282` — a refused `turn/start` append is reported at the error
  // notification boundary and then rethrown: TS's `throwError` (`:219-224`) is
  // `never`, so the catch re-raises after emitting. Left unprotected the append
  // failure would escape `turn()` and be swallowed by `kick`'s containment,
  // losing the `agent/error` notification TS emits.
  try {
    let _ = self.session().append(TurnStart({ turn, }))
  } catch {
    error => self.throw_error(error)
  }
  self.phase.val.turn = turn
  let driven = Ok(self.drive_turn(turn, signal)) catch { error => Err(error) }
  match driven {
    Ok(ProposalRejected) => {
      self.append_turn_end(turn, @session.Blocked)
      // `:291-293` — the reject arm assigns the blocked ending and returns from
      // `turn()` *itself*, so the `if (!this.inbox.hasPending) return false`
      // below (`:345`) is skipped and the driver stops rather than claiming the
      // next queued turn. Returning `Blocked` from the inner loop instead would
      // fall through to that check and open turn N+1.
      return false
    }
    Ok(EmptyInitialDecision) => {
      self.append_turn_end(turn, @session.Completed)
      // `:298-301` — the same `return false` shape as the reject above, for the
      // step-0 decision that admitted no messages: the turn is completed and
      // the driver stops without consulting the inbox.
      return false
    }
    Ok(TurnEnded(reason)) => self.append_turn_end(turn, reason)
    Err(error) =>
      if signal.is_aborted() {
        // `:323-326` — a cancellation records the aborted ending and rethrows
        // the error *without* `throwError`, so no `agent/error` notification is
        // emitted: the turn was cancelled, not failed. Reporting it as a failure
        // would make every cancellation look like an error to listeners.
        self.append_turn_end(
          turn,
          @session.Aborted(@session.Cause(self.phase.val.cancel_cause)),
        )
        raise error
      } else {
        self.append_turn_end(turn, turn_end_for(error))
        // `:335` — report the failure at its live boundary, then preserve it for
        // driver containment (`throwError` is `never`).
        self.throw_error(error)
      }
  }
  if !self.inbox().has_pending() {
    return false
  }
  // A fresh signal makes a latch set on the old one stale: the live driver
  // claims the queue itself.
  self.phase.val.abort = @agent.CancelSignal::new()
  self.phase.val.cancel_cause = @session.User
  self.phase.val.wake_requested = false
  self.phase.val.step = 0
  true
}

///|
/// How one drive pass ended.
///
/// `turn()` is `try { while (…) { … } } catch { … } finally { … }` over `:286-344`
/// (`try` opens at `:286`, the `catch` is `:323-336`, the `finally` opens at
/// `:337`). Its step loop has **four** exit statements, and they fall into two
/// classes: two `return false`s leave `turn()` *itself* and skip the pending
/// check at `:345`, while the other two only set `turnEnds` and let the loop
/// finish, so `:345` decides whether the driver rolls over.
///
/// - `:291-293` — a rejected proposal: `turnEnds = {kind:'blocked'}; return false`.
/// - `:298-301` — a step-0 decision that admitted no messages: `turnEnds =
///   {kind:'completed'}; return false`. Its comment says why it still owns the
///   turn boundary, but the `return` is the same shape as the reject's.
/// - `:295` — a later boundary that produced no input: `break`.
/// - `:320` — a concluded turn whose next-step inbox drained: `break`.
///
/// A single `break` falls through to `:345` the same way the loop's normal
/// exit does, which is why the two `break`s are one class here.
///
/// The port states the difference in the type rather than in a flag, so `turn`
/// cannot conflate them — which is exactly the mistake an earlier revision
/// made when it read the TS exits as only two.
priv enum DriveOutcome {
  /// The proposal was rejected: the turn ends blocked and the driver stops
  /// without claiming queued work. Source: `:291-293`.
  ProposalRejected
  /// The first step admitted no messages: the turn ends completed and the
  /// driver stops without claiming queued work, spending no model call.
  /// Source: `:298-301`.
  EmptyInitialDecision
  /// The turn ran to an ending that falls out to the pending check at `:345`.
  /// Source: `:295`, `:320`, `:322`.
  TurnEnded(@session.TurnEndReason)
}

///|
/// Drive one open turn's step loop to its ending.
/// Source: `:286-321` — the step loop inside `turn`'s `try`.
fn[V] ReactLoopAgent::drive_turn(
  self : ReactLoopAgent[V],
  turn : Int,
  signal : @agent.CancelSignal,
) -> DriveOutcome raise {
  let mut turn_ends : @session.TurnEndReason? = None
  let mut target : @session.InboxTarget = NextTurn
  let mut looping = true
  while looping {
    looping = false
    signal_check(signal)
    let step = self.phase.val.step + 1
    let decision = self.pre_step(target, turn, step)
    match decision {
      StepReject => return ProposalRejected
      StepEnter(entered) =>
        if turn_ends is Some(_) && entered.messages.length() == 0 {
          // A later boundary that produced no input closes the turn.
          entered.tool_set.dispose()
        } else if self.phase.val.step == 0 && entered.messages.length() == 0 {
          // A removed waking message or an enter decision rewritten to empty
          // still owns the initial turn boundary, but it spends no model call.
          // `:298-301` returns from `turn()` itself here, so this is the second
          // short-circuit, not an ending that falls through to `:345`.
          entered.tool_set.dispose()
          return EmptyInitialDecision
        } else {
          signal_check(signal)
          let _ = self.session().append(StepStart({ turn, step, }))
          self.phase.val.step = step
          // `:300-302` — each step owns a recovery observer over the session's
          // committed events, so a failure can close every tool request the
          // step left unanswered before its `step/end`.
          //
          // TS's `stopRecovery()` unsubscribes in the `finally`; the store's
          // `on_event` has no disposer in the port, so the retired observer is
          // silenced by `observing` instead. It stays registered but reads
          // nothing after its step, which is observationally the unsubscribed
          // state.
          let recovery = @session.ToolCallRecovery::new()
          let observing : Ref[Bool] = { val: true, }
          let session_id = self.session().id()
          self.deps.store.on_event(fn(subject, event) {
            // Only this session's events answer this step's requests: a child
            // agent or a sibling session sharing the scope must not.
            if observing.val && subject.id() == session_id {
              recovery.observe(event)
            }
          })
          let stepped = Ok(self.step(entered)) catch {
            error => {
              // `:303-307` — the backfill keeps the scheduler's failure as the
              // raised error. TS aggregates the write failure into it; the port
              // reports that second failure to the warning sink instead, so the
              // turn ending keeps the original error's type and facts.
              let write_failure = try {
                for pending in recovery.results() {
                  let _ = self
                    .session()
                    .append(
                      pending.data,
                      surface_op=Append,
                      source_event_seqs?=pending.source_event_seqs,
                    )
                }
                None
              } catch {
                write_error => Some(write_error)
              }
              match write_failure {
                Some(write_error) =>
                  (self.deps.warning_sink)(
                    "step failed and its pending tool results could not be recorded: " +
                    Show::to_string(write_error),
                  )
                None => ()
              }
              Err(error)
            }
          }
          observing.val = false
          let _ = self.session().append(StepEnd({ turn, step, }))
          // Admission closes once the step's tool batch has settled.
          // Source: `agent.ts:384-387` — the `finally` around the open step.
          entered.tool_set.dispose()
          let step_end = match stepped {
            Ok(end) => end
            Err(error) => raise error
          }
          // `:309-311` — `if (turnEnds === null || turnEnds.kind !== 'max-tokens')
          // turnEnds = stepEnd`. `stepEnd` is `StepEndReason | null`, so an
          // existing conclusion is *overwritten*, and a step that does not
          // conclude (TS `null`, the port's `Continuing`) therefore clears a
          // previously recorded `Completed`: the turn keeps going instead of
          // closing early. Only `max-tokens` is sticky.
          turn_ends = match turn_ends {
            Some(MaxTokens) => Some(@session.MaxTokens)
            _ =>
              match step_end {
                Completed => Some(@session.Completed)
                MaxTokens => Some(@session.MaxTokens)
                Continuing => None
              }
          }
          signal_check(signal)
          if turn_ends is Some(_) && self.inbox().next_step().length() == 0 {
            let _ = self.dispatch.await_serial(
              @agent.TurnStopping(turn, signal),
            )
            signal_check(signal)
          }
          if turn_ends is Some(_) && self.inbox().next_step().length() == 0 {
            looping = false
          } else {
            target = NextStep
            looping = true
          }
        }
    }
  }
  TurnEnded(turn_ends.unwrap_or(@session.Completed))
}

///|
/// Run one admitted step to its end. Source: `:353-499` `step`.
fn[V] ReactLoopAgent::step(
  self : ReactLoopAgent[V],
  entered : EnteredStep,
) -> StepEnd raise {
  if !(self.phase.val.kind is RunningK) {
    abort("step outside running phase")
  }
  let turn = self.phase.val.turn
  let step = self.phase.val.step
  let signal = self.phase.val.abort
  signal_check(signal)
  let mut first_attempt = true
  let mut ending : StepEnd? = None
  while ending is None {
    let prepared = self.prepare_request(turn, step, entered.selection, signal)
    // `:396-399` — re-read the accepted runtime facts before admitting this
    // attempt. Contexts the assembly waterfall contributed keep their accepted
    // values; current suppression removes optional ones and a required
    // registration a compaction had shadowed is restored, so a retry admits
    // the context again instead of trusting the first attempt's claim.
    let refreshed = self.deps.system_prompt.refresh_context(
      entered.assembly,
      context=@agent.assemble_context_for(
        self.handle,
        signal~,
        model_selection=entered.selection,
      ),
    )
    let sections = match @system_prompt.render_context_sections(refreshed) {
      Ok(sections) => sections
      Err(message) => raise @llm.harness_error(message, "ASSEMBLY_FAILED")
    }
    let context = self.runtime_context.project(sections)
    signal_check(signal)
    let starts_request_series = first_attempt && entered.starts_request_series
    // Append the writes that bring committed section state to the assembly's
    // captured sections, without yielding. A retry writes only the rebuild an
    // intervening compaction requires. Source: `:448-452`.
    let updates = match (entered.assembly.system_updates)(!first_attempt) {
      Ok(updates) => updates
      Err(message) => raise @llm.harness_error(message, "ASSEMBLY_FAILED")
    }
    for update in updates {
      let _ = self
        .session()
        .append(
          SystemMessage({ turn, step, message: update.message, }),
          surface_op=update.op,
          source_event_seqs?=update.source_event_seqs,
        )
    }
    // `:409-423` — the runtime-context snapshot the pre-step decision carried
    // is replaced by this attempt's freshly projected one AT ITS ACCEPTED
    // POSITION: a stale copy is dropped rather than appended twice, and the
    // snapshot is admitted exactly once. A retry re-admits neither the user
    // batch nor an already-committed snapshot.
    let mut context_admitted = false
    if first_attempt {
      for message in entered.messages {
        if is_runtime_context_message(message) {
          match context {
            Some(snapshot) =>
              if !context_admitted {
                let _ = self
                  .session()
                  .append(UserMessage(snapshot), surface_op=Append)
                context_admitted = true
              }
            None => ()
          }
        } else {
          match message.role {
            // A claimed developer-role message (e.g. an injected skill
            // invocation) rides its own `developer/message` event — format v4
            // refuses a developer role under `user/message`.
            @llm.Developer => {
              let _ = self.session().append(
                DeveloperMessage({ turn, step, message, header_seq: None }),
                surface_op=Append,
              )
            }
            _ => {
              let _ = self.session().append(UserMessage(message), surface_op=Append)
            }
          }
        }
      }
    }
    match context {
      Some(snapshot) =>
        if !context_admitted {
          let _ = self
            .session()
            .append(UserMessage(snapshot), surface_op=Append)
        }
      None => ()
    }
    first_attempt = false
    let request = self.build_request(
      prepared.config,
      prepared.prepared,
      entered.assembly.tools,
      turn,
      step,
      starts_request_series,
      signal,
    )
    let attempt = self.run_attempt(turn, step, request, prepared, signal)
    let finish = attempt.finish()
    match finish {
      @llm.Error(failure) | @llm.Aborted(failure) => {
        self.settle_attempt(turn, step, attempt)
        let action = match
          self.dispatch.waterfall_request_error(
            {
              turn,
              step,
              provider: request.provider,
              failure,
              retry_policy: None,
              signal,
            },
            fn() { None },
          ) {
          Ok(action) => action
          Err(message) =>
            raise @llm.harness_error(message, "REQUEST_ERROR_FAILED")
        }
        signal_check(signal)
        if action is Some(Retry) {
          // The attempt is spent and the next iteration opens a fresh one.
          continue
        }
        raise LoopLlmError::CallFailure(failure)
      }
      @llm.MaxTokens => {
        let _ = self.settle_message(turn, step, request, attempt)
        ending = Some(MaxTokens)
      }
      _ => {
        let message = self.settle_message(turn, step, request, attempt)
        let tool_calls : Array[@llm.ToolCallBlock] = []
        for block in message.content {
          match block {
            @llm.ToolCall(call) => tool_calls.push(call)
            _ => ()
          }
        }
        if tool_calls.length() == 0 {
          ending = Some(Completed)
        } else {
          let deps : ToolLoopDeps[V] = {
            tools: self.deps.tools,
            agents: self.deps.agents,
          }
          let result = execute_tool_calls(
            deps,
            turn,
            step,
            tool_calls,
            signal,
            fn(context) raise {
              let inbox = self.inbox()
              let _ = inbox.splice(NextStep, inbox.next_step().length(), 0, [
                context,
              ])
            },
            tool_set=entered.tool_set,
            ids=self.ids,
          )
          ending = Some(if result.concluded { Completed } else { Continuing })
        }
      }
    }
  }
  ending.unwrap()
}

///|
/// Drive one attempt of a step: open the live attempt, dispatch the request,
/// and settle it durably.
///
/// Returns the live attempt so the caller can read its terminal reason and, on
/// success, commit the message it assembled. Source: `:381-441` — the
/// `AssistantStreamAttempt` construction, the dispatch, and the failure
/// settlement.
fn[V] ReactLoopAgent::run_attempt(
  self : ReactLoopAgent[V],
  turn : Int,
  step : Int,
  request : LoopRequest,
  prepared : PreparedRequest,
  signal : @agent.CancelSignal,
) -> AssistantStreamAttempt raise {
  self.assistant_attempt_counter = self.assistant_attempt_counter + 1
  let revisions = self.assistant_stream_revision
  let attempt = AssistantStreamAttempt::new(
    session_id=self.session().id(),
    attempt=self.assistant_attempt_counter,
    next_revision=fn() {
      revisions.val = revisions.val + 1
      revisions.val
    },
    turn~,
    step~,
    emit=fn(frame) { self.dispatch.emit(@agent.AssistantStream(frame)) },
  )
  // Register the attempt as the live-feed target before dispatching: a host
  // streaming a real network response pushes chunks through
  // `abi_llm_stream_feed` while the seam import is still running, so deltas
  // reach the UI as they arrive instead of in one post-return burst.
  register_live_attempt(attempt)
  let streamed = try {
    let chunks = match prepared.prepared {
      Some(prepared_call) => (prepared_call.stream)(request)
      None => (self.deps.llm.stream)(request)
    }
    signal_check(signal)
    // A live-feeding host already opened the attempt on its first delivery
    // and the seam then withholds the array, so the loop below is a no-op;
    // the explicit start keeps non-feeding hosts (mock mode) unchanged.
    if !attempt.started() {
      attempt.start()
    }
    for chunk in chunks {
      signal_check(signal)
      attempt.push(chunk)
    }
    signal_check(signal)
    None
  } catch {
    error => Some(error)
  }
  clear_live_attempt()
  match streamed {
    None => attempt
    Some(error) => {
      // `attempt.started()`, not a local flag: a live-fed attempt was opened
      // inside the import, before the seam could raise, and its fed prefix
      // must settle durably exactly like a post-return prefix would.
      if !attempt.started() {
        raise error
      }
      // A started attempt always settles, even when the stream failed: the
      // durable log must record what the model already produced. An aborted
      // attempt with a visible prefix commits that prefix as the step's
      // message instead, so the next request derives what the user watched.
      // Source: `:403-421` vs `:422-426`.
      let settlement = try {
        let interrupted = attempt.interrupted_blocks()
        if signal.is_aborted() && interrupted.length() > 0 {
          self.settle_interrupted(turn, step, request, attempt, interrupted)
        } else {
          self.settle_attempt(turn, step, attempt)
        }
        None
      } catch {
        settlement_error =>
          Some(
            @llm.harness_error(
              "Assistant stream failed and its durable settlement was rejected: " +
              error.to_string() +
              " / " +
              settlement_error.to_string(),
              "SETTLEMENT_REJECTED",
            ),
          )
      }
      match settlement {
        Some(settlement_error) => raise settlement_error
        None => raise error
      }
    }
  }
}

///|
/// Commit one failed attempt's compact stream as a durable
/// `assistant/attempt`. Source: `:422-426`, `:428-432`, `:445-448`.
fn[V] ReactLoopAgent::settle_attempt(
  self : ReactLoopAgent[V],
  turn : Int,
  step : Int,
  attempt : AssistantStreamAttempt,
) -> Unit raise {
  let session = self.session()
  let stream = attempt.stream()
  attempt.settle(@agent.AssistantAttempt, fn() raise {
    session.append(AssistantAttempt({ turn, step, stream, })).seq
  })
}

///|
/// Commit the visible prefix a cancelled attempt had produced.
/// Source: `:404-421`.
///
/// The commit is an append with no cited replacement, which is why the TS
/// `sourceEventSeqs` is absent (`cancel.spec.ts:499-512` asserts that), and it
/// carries the attempt's `usage` and terminal `replayState` so a cancellation
/// racing the final chunk still retains them (`cancel.spec.ts:520`).
fn[V] ReactLoopAgent::settle_interrupted(
  self : ReactLoopAgent[V],
  turn : Int,
  step : Int,
  request : LoopRequest,
  attempt : AssistantStreamAttempt,
  content : Array[@llm.ContentBlock],
) -> Unit raise {
  let session = self.session()
  let usage = attempt.usage()
  let stream = attempt.stream()
  attempt.settle(@agent.AssistantMessage, fn() raise {
    session.append(
      AssistantMessage({
        turn,
        step,
        message: @llm.create_assistant_message(
          id=(self.ids)(),
          content~,
          provider=request.provider,
          model=request.model,
          replay_state=replay_state_value(attempt.replay_state()),
        ),
        interrupted: true,
        usage,
        stream,
      }),
      surface_op=Append,
    ).seq
  })
}

///|
/// Commit one successful attempt as a durable `assistant/message`, returning
/// the message it committed. Source: `:467-484`.
fn[V] ReactLoopAgent::settle_message(
  self : ReactLoopAgent[V],
  turn : Int,
  step : Int,
  request : LoopRequest,
  attempt : AssistantStreamAttempt,
) -> @llm.Message raise {
  let message = @llm.create_assistant_message(
    id=(self.ids)(),
    content=attempt.blocks(),
    provider=request.provider,
    model=request.model,
    replay_state=replay_state_value(attempt.replay_state()),
  )
  let session = self.session()
  let usage = attempt.usage()
  let stream = attempt.stream()
  attempt.settle(@agent.AssistantMessage, fn() raise {
    session.append(
      AssistantMessage({
        turn,
        step,
        message,
        usage,
        stream,
        interrupted: false,
      }),
      surface_op=Append,
    ).seq
  })
  message
}

///|
/// Read the optional replay state out of a live envelope.
fn replay_state_value(envelope : @llm.ReplayEnvelope?) -> String? {
  match envelope {
    None => None
    Some(envelope) => Some(envelope.response)
  }
}

///|
/// Resolve request config and bind its adapter before admitting model-visible
/// input. Source: `:502-551` `prepareRequest`.
fn[V] ReactLoopAgent::prepare_request(
  self : ReactLoopAgent[V],
  turn : Int,
  step : Int,
  selection : @agent.ModelSelection,
  signal : @agent.CancelSignal,
) -> PreparedRequest raise {
  let session = self.session()
  // The step's captured selection owns the route and effort; persisted
  // controls supply only per-request knobs. Source: `agent.ts:502-523`.
  let options = self.handle.options()
  let declared : @llm.LlmCallConfig = {
    provider: selection.provider,
    model: selection.model,
    reasoning_effort: selection.reasoning_effort,
    temperature: None,
    max_tokens: options.max_tokens,
    stop: None,
  }
  let seed_config : @llm.LlmCallConfig = if self.request_header_logged {
    match session.request_header() {
      Some(header) =>
        {
          ..request_proposal(header),
          provider: selection.provider,
          model: selection.model,
          reasoning_effort: selection.reasoning_effort,
        }
      None => declared
    }
  } else {
    declared
  }
  let proposed = match
    self.dispatch.waterfall_request({ turn, step, signal, }, fn() {
      seed_config
    }) {
    Ok(config) => config
    Err(message) => raise @llm.harness_error(message, "REQUEST_FAILED")
  }
  signal_check(signal)
  if proposed.provider != selection.provider ||
    proposed.model != selection.model {
    raise @llm.harness_error(
      "agent \"\{session.id().value}\": agent/request proposed \"\{proposed.provider}/\{proposed.model}\" after step preparation fixed \"\{selection.provider}/\{selection.model}\"; use agent.model.select() before step preparation",
      "REQUEST_ROUTE",
    )
  }
  if proposed.reasoning_effort != selection.reasoning_effort {
    let proposed_effort = match proposed.reasoning_effort {
      Some(effort) => effort.value
      None => "adapter default"
    }
    let fixed_effort = match selection.reasoning_effort {
      Some(effort) => effort.value
      None => "adapter default"
    }
    raise @llm.harness_error(
      "agent \"\{session.id().value}\": agent/request proposed reasoning effort \"" +
      proposed_effort +
      "\" after step preparation fixed \"" +
      fixed_effort +
      "\"; use agent.model.select() before step preparation",
      "REQUEST_ROUTE",
    )
  }
  // `agent.ts:604` names no `configure`: the loop prepares the proposed config
  // as-is, and per-call control selection is not part of the turn pipeline.
  let prepared = match (self.deps.llm.prepare_call)(proposed, signal, None) {
    Ok(prepared) => prepared
    Err(NoAdapter(_)) => None
    Err(CallFailure(failure)) => raise LoopLlmError::CallFailure(failure)
  }
  signal_check(signal)
  {
    config: match prepared {
      Some(call) => call.config
      None => proposed
    },
    prepared,
  }
}

///|
/// Log the resolved envelope and derive a request from the admitted surface.
/// Source: `:554-619` `buildRequest`.
fn[V] ReactLoopAgent::build_request(
  self : ReactLoopAgent[V],
  config : @llm.LlmCallConfig,
  prepared : PreparedLoopCall?,
  tools : Array[@llm.ToolSchema],
  turn : Int,
  step : Int,
  starts_request_series : Bool,
  signal : @agent.CancelSignal,
) -> LoopRequest raise {
  let session = self.session()
  let generation = surface_generation(session)
  let header = @session.canonical_header({
    config,
    adapter_defaults: match prepared {
      Some(call) => Some(call.adapter_defaults)
      None => None
    },
    tools: if tools.length() > 0 {
      Some(tools.copy())
    } else {
      None
    },
  })
  let baseline = session.request_header()
  let starts_series = starts_request_series ||
    self.request_surface_generation != generation
  // The seq of the header this attempt logged, when it logged one: the
  // developer message below binds every tool addition to it.
  // Source: `:566-583` `headerSeq`.
  let mut header_seq : @session.SessionSeq? = None
  if !self.request_header_logged {
    // The first header carries `starts_series` too: a compaction during the
    // first resumed pre-step must still mark a new series.
    let reason = if baseline is None {
      @session.Initial
    } else {
      @session.Resume
    }
    let logged = session.append(
      RequestHeader({ header, reason, starts_series, }),
    )
    header_seq = Some(logged.seq)
    self.request_header_logged = true
  } else {
    let unchanged = match baseline {
      Some(baseline) => @session.header_equals(baseline, header)
      None => false
    }
    if !unchanged {
      let logged = session.append(
        RequestHeader({ header, reason: @session.Change, starts_series, }),
      )
      header_seq = Some(logged.seq)
    } else if starts_series {
      // `:580-582` writes no `startsSeries` on this arm. The flag is "absent
      // means false" (`session/types.mbt:37`), so the port writes the `false`
      // the absent key encodes — writing `true` here would persist a different
      // payload than TS for the same `reason: series` event.
      let _ = session.append(
        RequestHeader({ header, reason: @session.Series, starts_series: false, }),
      )
    }
  }
  // `:586-598` — after the first header, a changed tool set is logged as an
  // incremental developer message. Additions bind to the header that declares
  // them; removals name only session-local tools and cite no header.
  match baseline {
    Some(previous) =>
      match header_seq {
        Some(seq) => {
          let previous_names : Map[String, Unit] = Map([])
          for tool in previous.tools.unwrap_or([]) {
            previous_names[tool.name] = ()
          }
          let current_names : Map[String, Unit] = Map([])
          for tool in tools {
            current_names[tool.name] = ()
          }
          let additions : Array[@llm.ContentBlock] = []
          for tool in tools {
            if !previous_names.contains(tool.name) {
              additions.push(@llm.ToolAddition(tool.name))
            }
          }
          let removals : Array[@llm.ContentBlock] = []
          for tool in previous.tools.unwrap_or([]) {
            if !current_names.contains(tool.name) {
              removals.push(@llm.ToolRemoval(tool.name))
            }
          }
          if additions.length() > 0 || removals.length() > 0 {
            let content = additions.copy()
            for block in removals {
              content.push(block)
            }
            let _ = session.append(
              DeveloperMessage({
                turn,
                step,
                message: @llm.create_developer_message(
                  id=(self.ids)(),
                  content~,
                  source=@llm.Named("tool-registry", @llm.Undeclared),
                ),
                // Required exactly when additions are present; an
                // additions-free message must not carry one.
                header_seq: if additions.length() > 0 {
                  Some(seq)
                } else {
                  None
                },
              }),
              surface_op=Append,
            )
          }
        }
        None => ()
      }
    None => ()
  }
  self.request_surface_generation = generation
  let context_window = match prepared {
    Some(call) => call.context_window
    None => None
  }
  let system_prompt_update = match prepared {
    Some(call) => call.system_prompt_update
    None => None
  }
  let request_context : @session.RequestContext = {
    provider: config.provider,
    model: config.model,
    context_window,
    system_prompt_update,
  }
  let changed = match session.request_context() {
    None => true
    Some(previous) =>
      previous.provider != request_context.provider ||
      previous.model != request_context.model ||
      previous.context_window != request_context.context_window ||
      previous.system_prompt_update != request_context.system_prompt_update
  }
  if changed {
    let _ = session.append(RequestContextRecord(request_context))
  }
  signal_check(signal)
  {
    provider: config.provider,
    model: config.model,
    reasoning_effort: config.reasoning_effort,
    temperature: config.temperature,
    max_tokens: config.max_tokens,
    stop: config.stop,
    messages: session.derive_messages(),
    // `:665` — read after the developer message above, so this attempt's
    // update is already part of the history the route projects.
    tool_history: session.tool_history(),
    tools: match header.tools {
      Some(schemas) => Some(schemas.copy())
      None => None
    },
  }
}
