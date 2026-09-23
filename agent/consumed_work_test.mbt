// Blackbox tests for `fold_consumed_work`.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/agent/tests/consumed-work.spec.ts`, named with
// the line it comes from.

///|
test "reports nothing for a log that consumed no work (consumed-work.spec.ts:39)" {
  let session = stub_session("empty")
  accept(session, "queued")
  assert_eq(fold(session), @agent.ConsumedWork::{
    end: None,
    dropped_unrun: false,
  })
}

///|
test "reports the latest turn that entered a model step (consumed-work.spec.ts:46)" {
  let session = stub_session("stepped")
  stepped_turn(session, 1, @session.Completed)
  stepped_turn(session, 2, @session.MaxTokens)
  assert_eq(ended_turn(fold(session)), Some(2))
}

///|
test "reports a turn that claimed its input and then failed before any step (consumed-work.spec.ts:55)" {
  let session = stub_session("failed-claim")
  stepped_turn(session, 1, @session.Completed)
  // The step boundary runs the durability checkpoint and prompt assembly, so a
  // turn can take its input and then fail without entering a step.
  errored_turn(session, 2)
  assert_eq(ended_turn(fold(session)), Some(2))
}

///|
test "reports a turn that claimed its input and was then stopped before any step (consumed-work.spec.ts:67)" {
  let session = stub_session("stopped-claim")
  stepped_turn(session, 1, @session.Completed)
  aborted_turn(session, 2, @session.AgentCancelCause::User)
  assert_eq(ended_turn(fold(session)), Some(2))
}

///|
test "ignores a turn stopped, failed, or rejected without taking any input (consumed-work.spec.ts:77)" {
  let session = stub_session("no-claim")
  stepped_turn(session, 1, @session.Completed)
  empty_turn(
    session,
    2,
    @session.Aborted(
      @session.TurnEndCancelCause::Cause(@session.AgentCancelCause::Parent),
    ),
  )
  empty_turn(session, 3, @session.Error(llm_failure("x", "UNKNOWN")))
  empty_turn(session, 4, @session.Blocked)
  // None of these turns describes work: they opened, found nothing of their
  // own, and closed.
  assert_eq(ended_turn(fold(session)), Some(1))
}

///|
test "reports a turn whose claimed input a pre-step rejection discarded (consumed-work.spec.ts:91)" {
  let session = stub_session("rejected-claim")
  stepped_turn(session, 1, @session.Completed)
  append_event(session, @session.TurnStart({ turn: 2, }))
  claim(session)
  append_event(
    session,
    @session.TurnEnd({ turn: 2, reason: @session.Blocked, }),
  )
  // Rejection does not retain the claimed messages, so the `blocked` end is the
  // only account of input that will never run.
  assert_eq(ended_turn(fold(session)), Some(2))
}

///|
test "ignores a claim its own turn emptied (consumed-work.spec.ts:103)" {
  let session = stub_session("emptied-claim")
  stepped_turn(session, 1, @session.Completed)
  append_event(session, @session.TurnStart({ turn: 2, }))
  claim(session)
  append_event(
    session,
    @session.TurnEnd({ turn: 2, reason: @session.Completed, }),
  )
  // An emptied claim ran nothing and dropped nothing: a listener rewrote the
  // batch away, which is not this log's account of the work.
  assert_eq(ended_turn(fold(session)), Some(1))
}

///|
test "credits a claim with no open turn to no turn at all (consumed-work.spec.ts:115)" {
  let session = stub_session("mid-turn-suffix")
  stepped_turn(session, 1, @session.Completed)
  // An owned suffix can begin inside a turn whose start it does not contain, so
  // a claim may appear with no turn to attribute it to.
  claim(session)
  append_event(
    session,
    @session.TurnEnd({
      turn: 2,
      reason: @session.Aborted(
        @session.TurnEndCancelCause::Cause(@session.AgentCancelCause::User),
      ),
    }),
  )
  assert_eq(ended_turn(fold(session)), Some(1))
}

///|
test "reports work cancelled out of the inbox after the last accounting turn (consumed-work.spec.ts:126)" {
  let session = stub_session("dropped")
  stepped_turn(session, 1, @session.Completed)
  accept(session, "never runs")
  cancel_pending(session)
  // No turn opened over it, so only the cancellation says the work was cut
  // short, and the accounting turn is still the first `turn/end`.
  assert_eq(fold(session), @agent.ConsumedWork::{
    end: turn_end_of(session.snapshot_events(), last=false),
    dropped_unrun: true,
  })
}

///|
test "keeps a replacement pending rather than counting it as dropped (consumed-work.spec.ts:139)" {
  let session = stub_session("replaced")
  stepped_turn(session, 1, @session.Completed)
  replace_pending(session, "rewritten")
  assert_false(fold(session).dropped_unrun)
}

///|
test "lets a later accounting turn absorb an earlier drop (consumed-work.spec.ts:149)" {
  let session = stub_session("absorbed")
  stepped_turn(session, 1, @session.Completed)
  cancel_pending(session)
  stepped_turn(session, 2, @session.Completed)
  assert_eq(fold(session), @agent.ConsumedWork::{
    end: turn_end_of(session.snapshot_events(), last=true),
    dropped_unrun: false,
  })
}
