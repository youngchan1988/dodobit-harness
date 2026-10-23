// Pending tool-result recovery shared by failed live steps, interrupted logs,
// and fork seeds. Tail repair preserves closed steps and supplies only missing
// tool results and lifecycle boundaries, with cause-specific retry guidance.
//
// Ported from deepseek-harness `packages/core/session/src/repair.ts` (211
// lines).
//
// Deviations from the TS source:
// - The TS `pendingCalls` is a `Map<ToolCallId, { turn, step, callSeq? }>`, and
//   its iteration order is what orders the synthetic results. A MoonBit `Map`
//   preserves insertion order too (measured), so a map would be a faithful
//   carrier; the port keeps an insertion-ordered association array instead so
//   the in-place `callSeq` update is an explicit slot write rather than a
//   write through a value read back out of a map.
// - `deepFreeze` has no counterpart here (see `util/values.mbt`); the
//   synthetic message is built through `@llm.create_tool_result_message`,
//   which copies the caller's content array, so the port's guarantee is the
//   same one `llm/message.mbt` states: a detached message, not a frozen one.
// - `SessionSeq(seq++)` is `seq_of(next_seq)` with an explicit increment; the
//   TS `SessionSeq` constructor validates, the port's package-private `seq_of`
//   re-admits a value the log already produced, which every seq here is.
// - The TS `ToolCallRecovery` keeps its `cause` constructor-private; the port
//   takes it at construction the same way, with `Interrupted` the default
//   (`ToolCallRecovery::new()`), matching `repair.ts:65`.

///|
/// Recovery code for an assistant tool request that never reached a recorded
/// call start. Source: `repair.ts:15` `TOOL_NOT_STARTED`.
pub const TOOL_NOT_STARTED : String = "TOOL_NOT_STARTED"

///|
/// Recovery code for a recorded tool call whose completed outcome was not
/// durably recorded. Source: `repair.ts:18` `TOOL_OUTCOME_UNKNOWN`.
pub const TOOL_OUTCOME_UNKNOWN : String = "TOOL_OUTCOME_UNKNOWN"

///|
/// Why an open tail turn is closed with synthetic events: `Interrupted` is
/// crash recovery over a persisted log; `Forked` is a fork seed cut inside
/// the source's open turn. The cause selects the synthetic `turn/end` reason,
/// the model-visible wording of synthetic error tool results, and the
/// deterministic synthetic message-id prefix. The error codes
/// (`TOOL_NOT_STARTED` / `TOOL_OUTCOME_UNKNOWN`) are shared: both causes
/// state the same fact about the call's recorded lifecycle.
/// Source: `repair.ts:21` `OpenTurnCloseCause`.
pub(all) enum OpenTurnCloseCause {
  Interrupted
  Forked
} derive(Eq, Debug)

///|
/// Model-visible wording of the synthetic error tool results, keyed by cause.
/// The exact strings are pinned by `repair.spec.ts`'s wording table — they
/// are what a model reads, so they change only with a compatibility review.
/// Source: `repair.ts:33` `CLOSER_TEXT`.
fn closer_started_text(cause : OpenTurnCloseCause) -> String {
  match cause {
    OpenTurnCloseCause::Interrupted =>
      "The tool call was interrupted after it was recorded, but no result was durably recorded. Its outcome is unknown. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly."
    OpenTurnCloseCause::Forked =>
      "The history inherited by this branch records this tool call starting but does not include its result. The parent session may have completed it after the fork point. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly."
  }
}

///|
/// Model-visible wording for a call with no recorded start, keyed by cause.
/// Source: `repair.ts:33` `CLOSER_TEXT`.
fn closer_not_started_text(cause : OpenTurnCloseCause) -> String {
  match cause {
    OpenTurnCloseCause::Interrupted =>
      "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed."
    OpenTurnCloseCause::Forked =>
      "The history inherited by this branch has no record of this tool call starting. The parent session may have executed it after the fork point. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly."
  }
}

///|
/// One assistant-registered call awaiting its result.
///
/// `call_seq` is filled in when a later `tool/call` event for the same id is
/// seen; it is what a synthetic result cites as `sourceEventSeqs`.
/// Source: `repair.ts:75` — the TS `{ turn, step, callSeq? }` map value.
priv struct PendingCall {
  /// Turn the assistant message that registered this call belonged to.
  turn : Int
  /// Step the assistant message that registered this call belonged to.
  step : Int
  /// Seq of the `tool/call` event recording the call as started, when logged.
  call_seq : Int?
}

///|
/// The open pending-call set, in registration order.
/// Source: `repair.ts:74` `pendingCalls`.
priv struct PendingCalls {
  /// Insertion-ordered `(call id, pending call)` pairs.
  mut entries : Array[(@llm.ToolCallId, PendingCall)]
}

///|
/// An empty pending set.
fn PendingCalls::new() -> PendingCalls {
  { entries: [], }
}

///|
/// Register one assistant tool-call block as pending, replacing any earlier
/// registration of the same id — the TS `Map.set` does the same.
fn PendingCalls::set(
  self : PendingCalls,
  call_id : @llm.ToolCallId,
  turn : Int,
  step : Int,
) -> Unit {
  for index, entry in self.entries {
    if entry.0 == call_id {
      self.entries[index] = (entry.0, { turn, step, call_seq: None, })
      return
    }
  }
  self.entries.push((call_id, { turn, step, call_seq: None, }))
}

///|
/// Record the seq of a `tool/call` event for an already pending call, leaving
/// the registration order untouched. Source: `repair.ts:96` `entry.callSeq =
/// event.seq`.
fn PendingCalls::mark_started(
  self : PendingCalls,
  call_id : @llm.ToolCallId,
  seq : Int,
) -> Unit {
  for index, entry in self.entries {
    if entry.0 == call_id {
      self.entries[index] = (
        entry.0,
        { turn: entry.1.turn, step: entry.1.step, call_seq: Some(seq), },
      )
      return
    }
  }
}

///|
/// Drop one call from the pending set; a no-op when it was never registered.
/// Source: `repair.ts:101` `pendingCalls.delete(...)`.
fn PendingCalls::delete(self : PendingCalls, call_id : @llm.ToolCallId) -> Unit {
  let kept : Array[(@llm.ToolCallId, PendingCall)] = []
  for entry in self.entries {
    if entry.0 != call_id {
      kept.push(entry)
    }
  }
  self.entries = kept
}

///|
/// Drop every pending call, resetting the set at a turn or step boundary.
/// Source: `repair.ts:88` / `:89` / `:91` `pendingCalls.clear()`.
fn PendingCalls::clear(self : PendingCalls) -> Unit {
  self.entries = []
}

///|
/// Track unanswered assistant tool requests from one Session's committed
/// events. Observe from the start of the owned step or replay prefix, and
/// recover before its step closes. This state retains pending identities, not
/// event history.
/// Source: `repair.ts:70` `ToolCallRecovery`.
pub(all) struct ToolCallRecovery {
  /// The owning close operation: selects result wording, the message-id
  /// prefix, and — through `open_turn_closers` — the turn-ending reason.
  cause : OpenTurnCloseCause
  /// Calls awaiting their result, in assistant order.
  priv pending : PendingCalls
  /// The latest observed event's seq and time.
  priv mut last : (Int, Int64)?
}

///|
/// One interrupted-cause recovery, the live/crash default.
/// Source: `repair.ts:65` — the default constructor argument.
pub fn ToolCallRecovery::new() -> ToolCallRecovery {
  {
    cause: OpenTurnCloseCause::Interrupted,
    pending: PendingCalls::new(),
    last: None,
  }
}

///|
/// One recovery for an explicit close cause (fork-seed construction supplies
/// `Forked`).
pub fn ToolCallRecovery::for_cause(
  cause : OpenTurnCloseCause,
) -> ToolCallRecovery {
  { cause, pending: PendingCalls::new(), last: None, }
}

///|
/// Consume the next committed event; closed steps and turn boundaries discard
/// pending requests.
/// @param event - the next event from the same Session, in sequence order.
/// Source: `repair.ts:84` `observe`.
pub fn ToolCallRecovery::observe(
  self : ToolCallRecovery,
  event : SessionEvent,
) -> Unit {
  self.last = Some((event.seq.value, event.time))
  match event.data {
    TurnStart(_) | TurnEnd(_) | StepEnd(_) => self.pending.clear()
    AssistantMessage(data) =>
      for block in data.message.content {
        match block {
          @llm.ToolCall(call) => self.pending.set(call.id, data.turn, data.step)
          _ => ()
        }
      }
    ToolCall(data) => self.pending.mark_started(data.call_id, event.seq.value)
    ToolResult(data) => {
      let call_id = match data.message.source {
        @llm.Tool(call_id) => call_id
        _ => return
      }
      let mut found : PendingCall? = None
      for entry in self.pending.entries {
        if entry.0 == call_id {
          found = Some(entry.1)
        }
      }
      match found {
        Some(entry) =>
          // Only an append-origin result for the SAME turn/step answers the
          // pending request: a surface replacement is a rewrite of an
          // already-answered call, and a same-id result from another
          // turn/step must not acknowledge this one.
          if event.surface_op is Some(Append) &&
            entry.turn == data.turn &&
            entry.step == data.step {
            self.pending.delete(call_id)
          }
        None => ()
      }
    }
    // SessionEvent is merge-extensible; unrelated events retain pending
    // requests.
    _ => ()
  }
}

///|
/// Build conservative error results in assistant order without changing
/// tracked state. Sequences follow the latest observed event and timestamps
/// reuse its time. Callers commit the results and observe those commits
/// before recovering again.
/// @returns pending tool-result events, empty when no request remains
///   unanswered.
/// Source: `repair.ts:117` `results`.
pub fn ToolCallRecovery::results(
  self : ToolCallRecovery,
) -> Array[SessionEvent] {
  let (base_seq, time) = match self.last {
    None => return []
    Some(last) => last
  }
  let mut next_seq = base_seq + 1
  let results : Array[SessionEvent] = []
  // Close calls before their step: providers reject dangling assistant calls,
  // and registration order preserves their transcript order.
  for entry in self.pending.entries {
    let (call_id, pending) = entry
    let started = pending.call_seq is Some(_)
    let text = if started {
      closer_started_text(self.cause)
    } else {
      closer_not_started_text(self.cause)
    }
    let seq = next_seq
    next_seq = next_seq + 1
    let message = @llm.create_tool_result_message(
      id=@llm.message_id(
        "\{self.cause.kind()}-tool-result-\{call_id.value}-\{seq}",
      ),
      input={ call_id, content: [@llm.Text({ text, })], is_error: true, },
    )
    let error : ToolErrorInfo = if started {
      {
        name: "ToolOutcomeUnknownError",
        code: TOOL_OUTCOME_UNKNOWN,
        reason: None,
      }
    } else {
      { name: "ToolNotStartedError", code: TOOL_NOT_STARTED, reason: None, }
    }
    let source_event_seqs = match pending.call_seq {
      Some(call_seq) => Some([seq_of(call_seq)])
      None => None
    }
    results.push({
      seq: seq_of(seq),
      time,
      data: ToolResult({
        turn: pending.turn,
        step: pending.step,
        message,
        error: Some(error),
        meta: None,
      }),
      ignorable: false,
      surface_op: Some(Append),
      source_event_seqs,
    })
  }
  results
}

///|
/// The cause spelling used in synthetic message ids and the turn/end reason.
/// Source: `repair.ts:128` `` `${this.cause.kind}-tool-result-...` `` and
/// `repair.ts:178` `reason: { kind: cause.kind }`.
pub fn OpenTurnCloseCause::kind(self : OpenTurnCloseCause) -> String {
  match self {
    OpenTurnCloseCause::Interrupted => "interrupted"
    OpenTurnCloseCause::Forked => "forked"
  }
}

///|
/// Return deterministic synthetic events that close an open tail turn.
/// Unmatched calls receive error results first, followed by an open `step/end`
/// and a cause-specific `turn/end`; sequences continue the log and timestamps
/// reuse the last real event. A balanced or empty log returns no events.
///
/// @param events - the loaded durable log to scan (a valid committed prefix,
///   possibly with a crash tail).
/// @param cause - the owning close operation: selects result wording and the
///   turn-ending reason.
/// @returns the synthetic closer events to append after `events`, in order;
///   empty when the log is already balanced.
/// Source: `repair.ts:52` `openTurnClosers`.
pub fn open_turn_closers(
  events : Array[SessionEvent],
  cause : OpenTurnCloseCause,
) -> Array[SessionEvent] {
  let mut open_turn : Int? = None
  let mut open_step : Int? = None
  let recovery = ToolCallRecovery::for_cause(cause)
  for event in events {
    recovery.observe(event)
    match event.data {
      TurnStart(data) => {
        open_turn = Some(data.turn)
        open_step = None
      }
      TurnEnd(_) => {
        open_turn = None
        open_step = None
      }
      StepStart(data) => open_step = Some(data.step)
      StepEnd(_) => open_step = None
      // Other event types do not move the turn/step boundary cursor.
      _ => ()
    }
  }
  // Balanced log (no open tail turn): nothing to close. An open turn implies
  // `events` is non-empty (its turn/start was logged), so the last event
  // exists.
  let turn = match open_turn {
    None => return []
    Some(turn) => turn
  }
  if events.length() == 0 {
    return []
  }
  let last = events[events.length() - 1]
  // The last real event supplies the seq base and the timestamp for the
  // synthetic closers (reusing the last timestamp keeps them deterministic
  // and never invents a "future" time).
  let closers = recovery.results()
  let mut next_seq = last.seq.value + closers.length() + 1
  let time = last.time
  // Close an open step before its turn.
  match open_step {
    Some(step) => {
      closers.push({
        seq: seq_of(next_seq),
        time,
        data: StepEnd({ turn, step, }),
        ignorable: false,
        surface_op: None,
        source_event_seqs: None,
      })
      next_seq = next_seq + 1
    }
    None => ()
  }
  let reason = match cause {
    OpenTurnCloseCause::Interrupted => TurnEndReason::Interrupted
    OpenTurnCloseCause::Forked => TurnEndReason::Forked
  }
  closers.push({
    seq: seq_of(next_seq),
    time,
    data: TurnEnd({ turn, reason, }),
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  })
  closers
}

///|
/// Crash-recovery entry point: synthetic closers that balance a persisted log
/// whose tail turn was interrupted. Used by crash-recovery callers; fork
/// seeds receive their `forked`-cause closers through `build_fork_seed` in
/// `fork.mbt`.
///
/// @param events - the persisted log to scan, possibly ending inside an open
///   turn.
/// @returns the synthetic `interrupted` closer events to append after
///   `events`; empty when the log is already balanced.
/// Source: `repair.ts:199` `interruptedTurnClosers`.
pub fn interrupted_turn_closers(
  events : Array[SessionEvent],
) -> Array[SessionEvent] {
  open_turn_closers(events, OpenTurnCloseCause::Interrupted)
}
