// Crash-recovery repair for an interrupted session log. It preserves a fully
// written final turn and supplies the missing tool, step, and turn boundaries
// needed to resume with a provider-valid transcript.
//
// Ported from deepseek-harness `packages/core/session/src/repair.ts` (135
// lines).
//
// Deviations from the TS source:
// - The TS `pendingCalls` is a `Map<ToolCallId, { step, callSeq? }>`, and its
//   iteration order is what orders the synthetic results. A MoonBit `Map`
//   preserves insertion order too (measured), so a map would be a faithful
//   carrier; the port keeps an insertion-ordered association array instead so
//   the in-place `callSeq` update is an explicit slot write rather than a write
//   through a value read back out of a map.
// - `deepFreeze` has no counterpart here (see `util/values.mbt`); the synthetic
//   message is built through `@llm.create_tool_result_message`, which copies the
//   caller's content array, so the port's guarantee is the same one
//   `llm/message.mbt` states: a detached message, not a frozen one.
// - `SessionSeq(seq++)` is `seq_of(next_seq)` with an explicit increment; the TS
//   `SessionSeq` constructor validates, the port's package-private `seq_of`
//   re-admits a value the log already produced, which every seq here is.

///|
/// Recovery code for an assistant tool request that never reached a recorded
/// call start. Source: `repair.ts:15` `TOOL_NOT_STARTED`.
pub const TOOL_NOT_STARTED : String = "TOOL_NOT_STARTED"

///|
/// Recovery code for a recorded tool call whose completed outcome was not
/// durably recorded. Source: `repair.ts:18` `TOOL_OUTCOME_UNKNOWN`.
pub const TOOL_OUTCOME_UNKNOWN : String = "TOOL_OUTCOME_UNKNOWN"

///|
/// Text of the synthetic result for a call that was recorded as started but
/// never settled. Source: `repair.ts:106`.
let outcome_unknown_text : String = "The tool call was interrupted after it was recorded, but no result was durably recorded. Its outcome is unknown. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly."

///|
/// Text of the synthetic result for a call that never reached a recorded start.
/// Source: `repair.ts:107`.
let not_started_text : String = "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed."

///|
/// One assistant-registered call awaiting its result.
///
/// `call_seq` is filled in when a later `tool/call` event for the same id is
/// seen; it is what a synthetic result cites as `sourceEventSeqs`.
/// Source: `repair.ts:34` — the TS `{ step, callSeq? }` map value.
priv struct PendingCall {
  /// Step the assistant message that registered this call belonged to.
  step : Int
  /// Seq of the `tool/call` event recording the call as started, when logged.
  call_seq : Int?
}

///|
/// The open-turn pending-call set, in registration order.
/// Source: `repair.ts:34` `pendingCalls`.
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
  step : Int,
) -> Unit {
  for index, entry in self.entries {
    if entry.0 == call_id {
      self.entries[index] = (entry.0, { step, call_seq: None, })
      return
    }
  }
  self.entries.push((call_id, { step, call_seq: None, }))
}

///|
/// Record the seq of a `tool/call` event for an already pending call, leaving
/// the registration order untouched. Source: `repair.ts:65` `entry.callSeq =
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
        { step: entry.1.step, call_seq: Some(seq), },
      )
      return
    }
  }
}

///|
/// Drop one call from the pending set; a no-op when it was never registered.
/// Source: `repair.ts:71` `pendingCalls.delete(...)`.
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
/// Source: `repair.ts:40` / `:45` / `:51` `pendingCalls.clear()`.
fn PendingCalls::clear(self : PendingCalls) -> Unit {
  self.entries = []
}

///|
/// One synthetic error result answering an assistant tool call the crash left
/// unanswered.
/// Source: `repair.ts:93-125`.
fn closer_tool_result(
  call_id : @llm.ToolCallId,
  step : Int,
  turn : Int,
  time : Int64,
  seq : Int,
  call_seq : Int?,
) -> SessionEvent {
  let started = match call_seq {
    Some(_) => true
    None => false
  }
  let text = if started { outcome_unknown_text } else { not_started_text }
  let message = @llm.create_tool_result_message(
    id=@llm.message_id("interrupted-tool-result-\{call_id.value}-\{seq}"),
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
  let source_event_seqs = match call_seq {
    Some(call_seq) => Some([seq_of(call_seq)])
    None => None
  }
  {
    seq: seq_of(seq),
    time,
    data: ToolResult({ turn, step, message, error: Some(error), meta: None, }),
    ignorable: false,
    surface_op: Some(Append),
    source_event_seqs,
  }
}

///|
/// Return deterministic synthetic events that close an open tail turn. Unmatched
/// calls receive error results first, followed by an open `step/end` and an
/// interrupted `turn/end`; sequences continue the log and timestamps reuse the
/// last real event. A balanced or empty log returns no events.
///
/// Source: `repair.ts:29` `interruptedTurnClosers`. The TS parameter is the
/// loaded durable log — a valid committed prefix, possibly with a crash tail.
pub fn interrupted_turn_closers(
  events : Array[SessionEvent],
) -> Array[SessionEvent] {
  let mut open_turn : Int? = None
  let mut open_step : Int? = None
  // Reset at each turn boundary so earlier calls cannot leak into tail repair.
  // Assistant blocks register calls; later `tool/call` events add their seqs.
  let pending = PendingCalls::new()
  for event in events {
    match event.data {
      TurnStart(data) => {
        open_turn = Some(data.turn)
        open_step = None
        pending.clear()
      }
      TurnEnd(_) => {
        open_turn = None
        open_step = None
        pending.clear()
      }
      StepStart(data) => open_step = Some(data.step)
      StepEnd(_) => {
        pending.clear()
        open_step = None
      }
      // The assistant message carries the tool-call blocks; each is pending
      // until a tool/result event with the same callId is logged.
      AssistantMessage(data) =>
        for block in data.message.content {
          match block {
            ToolCall(call) => pending.set(call.id, data.step)
            _ => ()
          }
        }
      // Cite the `tool/call` seq from the synthetic result.
      ToolCall(data) => pending.mark_started(data.call_id, event.seq.value)
      ToolResult(data) =>
        match data.message.source {
          Tool(call_id) => pending.delete(call_id)
          _ => ()
        }
      // Other event types do not move the turn/step boundary cursor.
      _ => ()
    }
  }
  // Balanced log (no crash mid-turn): nothing to close. An open turn implies
  // `events` is non-empty (its turn/start was logged), so the last event exists.
  let turn = match open_turn {
    None => return []
    Some(turn) => turn
  }
  if events.length() == 0 {
    return []
  }
  // The last real event supplies the seq base and the timestamp for the
  // synthetic closers (reusing the last timestamp keeps them deterministic and
  // never invents a "future" time).
  let last = events[events.length() - 1]
  let mut next_seq = last.seq.value + 1
  let time = last.time
  let closers : Array[SessionEvent] = []
  // Close calls before their step: providers reject dangling assistant calls,
  // and registration order preserves their transcript order.
  for entry in pending.entries {
    let call_id = entry.0
    let step = entry.1.step
    let call_seq = entry.1.call_seq
    closers.push(
      closer_tool_result(call_id, step, turn, time, next_seq, call_seq),
    )
    next_seq = next_seq + 1
  }
  // Close an open step next — a turn/end while a step is open is an invariant
  // violation, so the step's boundary must be synthesized before the turn's.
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
  closers.push({
    seq: seq_of(next_seq),
    time,
    data: TurnEnd({ turn, reason: Interrupted, }),
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  })
  closers
}
