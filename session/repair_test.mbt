// Blackbox tests for the crash-recovery closer synthesis.
// Behavior cases mirror `packages/core/session/tests/repair.spec.ts`.
//
// The spec builds its fixtures with `time: seq`, so the synthetic closers'
// reused timestamp is directly observable; these cases keep that convention.
// One spec helper has no ported counterpart: `SessionSeq(event.seq)` is called
// over every fixture event first, which for a typed `SessionEvent` is a
// compile-time fact.
//
// DOD-29 (A4 gap) coverage map:
// - gap 1 — verbatim `forked` closer wording and its difference from the
//   `interrupted` wording: "pins every closer text verbatim per cause and
//   lifecycle (repair.spec.ts:368)" and "keeps forked and interrupted wording
//   disjoint per lifecycle (new; repair.spec.ts pins text only)".
// - gap 2 — direct `ToolCallRecovery` unit coverage (the spec's
//   `describe('ToolCallRecovery')`, repair.spec.ts:53): every case whose name
//   starts with "ToolCallRecovery".

///|
/// The types of a closer array, for the ordering assertions below.
fn closer_types(closers : Array[@session.SessionEvent]) -> Array[String] {
  closers.map(fn(event) { event.event_type() })
}

///|
/// The seqs of a closer array.
fn closer_seqs(closers : Array[@session.SessionEvent]) -> Array[Int] {
  closers.map(fn(event) { event.seq.value })
}

///|
/// One `assistant/message` content list with a single text block plus one
/// `tool-call` block per id, in order. Source: `repair.spec.ts:71-79`.
fn calling_blocks(
  text_value : String,
  call_ids : Array[String],
) -> Array[@llm.ContentBlock] {
  let blocks : Array[@llm.ContentBlock] = [text(text_value)]
  for call_id in call_ids {
    blocks.push(
      @llm.ToolCall({
        id: @llm.tool_call_id(call_id),
        name: "bash",
        arguments: "{}",
      }),
    )
  }
  blocks
}

///|
/// The first text of a synthetic tool result's nested content, for the
/// guidance-text assertions below.
fn result_text(event : @session.SessionEvent) -> String {
  match event.data {
    @session.ToolResult(data) =>
      match data.message.content[0] {
        @llm.Text(inner) => inner.text
        _ => ""
      }
    _ => ""
  }
}

///|
test "returns nothing for a balanced log (repair.spec.ts:32)" {
  let balanced = [turn_start_at(0, 1, 0L), turn_end_at(1, 1, 1L)]
  assert_eq(@session.interrupted_turn_closers(balanced), [])
}

///|
test "returns nothing for an empty log (repair.spec.ts:40)" {
  assert_eq(@session.interrupted_turn_closers([]), [])
}

///|
test "closes an open turn with no open step (repair.spec.ts:44)" {
  let closers = @session.interrupted_turn_closers([turn_start_at(0, 1, 0L)])
  assert_eq(closer_types(closers), ["turn/end"])
  let end = closers[0]
  assert_eq(end.seq.value, 1)
  assert_eq(
    end.data,
    @session.TurnEnd({ turn: 1, reason: @session.Interrupted, }),
  )
}

///|
test "closes an open step before the turn (repair.spec.ts:53)" {
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 1, 0L),
    step_start_at(1, 1, 1, 1L),
  ])
  assert_eq(closer_types(closers), ["step/end", "turn/end"])
  assert_eq(closer_seqs(closers), [2, 3])
}

///|
test "marks an assistant tool request with no recorded call as not started (repair.spec.ts:63)" {
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 2, 0L),
    step_start_at(1, 2, 1, 1L),
    assistant_blocks_event(
      2,
      2,
      1,
      calling_blocks("calling a tool", ["call-1"]),
      2L,
    ),
  ])
  // tool/result (for the orphaned call) → step/end → turn/end, contiguous seqs.
  assert_eq(closer_types(closers), ["tool/result", "step/end", "turn/end"])
  assert_eq(closer_seqs(closers), [3, 4, 5])
  let result = closers[0]
  match result.data {
    @session.ToolResult(data) => {
      assert_eq(data.turn, 2)
      assert_eq(data.step, 1)
      assert_eq(data.message.source, @llm.Tool(@llm.tool_call_id("call-1")))
      assert_eq(data.message.role, @llm.Tool)
      assert_eq(data.message.tool_call_id, Some(@llm.tool_call_id("call-1")))
      assert_eq(data.message.is_error, Some(true))
      assert_eq(data.message.content, [
        text(
          "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed.",
        ),
      ])
      assert_eq(
        data.error,
        Some({
          name: "ToolNotStartedError",
          code: @session.TOOL_NOT_STARTED,
          reason: None,
        }),
      )
    }
    _ => fail("expected a tool/result closer")
  }
}

///|
test "does NOT synthesize a result for a tool-call that already has one (repair.spec.ts:101)" {
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 2, 0L),
    step_start_at(1, 2, 1, 1L),
    assistant_blocks_event(2, 2, 1, calling_blocks("go", ["call-1"]), 2L),
    tool_result_at(3, 2, 1, "call-1", 3L),
  ])
  // The call is answered, so only the open step + turn need closing.
  assert_eq(closer_types(closers), ["step/end", "turn/end"])
}

///|
test "does NOT synthesize a result after the owning step already closed (repair.spec.ts:132)" {
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 2, 0L),
    step_start_at(1, 2, 1, 1L),
    assistant_blocks_event(2, 2, 1, calling_blocks("go", ["call-1"]), 2L),
    step_end_at(3, 2, 1, 3L),
  ])
  assert_eq(closer_types(closers), ["turn/end"])
  assert_eq(closers[0].seq.value, 4)
}

///|
test "synthesizes results only for the still-open turn, not a committed earlier turn (repair.spec.ts:157)" {
  // Turn 1 completed with its own tool call+result (balanced). Turn 2 crashed
  // with an unanswered call. Only turn 2's call must get a synthetic result.
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 1, 0L),
    step_start_at(1, 1, 1, 1L),
    assistant_blocks_event(2, 1, 1, calling_blocks("first", ["old-call"]), 2L),
    tool_result_at(3, 1, 1, "old-call", 3L),
    step_end_at(4, 1, 1, 4L),
    turn_end_at(5, 1, 5L),
    turn_start_at(6, 2, 6L),
    step_start_at(7, 2, 1, 7L),
    assistant_blocks_event(8, 2, 1, calling_blocks("second", ["new-call"]), 8L),
  ])
  assert_eq(closer_types(closers), ["tool/result", "step/end", "turn/end"])
  let result = closers[0]
  match result.data {
    @session.ToolResult(data) =>
      assert_eq(data.message.source, @llm.Tool(@llm.tool_call_id("new-call")))
    _ => fail("expected a tool/result closer")
  }
}

///|
test "synthesizes a result for each of multiple unanswered calls, in log order (repair.spec.ts:208)" {
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 1, 0L),
    step_start_at(1, 1, 1, 1L),
    assistant_blocks_event(
      2,
      1,
      1,
      calling_blocks("parallel", ["call-a", "call-b"]),
      2L,
    ),
    // call-a got answered before the crash; call-b did not.
    tool_result_at(3, 1, 1, "call-a", 3L),
  ])
  assert_eq(closer_types(closers), ["tool/result", "step/end", "turn/end"])
  let result = closers[0]
  match result.data {
    @session.ToolResult(data) =>
      assert_eq(data.message.source, @llm.Tool(@llm.tool_call_id("call-b")))
    _ => fail("expected a tool/result closer")
  }
}

///|
test "synthesized tool/result carries surfaceOp and sourceEventSeqs when tool/call was logged (repair.spec.ts:242)" {
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 1, 0L),
    step_start_at(1, 1, 1, 1L),
    assistant_blocks_event(2, 1, 1, calling_blocks("go", ["call-1"]), 2L),
    tool_call_at(3, 1, 1, "call-1", 3L),
  ])
  assert_eq(closer_types(closers), ["tool/result", "step/end", "turn/end"])
  let result = closers[0]
  assert_eq(result.surface_op, Some(@session.Append))
  assert_eq(result.source_event_seqs, Some(seqs([3])))
  match result.data {
    @session.ToolResult(data) => {
      assert_eq(
        data.error,
        Some({
          name: "ToolOutcomeUnknownError",
          code: @session.TOOL_OUTCOME_UNKNOWN,
          reason: None,
        }),
      )
      // The synthetic message identity is stable, so a resumed log is
      // byte-stable. Its seq is the closer's own: `last.seq + 1` = 4 here.
      assert_eq(
        data.message.id,
        @llm.message_id("interrupted-tool-result-call-1-4"),
      )
    }
    _ => fail("expected a tool/result closer")
  }
  let guidance = result_text(result)
  assert_true(
    guidance.contains("retry only if the operation is read-only or idempotent"),
  )
  assert_true(guidance.contains("first verify external state or ask the user"))
}

///|
test "handles tool/call without a matching assistant/message entry gracefully (repair.spec.ts:276)" {
  // A raw tool/call with no assistant-registered pending call has nothing to
  // answer; repair still closes the step and turn without synthesizing a result.
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 1, 0L),
    step_start_at(1, 1, 1, 1L),
    tool_call_at(2, 1, 1, "orphan", 2L),
  ])
  assert_eq(closer_types(closers), ["step/end", "turn/end"])
}

///|
test "keeps one pending entry when an assistant re-registers the same call id (new; repair.spec.ts has no such case)" {
  // The TS `pendingCalls` is a `Map`, so a second registration of one call id
  // overwrites in place: the call stays pending ONCE and keeps its original
  // transcript position. The port's association array must do the same, or a
  // step that re-announces a call would synthesize a duplicate result.
  let closers = @session.interrupted_turn_closers([
    turn_start_at(0, 1, 0L),
    step_start_at(1, 1, 1, 1L),
    assistant_blocks_event(2, 1, 1, calling_blocks("first", ["call-1"]), 2L),
    assistant_blocks_event(3, 1, 1, calling_blocks("again", ["call-1"]), 3L),
  ])
  assert_eq(closer_types(closers), ["tool/result", "step/end", "turn/end"])
  assert_eq(closer_seqs(closers), [4, 5, 6])
  match closers[0].data {
    @session.ToolResult(data) =>
      assert_eq(data.message.source, @llm.Tool(@llm.tool_call_id("call-1")))
    _ => fail("expected a tool/result closer")
  }
}

// ---------------------------------------------------------------------------
// DOD-29 gap 1: verbatim closer wording per cause.
// Source: `repair.spec.ts:368` `describe('openTurnClosers model-visible
// wording')`, which pins all four texts as a table. The ported suite already
// pinned `interrupted`/not-started in full; these cases add the two `forked`
// texts and the cross-cause difference so a copy-paste swap cannot pass.
// ---------------------------------------------------------------------------

///|
/// An open turn holding one unanswered assistant call; `started` also logs the
/// `tool/call` that marks the call dispatched. Source: `repair.spec.ts:371`
/// `openCall`.
fn open_call_events(started : Bool) -> Array[@session.SessionEvent] {
  let events : Array[@session.SessionEvent] = [
    turn_start_at(0, 1, 0L),
    step_start_at(1, 1, 1, 1L),
    assistant_blocks_event(2, 1, 1, calling_blocks("go", ["call-1"]), 2L),
  ]
  if started {
    events.push(tool_call_at(3, 1, 1, "call-1", 3L))
  }
  events
}

///|
/// The text of the one synthetic result a closer set leads with, or `""` when
/// the closer set carries no result.
fn closer_guidance(
  events : Array[@session.SessionEvent],
  cause : @session.OpenTurnCloseCause,
) -> String {
  let closers = @session.open_turn_closers(events, cause)
  if closers.length() == 0 {
    return ""
  }
  result_text(closers[0])
}

///|
test "pins every closer text verbatim per cause and lifecycle (repair.spec.ts:368)" {
  let cases : Array[(@session.OpenTurnCloseCause, Bool, String)] = [
    (
      @session.OpenTurnCloseCause::Interrupted,
      false,
      "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed.",
    ),
    (
      @session.OpenTurnCloseCause::Interrupted,
      true,
      "The tool call was interrupted after it was recorded, but no result was durably recorded. Its outcome is unknown. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly.",
    ),
    (
      @session.OpenTurnCloseCause::Forked,
      false,
      "The history inherited by this branch has no record of this tool call starting. The parent session may have executed it after the fork point. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly.",
    ),
    (
      @session.OpenTurnCloseCause::Forked,
      true,
      "The history inherited by this branch records this tool call starting but does not include its result. The parent session may have completed it after the fork point. Decide whether to retry from the tool semantics: retry only if the operation is read-only or idempotent; if it may have side effects, first verify external state or ask the user. Do not retry blindly.",
    ),
  ]
  for entry in cases {
    let (cause, started, expected) = entry
    assert_eq(
      closer_guidance(open_call_events(started), cause),
      expected,
      msg="\{cause.kind()}, started=\{started}",
    )
  }
}

///|
test "keeps forked and interrupted wording disjoint per lifecycle (new; repair.spec.ts pins text only)" {
  // A table that pinned the same strings for both causes would pass while the
  // implementation returned one cause's wording for the other, so the pairs
  // are also asserted to differ, and each cause's identifying claim is
  // checked to be absent from the other's text.
  let interrupted_started = closer_guidance(
    open_call_events(true),
    @session.OpenTurnCloseCause::Interrupted,
  )
  let interrupted_not_started = closer_guidance(
    open_call_events(false),
    @session.OpenTurnCloseCause::Interrupted,
  )
  let forked_started = closer_guidance(
    open_call_events(true),
    @session.OpenTurnCloseCause::Forked,
  )
  let forked_not_started = closer_guidance(
    open_call_events(false),
    @session.OpenTurnCloseCause::Forked,
  )

  assert_true(interrupted_started != forked_started)
  assert_true(interrupted_not_started != forked_not_started)
  // The lifecycle halves stay distinct inside one cause too.
  assert_true(interrupted_started != interrupted_not_started)
  assert_true(forked_started != forked_not_started)

  // `forked` speaks about inherited history and never claims a live
  // interruption; `interrupted` never speaks about the fork cut.
  assert_false(forked_started.contains("interrupted"))
  assert_false(forked_not_started.contains("interrupted"))
  assert_false(interrupted_started.contains("inherited by this branch"))
  assert_false(interrupted_not_started.contains("inherited by this branch"))

  // One phrase per text that only the right (cause, lifecycle) cell carries.
  assert_true(
    forked_started.contains(
      "records this tool call starting but does not include its result",
    ),
  )
  assert_true(
    forked_not_started.contains("has no record of this tool call starting"),
  )
  assert_true(interrupted_started.contains("interrupted after it was recorded"))
  assert_true(
    interrupted_not_started.contains(
      "interrupted before the Harness recorded it as started",
    ),
  )
}

// ---------------------------------------------------------------------------
// DOD-29 gap 2: direct `ToolCallRecovery` unit coverage.
// Source: `repair.spec.ts:53` `describe('ToolCallRecovery')`, whose cases drive
// the struct through `observe`/`results` instead of `open_turn_closers`.
// ---------------------------------------------------------------------------

///|
/// The call id a synthetic tool result answers, panicking on any other event.
fn result_call_id(event : @session.SessionEvent) -> String {
  match event.data {
    @session.ToolResult(data) =>
      match data.message.source {
        @llm.Tool(call_id) => call_id.value
        _ => {
          println("expected a tool-sourced result")
          panic()
        }
      }
    _ => {
      println("expected a tool/result event")
      panic()
    }
  }
}

///|
/// The recovery code a synthetic tool result carries, `""` when it has none.
fn result_error_code(event : @session.SessionEvent) -> String {
  match event.data {
    @session.ToolResult(data) =>
      match data.error {
        Some(error) => error.code
        None => ""
      }
    _ => ""
  }
}

///|
/// The message id of a synthetic tool result.
fn result_message_id(event : @session.SessionEvent) -> String {
  match event.data {
    @session.ToolResult(data) => data.message.id.value
    _ => ""
  }
}

///|
/// The turn a synthetic tool result is scoped to.
fn result_turn(event : @session.SessionEvent) -> Int {
  match event.data {
    @session.ToolResult(data) => data.turn
    _ => -1
  }
}

///|
/// The step a synthetic tool result is scoped to.
fn result_step(event : @session.SessionEvent) -> Int {
  match event.data {
    @session.ToolResult(data) => data.step
    _ => -1
  }
}

///|
/// A `tool/result` for the acknowledgement cases, which vary the surface
/// marker and the turn/step the result claims.
fn recovery_result(
  at : Int,
  turn : Int,
  step : Int,
  call_id : String,
  time : Int64,
  op? : @session.SurfaceOp = @session.Append,
) -> @session.SessionEvent {
  event(
    at,
    @session.ToolResult({
      turn,
      step,
      message: tool_result_message("m\{at}", call_id, "old result", false),
      error: None,
      meta: None,
    }),
    time~,
    op~,
  )
}

///|
/// The assistant message registering `ids` as tool calls in turn 3 step 2, the
/// fixture `repair.spec.ts:54` uses, at seq 21 / time 110.
fn live_tool_requests(ids : Array[String]) -> @session.SessionEvent {
  assistant_blocks_event(21, 3, 2, calling_blocks("working", ids), 110L)
}

///|
test "ToolCallRecovery observes a live step and retains repairs until their commits arrive (repair.spec.ts:54)" {
  let recovery = @session.ToolCallRecovery::new()
  // An empty log has no seq/time to build on.
  assert_eq(recovery.results(), [])
  recovery.observe(step_start_at(20, 3, 2, 100L))
  recovery.observe(live_tool_requests(["started", "pending"]))
  recovery.observe(tool_call_at(22, 3, 2, "started", 120L))

  let results = recovery.results()
  // Results extend the log contiguously from the last observed seq, in
  // assistant registration order, and reuse that event's time.
  assert_eq(results.map(fn(event) { event.seq.value }), [23, 24])
  assert_eq(results.map(fn(event) { event.time }), [120L, 120L])
  assert_eq(results.map(result_call_id), ["started", "pending"])
  assert_eq(results.map(result_turn), [3, 3])
  assert_eq(results.map(result_step), [2, 2])
  assert_eq(results.map(result_error_code), [
    @session.TOOL_OUTCOME_UNKNOWN,
    @session.TOOL_NOT_STARTED,
  ])
  // The default cause is `interrupted`, and each id cites its own seq.
  assert_eq(results.map(result_message_id), [
    "interrupted-tool-result-started-23", "interrupted-tool-result-pending-24",
  ])
  assert_eq(results[0].source_event_seqs, Some(seqs([22])))
  assert_eq(results[1].source_event_seqs, None)
  assert_eq(results.map(fn(event) { event.surface_op }), [
    Some(@session.Append),
    Some(@session.Append),
  ])

  // `results()` is pure: it neither consumes nor duplicates pending state.
  assert_eq(recovery.results(), results)

  // Committing a repair acknowledges exactly its own call, so a caller that
  // commits one result at a time sees the remainder shrink.
  recovery.observe(results[0])
  assert_eq(recovery.results().map(result_call_id), ["pending"])
  recovery.observe(results[1])
  assert_eq(recovery.results(), [])
}

///|
test "ToolCallRecovery discards pending requests at every turn and step boundary (repair.spec.ts:84)" {
  let boundaries : Array[@session.SessionEvent] = [
    turn_start_at(30, 3, 300L),
    turn_end_at(31, 3, 310L),
    step_end_at(32, 3, 2, 320L),
  ]
  for boundary in boundaries {
    let recovery = @session.ToolCallRecovery::new()
    recovery.observe(live_tool_requests(["call-1"]))
    assert_eq(recovery.results().map(result_call_id), ["call-1"])
    recovery.observe(boundary)
    assert_eq(
      recovery.results(),
      [],
      msg="\{boundary.event_type()} must clear pending requests",
    )
  }
}

///|
test "ToolCallRecovery acknowledges a call only for an append result in its own turn and step (repair.spec.ts:88)" {
  let cases : Array[(String, @session.SessionEvent)] = [
    // A surface replacement rewrites an already-answered call.
    (
      "replacement",
      recovery_result(22, 3, 2, "started", 120L, op=replace(10, 10)),
    ),
    // A same-id result from another turn says nothing about this request.
    (
      "other turn",
      recovery_result(22, 2, 2, "started", 120L, op=@session.Append),
    ),
    (
      "other step",
      recovery_result(22, 3, 1, "started", 120L, op=@session.Append),
    ),
    // A result whose message is not tool-sourced names no call to answer.
    (
      "foreign source",
      event(
        22,
        @session.ToolResult({
          turn: 3,
          step: 2,
          message: user_message("m22", "not a tool result"),
          error: None,
          meta: None,
        }),
        op=@session.Append,
      ),
    ),
    // A result for a call this recovery never registered leaves it alone.
    (
      "unknown call",
      recovery_result(22, 3, 2, "ghost", 120L, op=@session.Append),
    ),
  ]
  for entry in cases {
    let (label, result) = entry
    let recovery = @session.ToolCallRecovery::new()
    recovery.observe(live_tool_requests(["started", "pending"]))
    recovery.observe(result)
    let remaining = recovery.results().map(result_call_id)
    assert_true(
      remaining == ["started", "pending"],
      msg="\{label} must not acknowledge the pending call",
    )
  }
}

///|
test "ToolCallRecovery returns no results without observed events or pending requests (repair.spec.ts:54)" {
  let unobserved = @session.ToolCallRecovery::new()
  assert_eq(unobserved.results(), [])
  let quiet = @session.ToolCallRecovery::new()
  quiet.observe(turn_start_at(0, 1, 0L))
  quiet.observe(step_start_at(1, 1, 1, 1L))
  // An assistant message with no tool-call block registers nothing.
  quiet.observe(assistant_blocks_event(2, 1, 1, [text("no calls")], 2L))
  assert_eq(quiet.results(), [])
}

///|
test "ToolCallRecovery selects the result prefix from its close cause (repair.spec.ts:117)" {
  let cases : Array[(@session.OpenTurnCloseCause, String)] = [
    (
      @session.OpenTurnCloseCause::Interrupted,
      "interrupted-tool-result-call-1-22",
    ),
    (@session.OpenTurnCloseCause::Forked, "forked-tool-result-call-1-22"),
  ]
  for entry in cases {
    let (cause, expected) = entry
    let recovery = @session.ToolCallRecovery::for_cause(cause)
    recovery.observe(live_tool_requests(["call-1"]))
    assert_eq(
      recovery.results().map(result_message_id),
      [expected],
      msg="\{cause.kind()} cause selects its own id prefix",
    )
  }
}
