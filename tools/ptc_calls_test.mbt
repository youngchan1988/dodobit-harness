// Blackbox cases for PTC call cancellation and settlement.
//
// Each case mirrors one in
// `deepseek-harness/packages/core/tools/tests/ptc-calls.spec.ts`, named with the
// line it comes from. The port is synchronous (see `ptc_calls.mbt`'s file
// header), so the cases observe the same contract through reentrancy: a body
// runs `sandbox_mode_changed` / `dispose` on itself, which is where a
// synchronous model can present the "call is live when the policy changes"
// window the TS model gets from the `await`s.
//
// Cases the port cannot carry are not silently dropped:
//
// - `ptc-calls.spec.ts:54` "honors cancellation while waiting for a canceled
//   predecessor" is unportable. It cancels the CALLER's `AbortSignal` while
//   `run` awaits a predecessor's cleanup; the port's `ToolExecutionInput`
//   carries no signal (see `registry.mbt`'s header) and `run` has no
//   await point, so neither the signal nor the wait exists to cancel.
// - The predecessor WAIT itself (`ptc-calls.ts:42-45`) has no observable
//   subject here: no call can sit in a session set while another runs, so the
//   loop never iterates. What survives, and is pinned below, is the ordering
//   fact it exists to protect: `mode()` is read at admission, so a call
//   admitted after a policy change is admitted under the LATEST committed mode.

///|
test "commits the policy change immediately, cancels the calls it outdates, and admits the next call under the latest mode (ptc-calls.spec.ts:21)" {
  let calls = @tools.PtcCalls::new()
  // A mutable standing mode, so a body can commit a change mid-call.
  let standing : Array[String] = ["workspace-write"]
  let session = "ptc-calls"
  let other_session = "another"
  let observed : Array[String] = []

  let observe = (call : @tools.PtcCall) => {
    // The call is in its Session's set for as long as its body runs.
    match calls.calls.get(session) {
      Some(set) => assert_eq(set.length(), 1)
      None => abort("a live call must be in its Session's set")
    }
    // Re-committing the same mode cancels nothing ...
    calls.sandbox_mode_changed(session, "workspace-write")
    observed.push(if call.is_aborted() { "aborted" } else { "live" })
    // ... and another Session's commit never reaches this Session's calls.
    calls.sandbox_mode_changed(other_session, "read-only")
    observed.push(if call.is_aborted() { "aborted" } else { "live" })
    // The policy commits: the live call is canceled at once.
    standing[0] = "read-only"
    calls.sandbox_mode_changed(session, "read-only")
    observed.push(if call.is_aborted() { "aborted" } else { "live" })
    assert_eq(call.abort_reason(), Some("sandbox mode changed"))
    "first"
  }
  let first = calls.run(session, fn() { Some(standing[0]) }, observe)
  assert_eq(first, "first")
  assert_eq(observed, ["live", "live", "aborted"])
  // Settlement takes the call out and drops the emptied Session set.
  assert_true(calls.calls.is_empty())

  // The next admission reads the LATEST committed mode, not the one the
  // canceled predecessor stood under.
  let modes : Array[String?] = []
  let second = calls.run(session, fn() { Some(standing[0]) }, (
    call : @tools.PtcCall,
  ) => {
    modes.push(call.mode)
    "second"
  })
  assert_eq(second, "second")
  assert_eq(modes, [Some("read-only")])

  // And it keeps tracking: a later commit moves what the next call sees.
  standing[0] = "danger-full-access"
  calls.sandbox_mode_changed(session, "danger-full-access")
  let third = calls.run(session, fn() { Some(standing[0]) }, (
    call : @tools.PtcCall,
  ) => {
    modes.push(call.mode)
    "third"
  })
  assert_eq(third, "third")
  assert_eq(modes, [Some("read-only"), Some("danger-full-access")])
}

///|
test "never cancels an unconfined call on a policy change (ptc-calls.ts:22)" {
  // 0.2.2 (`ffbdd6a670`): a runtime that does not confine programs reports no
  // standing mode, so a `sandbox/mode` change has nothing to outdate and the
  // call keeps running.
  let calls = @tools.PtcCalls::new()
  let session = "ptc-calls"
  let observed : Array[String] = []
  let result = calls.run(session, fn() { None }, (call : @tools.PtcCall) => {
    assert_eq(call.mode, None)
    calls.sandbox_mode_changed(session, "read-only")
    observed.push(if call.is_aborted() { "aborted" } else { "live" })
    assert_eq(call.abort_reason(), None)
    "unconfined"
  })
  assert_eq(result, "unconfined")
  assert_eq(observed, ["live"])
  assert_true(calls.calls.is_empty())
}

///|
test "releases a failed call and admits the next call at the same policy (ptc-calls.spec.ts:44)" {
  let calls = @tools.PtcCalls::new()
  let session = "ptc-calls"
  let standing = fn() { Some("workspace-write") }
  let failure = try {
    let _ = calls.run(session, standing, fn(
      call : @tools.PtcCall,
    ) -> String raise {
      assert_false(call.is_aborted())
      match calls.calls.get(session) {
        Some(set) => assert_eq(set.length(), 1)
        None => abort("the failing call must be in its Session's set")
      }
      raise Failure("failed call")
    })
    "accepted"
  } catch {
    Failure(message) => message
    _ => abort("expected the call to be refused")
  }
  assert_eq(failure, "failed call")
  // The failure left no residue: nothing is left for a successor to wait on.
  assert_true(calls.calls.is_empty())
  // The successor is admitted rather than blocked, and it is a fresh record.
  let succeed = (call : @tools.PtcCall) => {
    assert_false(call.is_aborted())
    assert_eq(call.mode, Some("workspace-write"))
    "next"
  }
  let successor = calls.run(session, standing, succeed)
  assert_eq(successor, "next")
  assert_true(calls.calls.is_empty())
}

///|
test "aborts live calls on disposal and refuses late admission (ptc-calls.spec.ts:70)" {
  let calls = @tools.PtcCalls::new()
  let session = "ptc-calls"
  let observed : Array[String] = []
  let refuse = (call : @tools.PtcCall) => {
    // Disposal is the registry unloading: every live call of every Session is
    // canceled at once, including this one.
    calls.dispose()
    observed.push(if call.is_aborted() { "aborted" } else { "live" })
    assert_eq(call.abort_reason(), Some("PTC tool executor disposed"))
    "first"
  }
  let _ = calls.run(session, fn() { Some("workspace-write") }, refuse)
  assert_eq(observed, ["aborted"])
  assert_true(calls.calls.is_empty())
  assert_true(calls.is_disposed())

  // Late admission is refused, and the refusal precedes the mode read: a
  // deployment that already unloaded must not re-enter its policy resolver.
  let mode_reads : Array[String] = []
  let read_mode = fn() {
    mode_reads.push("read")
    Some("workspace-write")
  }
  let refusal = try {
    let _ = calls.run(session, read_mode, (_call : @tools.PtcCall) => {
      "unexpected"
    })
    "accepted"
  } catch {
    @tools.CodeRunFailedError(message, _) => message
    _ => abort("expected a CodeRunFailedError")
  }
  assert_eq(refusal, "PTC tool executor disposed")
  assert_eq(mode_reads, [])

  // And it stays refused for every later call, with the routable code: a
  // disposed executor is `CODE_RUN_UNAVAILABLE`, not a plain failure
  // (`ptc-calls.spec.ts:70`).
  try {
    let _ = calls.run(session, read_mode, (_call : @tools.PtcCall) => {
      "unexpected"
    })
    abort("expected a CodeRunFailedError")
  } catch {
    @tools.CodeRunFailedError(message, code) => {
      assert_eq(message, "PTC tool executor disposed")
      assert_eq(code.code(), "CODE_RUN_UNAVAILABLE")
    }
    _ => abort("expected a CodeRunFailedError")
  }
  assert_eq(mode_reads, [])
}
