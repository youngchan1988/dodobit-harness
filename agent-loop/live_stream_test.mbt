// Blackbox tests for the live-feed registry: the rendezvous between the loop
// (register/clear around the seam dispatch) and the `abi_llm_stream_feed`
// export (push while the host import is running). The frames must come out in
// the same shape the burst path produces — Start first, one Chunk per push —
// so the desktop cannot tell a live-fed stream from a replayed one.

///|
/// An attempt that has never been registered feeds nothing and stays unopened.
test "live push without a registered attempt is a no-op (abi_llm_stream_feed contract)" {
  assert_eq(@agent_loop.live_attempt_fed(), 0)
  assert_false(@agent_loop.live_attempt_push(@llm.TextDelta(0, "x")))
  assert_eq(@agent_loop.live_attempt_fed(), 0)
}

///|
/// Feeding opens the attempt on first delivery and counts every applied
/// chunk; the seam reads that count to withhold the already-applied array.
test "live feed publishes Start then Chunks and counts them" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  assert_false(attempt.started())
  @agent_loop.register_live_attempt(attempt)
  assert_true(@agent_loop.live_attempt_push(@llm.TextDelta(0, "he")))
  assert_true(@agent_loop.live_attempt_push(@llm.TextDelta(0, "llo")))
  assert_eq(@agent_loop.live_attempt_fed(), 2)
  assert_true(attempt.started())
  let frames = log.frames()
  assert_eq(frames.length(), 3)
  assert_eq(
    frames[0],
    @agent.Start({
      attempt_id: @llm.llm_attempt_id("session-a:3"),
      revision: 1,
      turn: 2,
      step: 1,
    }),
  )
  match frames[1] {
    @agent.Chunk(chunk) => {
      assert_eq(chunk.index, 0)
      assert_eq(chunk.chunk, @llm.TextDelta(0, "he"))
    }
    other => abort("expected Chunk frame")
  }
}

///|
/// Unregistering ends the feed window: the compaction-style dispatches that
/// run between attempts cannot land in a stale attempt, and the fed counter
/// resets so the next seam decision starts clean.
test "clear drops the target and resets the fed counter" {
  let log = FrameLog::new()
  let attempt = attempt_into(log)
  @agent_loop.register_live_attempt(attempt)
  assert_true(@agent_loop.live_attempt_push(@llm.TextDelta(0, "x")))
  assert_eq(@agent_loop.live_attempt_fed(), 1)
  @agent_loop.clear_live_attempt()
  assert_false(@agent_loop.live_attempt_push(@llm.TextDelta(0, "y")))
  assert_eq(@agent_loop.live_attempt_fed(), 0)
  // The unregistered attempt saw exactly one chunk and stays open-ended —
  // the loop never re-opens or settles it here.
  assert_eq(log.frames().length(), 2)
}

///|
/// Re-registering resets the counter: each attempt of a step must decide the
/// seam question from its own feed count, never from a previous attempt's.
test "register resets the fed counter for the next attempt" {
  let log = FrameLog::new()
  let first = attempt_into(log)
  @agent_loop.register_live_attempt(first)
  assert_true(@agent_loop.live_attempt_push(@llm.TextDelta(0, "a")))
  assert_true(@agent_loop.live_attempt_push(@llm.TextDelta(0, "b")))
  let second = attempt_into(log)
  @agent_loop.register_live_attempt(second)
  assert_eq(@agent_loop.live_attempt_fed(), 0)
  assert_true(@agent_loop.live_attempt_push(@llm.TextDelta(0, "c")))
  assert_eq(@agent_loop.live_attempt_fed(), 1)
  assert_eq(second.started(), true)
  // Both attempts published into the same log: `first` collected Start+2
  // Chunks while it was the target, `second` adds Start+1 Chunk after the
  // re-register.
  assert_eq(log.frames().length(), 5)
}
