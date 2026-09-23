// Blackbox tests for the assistant attempt's transient framing and its durable
// stream accumulation.
//
// `AssistantStreamAttempt` has no spec of its own in the TS repository: the
// class is exercised only through the agent loop that drives it
// (`packages/core/agent-loop/src/agent.ts:381-495`), which is not ported yet.
// Every case below therefore cites the line of
// `packages/core/agent-loop/src/assistant-stream.ts` it pins, and the fixtures
// come from `support_test.mbt`.

///|
/// One admitted durable position, standing in for the seq a session append
/// hands back to `settle`.
fn session_position(value : Int) -> @session.SessionSeq {
  match @session.session_seq(value) {
    Ok(seq) => seq
    Err(message) => abort(message)
  }
}

///|
/// A clock whose every reading is a function of how many chunks have been
/// pushed, not of the host clock.
///
/// This is the seam the port adds where the TS source reads `Date.now()`
/// (`assistant-stream.ts:61`); the same scripted readings must produce the
/// same timestamps on every run.
fn stepping_clock(start : Int64, step : Int64) -> () -> Int64 {
  let now : Ref[Int64] = { val: start - step, }
  fn() {
    now.val = now.val + step
    now.val
  }
}

///|
/// The usage one pushed `Usage` chunk reports.
fn usage_of(input : Int, output : Int) -> @llm.TokenUsage {
  {
    input_tokens: input,
    output_tokens: output,
    total_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
    reasoning_tokens: None,
  }
}

///|
/// One attempt publishing into `log`, numbered the way the loop numbers them:
/// session `session-a`, attempt `3`, turn `2`, step `1`, revisions from 1, and
/// a clock reading 1000 ms then 1010 ms, 1020 ms, …
fn attempt_into(log : FrameLog) -> @agent_loop.AssistantStreamAttempt {
  @agent_loop.AssistantStreamAttempt::new(
    session_id=@session.session_id("session-a"),
    attempt=3,
    next_revision=counter_source(0),
    turn=2,
    step=1,
    emit=frame => log.push(frame),
    clock=stepping_clock(1000L, 10L),
  )
}

///|
/// An append the durable log refuses.
fn failing_append() -> @session.SessionSeq raise {
  raise Failure("append failed")
}

///|
/// Source: `:45` — `attemptId = LlmAttemptId(`${sessionId}:${attempt}`)` — with
/// `:27`, the `ended` getter of an attempt that has published nothing.
test "identifies the attempt as <sessionId>:<attempt> and starts un-ended (assistant-stream.ts:45,27)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  assert_eq(attempt.attempt_id().value, "session-a:3")
  assert_eq(attempt.attempt_id(), @llm.llm_attempt_id("session-a:3"))
  assert_eq(attempt.turn(), 2)
  assert_eq(attempt.step(), 1)
  assert_false(attempt.ended())
  assert_eq(log.frames().length(), 0)
}

///|
/// Source: `:49-57` — `start` publishes the one opening marker, carrying the
/// attempt id, the turn and step the attempt was built with, and the first
/// allocated revision.
test "publishes exactly one opening start frame (assistant-stream.ts:49)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.start()
  assert_eq(log.frames(), [
    @agent.Start({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 1,
      turn: 2,
      step: 1,
    }),
  ])
  assert_false(attempt.ended())
}

///|
/// Source: `:60-71` — one `chunk` frame per pushed chunk, `index: this.index++`
/// counting densely from zero, and one freshly allocated revision per frame.
test "publishes one chunk frame per push, numbering from zero (assistant-stream.ts:60)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "a"))
  attempt.push(@llm.TextDelta(0, "b"))
  let frames = log.frames()
  assert_eq(frames.length(), 2)
  match frames {
    [@agent.Chunk(first), @agent.Chunk(second)] => {
      assert_eq(first.index, 0)
      assert_eq(second.index, 1)
      assert_eq(first.revision, 1)
      assert_eq(second.revision, 2)
      assert_eq(first.attempt_id, @llm.llm_attempt_id("session-a:3"))
      assert_eq(first.chunk, @llm.TextDelta(0, "a"))
      assert_eq(second.chunk, @llm.TextDelta(0, "b"))
    }
    _ => abort("expected exactly two chunk frames")
  }
}

///|
/// Source: `:61` — `time: Date.now()` per push, read through the injected clock
/// here, so a run over the same scripted readings publishes the same times.
test "stamps each chunk frame with the injected clock reading (assistant-stream.ts:61)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "a"))
  attempt.push(@llm.TextDelta(0, "b"))
  assert_eq(log.frames(), [
    @agent.Chunk({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 1,
      index: 0,
      time: 1000L,
      chunk: @llm.TextDelta(0, "a"),
    }),
    @agent.Chunk({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 2,
      index: 1,
      time: 1010L,
      chunk: @llm.TextDelta(0, "b"),
    }),
  ])
}

///|
/// Source: `:61` — the `Date.now()` reading an attempt without an injected
/// clock falls back to is the session clock, so the timestamps stay in the
/// epoch-millisecond domain the durable stream keys its gaps on.
test "falls back to the session clock when none is injected (assistant-stream.ts:61)" {
  let log = FrameLog::new()
  let attempt = @agent_loop.AssistantStreamAttempt::new(
    session_id=@session.session_id("session-a"),
    attempt=1,
    next_revision=counter_source(0),
    turn=1,
    step=1,
    emit=frame => log.push(frame),
  )
  attempt.push(@llm.TextDelta(0, "a"))
  match log.frames() {
    [@agent.Chunk(frame)] => assert_true(frame.time > 0L)
    _ => abort("expected exactly one chunk frame")
  }
}

///|
/// Source: `:78-97` — `settle('assistant/message', append)` calls the append
/// exactly once, publishes `end` whose outcome carries the committed event type
/// and the seq the append returned, and flips `ended`.
test "commits one assistant/message settlement carrying the append's seq (assistant-stream.ts:78)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "a"))
  let appends : Ref[Int] = { val: 0, }
  attempt.settle(@agent.AssistantMessage, () => {
    appends.val = appends.val + 1
    session_position(7)
  })
  assert_eq(appends.val, 1)
  assert_true(attempt.ended())
  assert_eq(log.frames(), [
    @agent.Chunk({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 1,
      index: 0,
      time: 1000L,
      chunk: @llm.TextDelta(0, "a"),
    }),
    @agent.End({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 2,
      index: 1,
      outcome: @agent.Committed(@agent.AssistantMessage, session_position(7)),
    }),
  ])
}

///|
/// Source: `:90-96` — the same settlement over the `assistant/attempt` event
/// type, which the loop uses for an attempt that produced no message.
test "commits one assistant/attempt settlement (assistant-stream.ts:90)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.settle(@agent.AssistantAttempt, () => session_position(9))
  assert_true(attempt.ended())
  assert_eq(log.frames(), [
    @agent.End({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 1,
      index: 0,
      outcome: @agent.Committed(@agent.AssistantAttempt, session_position(9)),
    }),
  ])
}

///|
/// Source: `:82-88` — a failing append still publishes the terminal frame
/// first, and the failure that reaches the caller is the original one.
test "abandons the attempt and re-raises when the durable append fails (assistant-stream.ts:82)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "a"))
  let message = try {
    attempt.settle(@agent.AssistantMessage, failing_append)
    abort("expected the append failure to re-raise")
  } catch {
    Failure(message) => message
    _ => abort("expected the append failure itself")
  }
  assert_eq(message, "append failed")
  assert_true(attempt.ended())
  assert_eq(log.frames(), [
    @agent.Chunk({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 1,
      index: 0,
      time: 1000L,
      chunk: @llm.TextDelta(0, "a"),
    }),
    @agent.End({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 2,
      index: 1,
      outcome: @agent.Abandoned,
    }),
  ])
}

///|
/// Source: `:100-109` — `abandon` publishes the abandoned terminal frame at the
/// current chunk count and flips `ended`, with no append involved.
test "publishes an abandoned terminal frame (assistant-stream.ts:100)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "a"))
  attempt.abandon()
  assert_true(attempt.ended())
  assert_eq(log.frames(), [
    @agent.Chunk({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 1,
      index: 0,
      time: 1000L,
      chunk: @llm.TextDelta(0, "a"),
    }),
    @agent.End({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 2,
      index: 1,
      outcome: @agent.Abandoned,
    }),
  ])
}

///|
/// Source: `:112-114` — `get stream` is the exact compact stream for the final
/// durable event: text deltas pack into one run, and the never-packed kinds
/// stay raw. Reading twice returns the same records, so a caller cannot observe
/// accumulation through it.
test "returns the compact accumulated records, stable across two reads (assistant-stream.ts:112)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "hel"))
  attempt.push(@llm.TextDelta(0, "lo"))
  attempt.push(@llm.Usage(usage_of(3, 5)))
  attempt.push(@llm.Finish(@llm.Stop, None))
  let first = attempt.stream()
  assert_true(first.length() > 0)
  assert_eq(first, [
    @llm.Run(@llm.TextRun(1000L, 0, [10L], ["hel", "lo"])),
    @llm.Chunk(1020L, @llm.Usage(usage_of(3, 5))),
    @llm.Chunk(1030L, @llm.Finish(@llm.Stop, None)),
  ])
  assert_eq(attempt.stream(), first)
}

///|
/// Source: `:117-119` — `blocks` is the assembler's own view of the same
/// chunks, not a re-reading of the compact stream.
test "assembles the pushed deltas into the completed blocks (assistant-stream.ts:117)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "hel"))
  attempt.push(@llm.TextDelta(0, "lo"))
  attempt.push(@llm.BlockEnd(0, @llm.Text({ text: "hello", })))
  assert_eq(attempt.blocks(), [@llm.Text({ text: "hello", })])
}

///|
/// Source: `:127-129` — the latest adapter-reported usage, and `None` until one
/// chunk has arrived.
test "reports the latest usage chunk and nothing before it (assistant-stream.ts:127)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  assert_eq(attempt.usage(), None)
  attempt.push(@llm.Usage(usage_of(3, 5)))
  assert_eq(attempt.usage(), Some(usage_of(3, 5)))
}

///|
/// Source: `:132-139` — the terminal finish reason and the replay envelope the
/// same chunk carried, both read back off the assembler.
test "reports the finish reason and replay state the terminal chunk carried (assistant-stream.ts:132)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  let envelope : @llm.ReplayEnvelope = {
    response: "{\"id\":\"r1\"}",
    blocks: None,
  }
  attempt.push(@llm.Finish(@llm.ToolCalls, Some(envelope)))
  assert_eq(attempt.finish(), @llm.ToolCalls)
  assert_eq(attempt.replay_state(), Some(envelope))
}

///|
/// Source: `:133` — `finish` defaults to stop when the stream omitted a finish
/// chunk, which is also the point at which no replay state exists.
test "defaults finish to stop when the stream omitted one (assistant-stream.ts:133)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "a"))
  assert_eq(attempt.finish(), @llm.Stop)
  assert_eq(attempt.replay_state(), None)
}

///|
/// Source: `:122-124` — `interruptedBlocks` is the prefix an interrupted
/// attempt may finalize: text and reasoning with non-whitespace content, and no
/// tool call, whose dispatch never happened. `blocks` keeps all three.
test "exposes the visible prefix of an interrupted attempt (assistant-stream.ts:122)" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  attempt.push(@llm.TextDelta(0, "   "))
  attempt.push(@llm.TextDelta(1, "partial answer"))
  attempt.push(
    @llm.ToolCallDelta(2, @llm.tool_call_id("call-1"), Some("search"), "{}"),
  )
  assert_eq(attempt.interrupted_blocks(), [
    @llm.Text({ text: "partial answer", }),
  ])
  assert_eq(attempt.blocks().length(), 3)
}
