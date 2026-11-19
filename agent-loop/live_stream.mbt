// Live stream feed registry.
//
// The wasm agent loop is synchronous: `LlmSeam::stream` is a host import that
// blocks until the whole model response has arrived, and only then does the
// loop push the returned chunk array into the attempt — every delta reaches
// the UI in one burst. To stream deltas out while the network call is still
// running, the host may feed chunk records back through the
// `abi_llm_stream_feed` export *while it is inside the import* (a nested
// export call, the same re-entrancy the PTC pump already relies on).
//
// This registry is the rendezvous point. The loop registers the attempt it is
// about to fill before dispatching, the export pushes into it as records
// arrive, and the loop unregisters when the seam returns. Feeding is strictly
// optional: hosts that never call the export (mock dispatches, older builds)
// keep the original burst path byte-for-byte.

///|
/// The attempt the loop is currently filling, plus how many chunks the host
/// already fed into it. Single slot: only one turn runs at a time and the
/// only code that can trigger a feed is the host import that is itself
/// blocked waiting for this thread's answer.
let live_attempt : Ref[AssistantStreamAttempt?] = { val: None, }

///|
let live_fed : Ref[Int] = { val: 0, }

///|
/// Publish `attempt` as the feed target and reset the fed counter. Called by
/// the loop immediately before the seam dispatch.
pub fn register_live_attempt(attempt : AssistantStreamAttempt) -> Unit {
  live_attempt.val = Some(attempt)
  live_fed.val = 0
}

///|
/// Drop the feed target and the fed counter, so no stale count can leak into
/// the next attempt's seam decision. Called by the loop once the seam
/// returned (or raised), which also means a later non-loop dispatch
/// (compaction) cannot feed anywhere.
pub fn clear_live_attempt() -> Unit {
  live_attempt.val = None
  live_fed.val = 0
}

///|
/// How many chunks the host fed for the current attempt. The seam reads this
/// after the import returns: a positive count means the array it is about to
/// return was already applied and must not be pushed a second time.
pub fn live_attempt_fed() -> Int {
  live_fed.val
}

///|
/// Push one host-fed chunk into the live attempt, publishing the Start frame
/// on first delivery (the loop's own `start()` is skipped through the same
/// flag). Returns false when no attempt is registered — compaction requests,
/// for example, are dispatched outside the loop and only ever consume the
/// returned array.
pub fn live_attempt_push(chunk : @llm.StreamChunk) -> Bool {
  match live_attempt.val {
    Some(attempt) => {
      if !attempt.started() {
        attempt.start()
      }
      live_fed.val = live_fed.val + 1
      attempt.push(chunk)
      true
    }
    None => false
  }
}
