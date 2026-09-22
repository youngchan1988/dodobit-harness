// Blackbox tests for the crash-recovery closer synthesis.
// Behavior cases mirror `packages/core/session/tests/repair.spec.ts`.
//
// The spec builds its fixtures with `time: seq`, so the synthetic closers'
// reused timestamp is directly observable; these cases keep that convention.
// One spec helper has no ported counterpart: `SessionSeq(event.seq)` is called
// over every fixture event first, which for a typed `SessionEvent` is a
// compile-time fact.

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
        @llm.ToolResult(block) =>
          match block.content[0] {
            @llm.Text(inner) => inner.text
            _ => ""
          }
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
      assert_eq(data.message.content, [
        @llm.ToolResult({
          tool_call_id: @llm.tool_call_id("call-1"),
          content: [
            text(
              "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed.",
            ),
          ],
          is_error: true,
        }),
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
