// Fork seed construction over an exact source-event prefix.
//
// Ported from deepseek-harness `packages/core/session/src/fork.ts` (30 lines).
//
// Deviations from the TS source:
// - The TS `prefix` is the source array sliced and then pushed into, so the
//   returned array is fresh while its EVENT OBJECTS are shared with the
//   source. The port copies the prefix array the same way (`prefix.push`
//   would otherwise mutate a borrowed array): the events themselves are
//   values, and the Session constructor deep-copies the seed before
//   publication (`session.mbt`), so the shared-value half of the TS alias is
//   preserved through the copy.
// - `SessionSeq(boundary + 1)` re-admits a position the caller validated, so
//   the port uses the package-private `seq_of` the same way `repair.mbt`
//   does.

///|
/// Copy an inclusive event prefix, mark its inherited cut, and close its open
/// tail with forked results and step/turn endings. Closed steps and turns are
/// preserved unchanged. The caller validates that the boundary is an existing
/// contiguous event seq; Session construction snapshots the borrowed events
/// before publication.
///
/// @param events - source log with contiguous seqs from zero.
/// @param boundary - inclusive source event seq the child inherits through.
/// @returns a new array retaining the source event objects, followed by a
///   synthetic inherited marker at `boundary + 1` and the closers counted
///   outside the inherited prefix.
/// Source: `fork.ts:21` `buildForkSeed`.
pub fn build_fork_seed(
  events : Array[SessionEvent],
  boundary : SessionSeq,
) -> Array[SessionEvent] {
  let prefix : Array[SessionEvent] = []
  let mut index = 0
  while index <= boundary.value && index < events.length() {
    prefix.push(events[index])
    index = index + 1
  }
  prefix.push({
    seq: seq_of(boundary.value + 1),
    // The caller validated this exact source event, so `events[boundary]`
    // exists; the TS carries the same `!` non-null assertion.
    time: events[boundary.value].time,
    data: SessionEndSeed({ inherited: true, }),
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  })
  prefix.append(open_turn_closers(prefix, OpenTurnCloseCause::Forked))
  prefix
}
