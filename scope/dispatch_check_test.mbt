// Blackbox tests for the scoped-dispatch check.
//
// Upstream deleted `packages/core/scope/tests/invariant.spec.ts` in 0.2.0-rc.2
// together with the runtime-invariant plugin it tested ("remove runtime
// invariants"). The port kept the check as the precondition its dispatch sites
// run (`agent/events.mbt`, `system-prompt/waterfall.mbt`, `tools/execution.mbt`),
// so the spec's dispatch-check cases survive here, with the invariant-plugin
// framing dropped: the spec dispatched through a real Cordis context with the
// plugin installed, while this file reaches the check directly, because a
// MoonBit payload carries no field for a table to read. Each case names its
// source in the deleted `.../src/invariant.ts` (the check) or
// `.../src/scoped-events.generated.ts` (the table it checks against).
//
// Deviations from the TS source: the spec dispatched through a real Cordis
// context with the invariant plugin installed; this file calls
// `check_scoped_dispatch` directly, because the MoonBit port keeps only the
// check its dispatch sites run, not the plugin that installed it.

///|
/// Every declared event whose payload names the routing subject.
/// Source: `scoped-events.generated.ts:11-24, 31-37` — the resolver side of the
/// generated map, where `system-prompt/assemble` reads its subject off the
/// second argument rather than the first.
let subject_events : Array[String] = [
  "agent/assistant-stream", "agent/created", "agent/disposed", "agent/error", "agent/inbox/claimed",
  "agent/inbox/discarded", "agent/inbox/inserted", "agent/pre-step", "agent/request",
  "agent/request-error", "agent/status", "agent/turn-stopping", "approval/request",
  "goal/changed", "system-prompt/assemble", "tools/execute", "tools/post-execute",
  "tools/pre-execute", "tools/ptc-dispatch-log", "tools/result", "user-questions/request",
]

///|
/// Every declared event that is checked for carrier presence only.
/// Source: `scoped-events.generated.ts:25-30` — the `null` resolvers, whose
/// payloads cannot expose an external routing key.
let presence_events : Array[String] = [
  "session/created", "session/disposed", "session/event", "session/flush", "subagent/end",
  "subagent/start",
]

///|
test "an undeclared event is ignored, while a declared one without a carrier is rejected (invariant.ts:17-25; invariant.spec.ts:27-33)" {
  assert_eq(
    @scope.check_scoped_dispatch(
      "ordinary/event",
      @scope.DispatchReceiver::none(),
      None,
    ),
    Ok(()),
  )
  assert_eq(
    @scope.check_scoped_dispatch(
      "agent/error",
      @scope.DispatchReceiver::none(),
      None,
    ),
    Err(@scope.MissingCarrier("agent/error")),
  )
}

///|
test "a subject-naming dispatch must carry the very key its payload names (invariant.ts:26-31; invariant.spec.ts:35-95)" {
  let agent = @scope.ScopeKey::new()
  let other = @scope.ScopeKey::new()
  for event in subject_events {
    assert_eq(@scope.scoped_subject_of(event), Some(@scope.Subject))
    assert_eq(
      @scope.check_scoped_dispatch(
        event,
        @scope.DispatchReceiver::carrier(Some(agent)),
        Some(agent),
      ),
      Ok(()),
    )
    assert_eq(
      @scope.check_scoped_dispatch(
        event,
        @scope.DispatchReceiver::carrier(Some(other)),
        Some(agent),
      ),
      Err(@scope.SubjectMismatch(event)),
    )
  }
}

///|
test "a presence-only dispatch needs a carrier, and compares no payload subject (invariant.ts:27-29; invariant.spec.ts:97-113)" {
  let agent = @scope.ScopeKey::new()
  let other = @scope.ScopeKey::new()
  for event in presence_events {
    assert_eq(@scope.scoped_subject_of(event), Some(@scope.Presence))
    // Any key is admitted, because there is nothing in the payload to disagree
    // with; an unkeyed carrier counts as a carrier.
    assert_eq(
      @scope.check_scoped_dispatch(
        event,
        @scope.DispatchReceiver::carrier(Some(agent)),
        None,
      ),
      Ok(()),
    )
    assert_eq(
      @scope.check_scoped_dispatch(
        event,
        @scope.DispatchReceiver::carrier(Some(other)),
        None,
      ),
      Ok(()),
    )
    assert_eq(
      @scope.check_scoped_dispatch(
        event,
        @scope.DispatchReceiver::carrier(None),
        None,
      ),
      Ok(()),
    )
    assert_eq(
      @scope.check_scoped_dispatch(event, @scope.DispatchReceiver::none(), None),
      Err(@scope.MissingCarrier(event)),
    )
  }
}
