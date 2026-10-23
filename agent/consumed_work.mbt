// How one agent log accounts for the work it consumed.
//
// Ported from deepseek-harness `packages/core/agent/src/consumed-work.ts`
// (108 lines) together with its spec `tests/consumed-work.spec.ts`.
//
// # Deviations from the TS source, all deliberate
//
// **`agent/inbox/spliced` is a declared variant, not a module augmentation.**
// `types.ts:80-95` adds the member to `SessionEventMap` from the agent package;
// the port declares it at `SessionEventData` (`session/types.mbt`) because a
// MoonBit enum is closed, and this fold reads it as `AgentInboxSpliced`. The
// field set and the meaning of each field are unchanged.
//
// **The two visited-turn sets are `Map[Int, Unit]`.** `Set` is not in the
// MoonBit prelude (see the note in `session/known_event_types.mbt:10-15`), and
// the fold needs membership plus removal, which an insertion-ordered `Map` of
// units provides directly.
//
// **The exhaustive `default:` arm becomes named arms.** `accountsForClaim`
// (`consumed-work.ts:42-58`) switches over `TurnEndReason` with a `default`
// that returns `true`, guarded by a comment explaining that the one unnamed
// built-in requires a step. 0.2.1-rc.2's version of that comment adds the
// second never-live reason: `max-tokens` requires a step and short-circuits
// before this call; `forked` exists only in constructor seed history, while
// production callers fold an operation-owned suffix. The delivered
// `TurnEndReason` is a closed enum that *names* both, so the port lists them —
// and still returns `true`, which is what the TS default does for them.

///|
/// How one agent log accounts for the work it consumed.
/// Source: `consumed-work.ts:18-31` `ConsumedWork`.
pub(all) struct ConsumedWork {
  /// The latest closed turn that accounts for consumed work: one that entered a
  /// model step, or one that claimed inbox input and then failed, was stopped,
  /// or was rejected. `None` when no turn closed over any work.
  end : @session.SessionEvent?
  /// Whether accepted work was cancelled out of the inbox, unrun, after that
  /// turn. This is the only account of input a cancellation took before any
  /// turn could open over it — no `turn/end` describes it.
  dropped_unrun : Bool
} derive(Eq, Debug)

///|
/// Whether a turn that consumed input but never reached a step ends in a way
/// that accounts for that input. Only a `completed` end does not: it had
/// nothing left to run once its claim was rewritten away. A `blocked` end is
/// that input's ending too — the pre-step rejection that produced it discarded
/// the claimed messages, so the work it took will never run.
/// Source: `consumed-work.ts:42-58` `accountsForClaim`.
fn accounts_for_claim(reason : @session.TurnEndReason) -> Bool {
  match reason {
    Completed => false
    Blocked | Aborted(_) | Interrupted | Error(_) | MaxTokens | Forked => true
  }
}

///|
/// Fold one agent log, or an owned suffix of one, into its account of consumed
/// work. Single pass, and every input is the log itself: no caller has to
/// sample live state before cancelling, so a cancellation issued by anyone —
/// the owner's teardown, an ancestor's interrupt, an unloading plugin — reads
/// the same.
/// Source: `consumed-work.ts:68-108` `foldConsumedWork`.
pub fn fold_consumed_work(
  events : Array[@session.SessionEvent],
) -> ConsumedWork {
  let stepped : Map[Int, Unit] = Map([])
  let claimed : Map[Int, Unit] = Map([])
  let mut open : Int? = None
  let mut end : @session.SessionEvent? = None
  let mut dropped_unrun = false
  for event in events {
    match event.data {
      TurnStart(data) => open = Some(data.turn)
      StepStart(data) => stepped[data.turn] = ()
      AgentInboxSpliced(data) =>
        match data.removed_count {
          // A pure insertion claims nothing and drops nothing.
          None => ()
          Some(_) =>
            if data.canceled {
              // A replacement keeps the work pending under a new identity, so
              // only a cancellation that leaves nothing behind drops it.
              if data.inserted.is_empty() {
                dropped_unrun = true
              }
            } else {
              // Claims are the loop's own step-boundary reads, always inside a
              // turn.
              match open {
                Some(turn) => claimed[turn] = ()
                None => ()
              }
            }
        }
      TurnEnd(data) => {
        let turn = data.turn
        open = None
        // The TS short-circuit is load-bearing only for the set mutation it
        // skips; the accounting decision is the same either way, so the port
        // evaluates it lazily in the same order.
        let stepped_over = stepped.contains(turn)
        if stepped_over {
          stepped.remove(turn)
        }
        let claimed_over = !stepped_over &&
          claimed.contains(turn) &&
          accounts_for_claim(data.reason)
        if claimed_over {
          claimed.remove(turn)
        }
        if stepped_over || claimed_over {
          end = Some(event)
          // Anything dropped before this turn closed is what its own ending
          // reports; only a later drop is still unaccounted for.
          dropped_unrun = false
        }
      }
      _ => ()
    }
  }
  { end, dropped_unrun, }
}
