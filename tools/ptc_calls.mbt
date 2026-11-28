// Cancellation and settlement of complete PTC calls, including nested tools.
//
// Ported from deepseek-harness `packages/core/tools/src/ptc-calls.ts` (64
// lines, added upstream in 0.2.1-rc.2).
//
// `PtcCalls` keeps calls under a changed sandbox policy from overlapping their
// canceled predecessors: it observes `sandbox/mode` session events and aborts
// every live call whose standing mode no longer matches, and its `run` admits
// a new call only after every canceled predecessor has fully settled, so the
// standing mode is re-read after the cleanup the policy change ordered. The
// owning `createRunCodeTool` gate is
// `runtime.sandboxMode === undefined || exec.agent === undefined ? run(exec.signal) : calls.run(...)`
// (`ptc.ts:752-753`): agentless programs and runtimes that do not confine
// programs skip the gate entirely.
//
// # Deviations from the TS source, all deliberate
//
// - The await-based contract degrades to a synchronous one. TS `run` awaits
//   `call.done` for every canceled predecessor before re-reading `mode()` and
//   admitting the call, and disposal aborts every live call and awaits the
//   same promises. The port is synchronous: a call is admitted, runs to
//   completion, and is removed from its session set in one uninterruptible
//   window, so (a) the predecessor-wait loop never has a pending call to
//   await — the mode is still re-read through the `mode()` callback at the
//   admission point, which preserves the one observable ordering fact (a call
//   admitted after a policy change sees the LATEST committed mode); (b)
//   `dispose` marks every registered call aborted and refuses later
//   admission, but there is no in-flight model call whose settlement could be
//   awaited — the `await Promise.all(calls.map(call => call.done))` is
//   vacuous in a model where `done` resolves before `run` returns.
// - `AbortController` / `AbortSignal` become one mutable flag per call. The
//   body upstream receives a fused `AbortSignal.any([signal, controller.signal])`
//   and polls `runOver()`; the port hands the body the `PtcCall` record
//   itself, whose `is_aborted` / `abort_reason` are the same observations.
//   Caller-signal cancellation (`signal.throwIfAborted()` at `ptc-calls.ts:50`)
//   has no counterpart: the port's `ToolExecutionInput` carries no signal
//   (see `registry.mbt`'s header), so `run` drops that check and the upstream
//   spec case that pins it is declared unportable in `ptc_calls_test.mbt`.
// - The `ctx.on('session/event', …)` subscription and the `ctx.effect`
//   disposal are seam entries, not ported context plumbing. The port exposes
//   `sandbox_mode_changed` and `dispose` as explicit methods: the host that
//   owns session events and registry lifecycle wires them exactly as it wires
//   the rest of the port's event surfaces (`registry.mbt`'s package-owned
//   buses). This package does not depend on `session`, so the session id is
//   an unconstrained `String`, as it is on the wire.
// - `Promise.withResolvers`' `done` promise has no port; a call's settlement
//   is its body's return or raise, after which the call is out of the set.
// - 0.2.2 (`ffbdd6a670`, `09604ac04d`) made the standing mode optional and gave
//   the disposed refusal a routable identity: an unconfined runtime reports no
//   mode, so a `sandbox/mode` change never cancels its calls, and a refused
//   admission raises `CodeRunFailedError` with `CODE_RUN_UNAVAILABLE` rather
//   than a plain failure. The retained-environment reset (`ptc-calls.ts:79-137`)
//   is NOT ported: it owns a host environment the port has no representation
//   for, so its reset queue, release failure and notice ordering are omitted
//   with it.

///|
/// One admitted call's coordination state.
///
/// Source: `ptc-calls.ts:8-13` `Call` — the standing mode, the abort
/// controller, and the settlement promise. The controller's `signal` and the
/// `done` promise are folded into the mutable flag: a synchronous body
/// observes its own flag directly, and settlement is the body's return.
/// `mode` is absent for a runtime that does not confine programs (0.2.2,
/// `ffbdd6a670`): such a call can never be outdated by a `sandbox/mode`
/// change.
pub(all) struct PtcCall {
  /// The standing sandbox mode the call was admitted under; `None` when the
  /// runtime does not confine programs. A mode change away from it is what
  /// cancels the call.
  mode : String?
  /// Whether the call has been canceled, by a mode change or disposal.
  mut aborted : Bool
  /// Why the call was canceled; `None` while it is live.
  mut abort_reason : String?
} derive(Debug)

///|
/// Whether this call has been canceled.
/// Source: `ptc-calls.ts:50` — `call.controller.signal.aborted`, the
/// observation the predecessor-wait loop and the binding's `runOver()` poll.
pub fn PtcCall::is_aborted(self : PtcCall) -> Bool {
  self.aborted
}

///|
/// Why this call was canceled, when it was.
/// Source: `ptc-calls.ts:19` / `:27` — the `Error` the controller is aborted
/// with, whose message names the cause.
pub fn PtcCall::abort_reason(self : PtcCall) -> String? {
  self.abort_reason
}

///|
/// Cancel one call with a cause. Internal: only the owning `PtcCalls` cancels.
fn PtcCall::ptc_call_abort(self : PtcCall, reason : String) -> Unit {
  if !self.aborted {
    self.aborted = true
    self.abort_reason = Some(reason)
  }
}

///|
/// Keeps calls under a changed policy from overlapping their canceled
/// predecessors.
///
/// Source: `ptc-calls.ts:15` `PtcCalls`. The call sets are keyed by Session id
/// and a set empties entirely once its last call settles, exactly as the TS
/// `Map<SessionId, Set<Call>>` plus the `finally` cleanup does.
pub struct PtcCalls {
  /// The session call sets. A set holds only calls whose bodies have not yet
  /// returned — in this synchronous port, at most the call currently running.
  calls : Map[String, Array[PtcCall]]
  /// Set by `dispose`; late `run` admissions raise.
  mut disposed : Bool
}

///|
/// Create an empty tracker.
/// Source: `ptc-calls.ts:16-17` — the field initializers.
pub fn PtcCalls::new() -> PtcCalls {
  { calls: Map([]), disposed: false, }
}

///|
/// Apply one committed sandbox-mode change: every live call of the Session
/// whose standing mode differs is canceled.
///
/// Source: `ptc-calls.ts:33-36` — the `session/event` listener filtering
/// `event.type !== 'sandbox/mode'` and aborting calls whose standing mode is
/// present and differs (`call.mode !== undefined && call.mode !==
/// event.data.mode`). The port's host calls this from its session-event
/// wiring; the Session id arrives as the wire string.
pub fn PtcCalls::sandbox_mode_changed(
  self : PtcCalls,
  session_id : String,
  mode : String,
) -> Unit {
  match self.calls.get(session_id) {
    Some(calls) =>
      for call in calls {
        match call.mode {
          Some(standing) =>
            if standing != mode {
              call.ptc_call_abort("sandbox mode changed")
            }
          // An unconfined call has no standing mode to outdate.
          None => ()
        }
      }
    None => ()
  }
}

///|
/// Admit one complete call, including its nested-tool cleanup.
///
/// Source: `ptc-calls.ts:40-63` `run`. The TS loop awaits every canceled
/// predecessor's `done` before the disposed check, the mode re-read, and
/// admission; here the wait has no pending call to await (see the file
/// header), so the mode is re-read through `mode()` at the admission point —
/// the same LATEST-mode observation, at the same boundary. The body receives
/// the call record, which is this port's fused signal: a mode change applied
/// reentrantly mid-body is visible through `is_aborted` before the body
/// returns, and the record leaves the session set when the body settles, on
/// success or raise.
///
/// @param session_id - the calling Session's wire id.
/// @param mode - the standing-mode read, called AFTER preceding cleanup;
///   `None` when the runtime does not confine programs.
/// @param body - the complete call, including nested-tool cleanup.
/// @returns the call result.
pub fn[T] PtcCalls::run(
  self : PtcCalls,
  session_id : String,
  mode : () -> String?,
  body : (PtcCall) -> T raise Error,
) -> T raise Error {
  // The predecessor wait (`ptc-calls.ts:42-45`) is vacuous here: no call can
  // sit in the set while this runs. The disposed check still precedes
  // admission, and the mode is re-read at admission, both as in TS.
  //
  // Source: `ptc-calls.ts:57` — a disposed executor refuses a run with
  // `CODE_RUN_UNAVAILABLE`, not a plain error: the model needs the routable
  // identity to tell a reconfiguration apart from a program failure.
  if self.disposed {
    raise CodeRunFailedError("PTC tool executor disposed", RunUnavailable)
  }
  let call : PtcCall = { mode: mode(), aborted: false, abort_reason: None, }
  match self.calls.get(session_id) {
    Some(calls) => calls.push(call)
    None => self.calls[session_id] = [call]
  }
  // `ptc-calls.ts:58-61`: the call leaves the set on settlement, and an
  // emptied set is dropped from the map. MoonBit has no `finally`, so the
  // cleanup runs on both arms.
  let release = fn() {
    match self.calls.get(session_id) {
      Some(calls) => {
        let mut index = -1
        for i, entry in calls {
          if physical_equal(entry, call) {
            index = i
          }
        }
        if index >= 0 {
          let _ = calls.remove(index)
        }
        if calls.length() == 0 {
          self.calls.remove(session_id)
        }
      }
      None => ()
    }
  }
  errdefer release()
  let result = body(call)
  release()
  result
}

///|
/// Abort every live call and refuse later admission.
///
/// Source: `ptc-calls.ts:26-37` — the `ctx.effect` disposer setting
/// `disposed`, aborting all calls with `'PTC tool executor disposed'`, and
/// awaiting every settlement (and any pending reset). The await is vacuous in this synchronous port
/// (see the file header): no call can be in flight when this runs, so marking
/// and refusing is the whole contract.
pub fn PtcCalls::dispose(self : PtcCalls) -> Unit {
  self.disposed = true
  let sessions = self.calls.keys().to_array()
  for session_id in sessions {
    match self.calls.get(session_id) {
      Some(calls) =>
        for call in calls {
          call.ptc_call_abort("PTC tool executor disposed")
        }
      None => ()
    }
  }
}

///|
/// Whether this tracker has been disposed.
/// Source: `ptc-calls.ts:17` — the `disposed` field read at `run`'s gate.
pub fn PtcCalls::is_disposed(self : PtcCalls) -> Bool {
  self.disposed
}
