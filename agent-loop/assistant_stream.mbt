// Process-local assistant attempt framing and durable stream accumulation.
//
// Ported from deepseek-harness `packages/core/agent-loop/src/assistant-stream.ts`
// (140 lines), the `AssistantStreamAttempt` class.
//
// # Deviations from the TS source, all deliberate
//
// **`Date.now()` is an injected clock.** `assistant-stream.ts:61` stamps each
// pushed chunk with `Date.now()` before the accumulator sees it, so the
// durable stream's run compaction keys on wall-clock gaps. The port takes a
// `clock : () -> Int64` (defaulting to `@session.default_session_clock`, the
// same seam `SessionStore` already exposes) so a test can drive the gaps
// deterministically instead of observing whatever the host clock happens to
// return. The value flows to exactly the same place.
//
// **`settle` reports the append's failure by re-raising it.** `:82-88` catches
// the append failure only to call `this.abandon()` before rethrowing. A
// MoonBit `try`/`catch` re-raises with `raise error`, so the observable
// contract — abandonment is published first, the original error reaches the
// caller unchanged — is identical. TS's `AggregateError` wrapping lives in
// `agent.ts`, not here.
//
// **`attemptId` is a concatenated brand.** `:45` builds `LlmAttemptId` from a
// template literal `` `${sessionId}:${attempt}` ``. The port's
// `@llm.llm_attempt_id` takes the same string, so the only difference is that
// the session id is read through its brand's `value`.
//
// **The accessors are methods, not getters.** `ended`, `stream`, `usage`,
// `finish`, and `replayState` are TS getters. MoonBit has no property syntax
// on a struct, so each is a zero-argument method; `blocks()` and
// `interruptedBlocks()` were methods in TS already and keep their shape.

///|
/// Folds one model attempt into one compact stream plus ordered transient
/// frames. Source: `assistant-stream.ts:18` `AssistantStreamAttempt`.
pub struct AssistantStreamAttempt {
  priv accumulator : @llm.AssistantStreamAccumulator
  priv assembler : @llm.BlockAssembler
  priv mut index : Int
  priv mut terminal : Bool
  /// Whether the Start frame was published. The live-feed export opens the
  /// attempt on first delivery, so the loop can no longer assume `start()`
  /// only runs after the seam returns.
  priv mut start_published : Bool
  /// Attempt identity unique within this Agent lifecycle.
  priv attempt_id : @llm.LlmAttemptId
  priv turn_value : Int
  priv step_value : Int
  /// Allocates the next emitted frame revision.
  priv next_revision : () -> Int
  /// Agent-scoped notification publisher.
  priv emit : (@agent.AssistantStreamFrame) -> Unit
  /// Wall-clock source for one pushed chunk.
  priv clock : () -> Int64
}

///|
/// Create an attempt.
///
/// - `session_id` — identity embedded only in the Agent-lifecycle-local attempt
///   id.
/// - `attempt` — attached-Session-local attempt counter.
/// - `next_revision` — allocates the next emitted frame revision.
/// - `turn` / `step` — durable turn and step owning the request.
/// - `emit` — agent-scoped notification publisher.
/// - `clock` — wall-clock source, defaulting to the session clock.
pub fn AssistantStreamAttempt::new(
  session_id~ : @session.SessionId,
  attempt~ : Int,
  next_revision~ : () -> Int,
  turn~ : Int,
  step~ : Int,
  emit~ : (@agent.AssistantStreamFrame) -> Unit,
  clock? : () -> Int64,
) -> AssistantStreamAttempt {
  {
    accumulator: @llm.AssistantStreamAccumulator::new(),
    assembler: @llm.BlockAssembler::new(),
    index: 0,
    terminal: false,
    start_published: false,
    attempt_id: @llm.llm_attempt_id(
      session_id.value + ":" + attempt.to_string(),
    ),
    turn_value: turn,
    step_value: step,
    next_revision,
    emit,
    clock: clock.unwrap_or(@session.default_session_clock),
  }
}

///|
/// The attempt identity. Source: `:24` `readonly attemptId`.
pub fn AssistantStreamAttempt::attempt_id(
  self : AssistantStreamAttempt,
) -> @llm.LlmAttemptId {
  self.attempt_id
}

///|
/// The durable turn owning the request. Source: `:41` `readonly turn`.
pub fn AssistantStreamAttempt::turn(self : AssistantStreamAttempt) -> Int {
  self.turn_value
}

///|
/// The durable step owning the request. Source: `:42` `readonly step`.
pub fn AssistantStreamAttempt::step(self : AssistantStreamAttempt) -> Int {
  self.step_value
}

///|
/// Whether this started attempt has emitted its terminal frame.
/// Source: `:27` `get ended`.
pub fn AssistantStreamAttempt::ended(self : AssistantStreamAttempt) -> Bool {
  self.terminal
}

///|
/// Whether the opening marker has been published. Mirrors `ended` for the
/// live-feed path, where the export may open the attempt before the seam
/// returns.
pub fn AssistantStreamAttempt::started(self : AssistantStreamAttempt) -> Bool {
  self.start_published
}

///|
/// Publish the opening marker before the first delivered chunk.
/// Source: `:49-57` `start`.
pub fn AssistantStreamAttempt::start(self : AssistantStreamAttempt) -> Unit {
  if self.start_published {
    return
  }
  self.start_published = true
  (self.emit)(
    @agent.Start({
      attempt_id: self.attempt_id,
      revision: (self.next_revision)(),
      turn: self.turn_value,
      step: self.step_value,
    }),
  )
}

///|
/// Snapshot one chunk once, then feed durable compaction, assembly, and live
/// publication. Source: `:60-71` `push`.
pub fn AssistantStreamAttempt::push(
  self : AssistantStreamAttempt,
  chunk : @llm.StreamChunk,
) -> Unit {
  let timed = self.accumulator.push({ time: (self.clock)(), chunk, })
  self.assembler.push(timed.chunk)
  let index = self.index
  self.index = self.index + 1
  (self.emit)(
    @agent.Chunk({
      attempt_id: self.attempt_id,
      revision: (self.next_revision)(),
      index,
      time: timed.time,
      chunk: timed.chunk,
    }),
  )
}

///|
/// Publish terminal settlement after the matching durable event commits.
///
/// `append` is the synchronous durable append returning its committed seq.
/// Source: `:78-97` `settle`.
pub fn AssistantStreamAttempt::settle(
  self : AssistantStreamAttempt,
  event_type : @agent.CommittedEventType,
  append : () -> @session.SessionSeq raise,
) -> Unit raise {
  errdefer self.abandon()
  let seq = append()
  self.terminal = true
  (self.emit)(
    @agent.End({
      attempt_id: self.attempt_id,
      revision: (self.next_revision)(),
      index: self.index,
      outcome: @agent.Committed(event_type, seq),
    }),
  )
}

///|
/// Publish abandonment when no durable attempt event can be committed.
/// Source: `:100-109` `abandon`.
pub fn AssistantStreamAttempt::abandon(self : AssistantStreamAttempt) -> Unit {
  self.terminal = true
  (self.emit)(
    @agent.End({
      attempt_id: self.attempt_id,
      revision: (self.next_revision)(),
      index: self.index,
      outcome: @agent.Abandoned,
    }),
  )
}

///|
/// Exact compact stream for the final durable event.
/// Source: `:112-114` `get stream`.
pub fn AssistantStreamAttempt::stream(
  self : AssistantStreamAttempt,
) -> Array[@llm.AssistantStreamRecord] {
  self.accumulator.snapshot()
}

///|
/// Canonical completed-message blocks from the same chunks.
/// Source: `:117-119` `blocks`.
pub fn AssistantStreamAttempt::blocks(
  self : AssistantStreamAttempt,
) -> Array[@llm.ContentBlock] {
  self.assembler.blocks()
}

///|
/// Safe visible prefix when cancellation interrupts the attempt.
/// Source: `:122-124` `interruptedBlocks`.
pub fn AssistantStreamAttempt::interrupted_blocks(
  self : AssistantStreamAttempt,
) -> Array[@llm.ContentBlock] {
  self.assembler.interrupted_blocks()
}

///|
/// Latest adapter-reported usage in the stream.
/// Source: `:127-129` `get usage`.
pub fn AssistantStreamAttempt::usage(
  self : AssistantStreamAttempt,
) -> @llm.TokenUsage? {
  self.assembler.usage()
}

///|
/// Terminal reason, defaulting to stop when the stream omitted one.
/// Source: `:132-134` `get finish`.
pub fn AssistantStreamAttempt::finish(
  self : AssistantStreamAttempt,
) -> @llm.FinishReason {
  self.assembler.finish()
}

///|
/// Replay state carried by the terminal finish record.
/// Source: `:137-139` `get replayState`.
pub fn AssistantStreamAttempt::replay_state(
  self : AssistantStreamAttempt,
) -> @llm.ReplayEnvelope? {
  self.assembler.replay_state()
}
