// The scoped-dispatch check every port dispatch site runs as its precondition.
//
// Ported from deepseek-harness `packages/core/scope/src/invariant.ts` (41
// lines) together with its declared-event table
// `packages/core/scope/src/scoped-events.generated.ts` (50 lines). Upstream
// deleted both files in 0.2.0-rc.2 ("remove runtime invariants") and removed
// the invariant companion plugin with them; this port keeps the check, because
// the port's dispatch sites (`agent/events.mbt`, `system-prompt/waterfall.mbt`,
// `tools/execution.mbt`) enforce it as their dispatch precondition, and folds
// the generated resolver table into the same file.
//
// Deviations from the TS source:
// - TS installs a Cordis companion plugin (`name` / `inject` / `apply`) into
//   the `invariants` service and reacts to the `internal/dispatch` event.
//   Neither the invariants service nor a fiber-carrying dispatch event is part
//   of the ported surface, so what survives is the check that companion ran,
//   as a pure function: the observation point is each dispatch site, and the
//   host calls this before dispatching.
// - `thisArg` is `unknown` in TS, narrowed by `isScopeCarrier` / `carrierKeyOf`.
//   Here the receiver is a `DispatchReceiver`, which is how those two lookups —
//   "is there a carrier" and "which key" — reach the check; `DispatchReceiver::of`
//   performs both in one call.
// - `fail(message)` becomes `Err(ScopedDispatchError)` and the message assembly
//   stays with the caller, as it does for the ported `FiberError`.
// - TS reads the subject out of `args` through the generated resolver; here the
//   host passes the subject it read, because it owns the payload type.
// - Each TS table entry is a resolver that reads a field off an argument
//   object (`args[0]['agent']`, and `args[1]['scope']` for
//   `system-prompt/assemble`). A MoonBit event payload is typed by the domain
//   that owns the bus, so a table cannot reach into a payload; what survives
//   is the part the generator actually encodes: which events are
//   scope-filtered at all, and whether the payload names a routing subject the
//   carrier must match or cannot expose one. The record is an insertion-ordered
//   `Map` rather than a frozen object, so the emitted order is the order the
//   generator wrote, and `Object.freeze` has no counterpart — nothing here is
//   written after construction.

///|
/// The dispatch receiver as the scoped-dispatch check sees it.
/// Source: `invariant.ts:20-27` — `isScopeCarrier(thisArg)` and
/// `carrierKeyOf(thisArg)` are the only two facts the check reads off it.
pub struct DispatchReceiver {
  priv carrier : Bool
  priv key : ScopeKey?
}

///|
/// A dispatch with no carrier at all.
/// Source: `invariant.ts:19-25` — `isScopeCarrier(thisArg)` false.
pub fn DispatchReceiver::none() -> DispatchReceiver {
  { carrier: false, key: None, }
}

///|
/// A dispatch through a carrier, which may itself be unkeyed.
/// Source: `invariant.ts:19-25` — `isScopeCarrier(thisArg)` true, with whatever
/// `carrierKeyOf` reported.
pub fn DispatchReceiver::carrier(key : ScopeKey?) -> DispatchReceiver {
  { carrier: true, key, }
}

///|
/// Describe the receiver of a scoped dispatch.
/// Source: `invariant.ts:20-26` — the two lookups the check performs, in one
/// call: an absent carrier, a keyed carrier, and an unkeyed carrier are three
/// different receivers.
pub fn[V] DispatchReceiver::of(carrier : ScopeCarrier[V]?) -> DispatchReceiver {
  match carrier {
    None => DispatchReceiver::none()
    Some(carrier) => DispatchReceiver::carrier(carrier.key())
  }
}

///|
/// Whether this receiver is a carrier.
pub fn DispatchReceiver::is_carrier(self : DispatchReceiver) -> Bool {
  self.carrier
}

///|
/// The carrier's routing key, if it has one.
pub fn DispatchReceiver::key(self : DispatchReceiver) -> ScopeKey? {
  self.key
}

///|
/// A dispatch that violated the scoped-dispatch contract.
/// Source: `invariant.ts:21-30` — the two `fail(...)` calls, each naming the
/// event it rejected.
pub(all) enum ScopedDispatchError {
  /// A scope-filtered event was dispatched without a scope carrier.
  MissingCarrier(String)
  /// A scope-filtered event was dispatched with a carrier keyed to a different
  /// subject than its arguments name.
  SubjectMismatch(String)
} derive(Eq, Debug)

///|
/// How a scope-filtered event's payload relates to its routing carrier.
/// Source: `scoped-events.generated.ts:8-38` — a resolver function means the
/// payload names a subject; a `null` resolver means the payload cannot expose
/// its routing key.
pub(all) enum ScopedSubject {
  /// The payload names the routing subject, so a carrier keyed to a different
  /// key than the arguments name is a dispatch bug.
  Subject
  /// The payload cannot expose its external routing key, so the check is
  /// carrier presence only.
  Presence
} derive(Eq, Debug)

///|
/// Every declared scoped event, in the order the generator emitted it.
/// Source: `scoped-events.generated.ts:10-38` — the agent-, goal-, approval-,
/// system-prompt-, tools- and user-questions- families name a subject; the
/// session- and subagent- families are presence-only, because their payloads
/// carry no external key (see the plan's identity convention).
let scoped_subjects : Map[String, ScopedSubject] = Map([
  ("agent/assistant-stream", Subject),
  ("agent/created", Subject),
  ("agent/disposed", Subject),
  ("agent/error", Subject),
  ("agent/inbox/claimed", Subject),
  ("agent/inbox/discarded", Subject),
  ("agent/inbox/inserted", Subject),
  ("agent/pre-step", Subject),
  ("agent/request", Subject),
  ("agent/request-error", Subject),
  ("agent/status", Subject),
  ("agent/turn-stopping", Subject),
  ("approval/request", Subject),
  ("goal/changed", Subject),
  ("session/created", Presence),
  ("session/disposed", Presence),
  ("session/event", Presence),
  ("session/flush", Presence),
  ("subagent/end", Presence),
  ("subagent/start", Presence),
  ("system-prompt/assemble", Subject),
  ("tools/execute", Subject),
  ("tools/post-execute", Subject),
  ("tools/pre-execute", Subject),
  ("tools/ptc-dispatch-log", Subject),
  ("tools/result", Subject),
  ("user-questions/request", Subject),
])

///|
/// Resolve the declaration of one runtime event name.
/// Source: `scoped-events.generated.ts:48-50` `scopedSubjectResolverFor` —
/// `None` when the event is not scope-filtered.
pub fn scoped_subject_of(event : String) -> ScopedSubject? {
  scoped_subjects.get(event)
}

///|
/// Check one dispatch against the declared scoped events.
/// Source: `invariant.ts:16-33` — an undeclared event is ignored, a declared one
/// requires a carrier, and a subject-naming event additionally requires the
/// carrier key to be the subject the payload names. A tag BELOW the dispatch key
/// is not this check's business: carrier routing itself is `ScopeCarrier::admits`.
///
/// `subject` is the routing key the payload names, read by the host that owns
/// the payload type, and is ignored for a presence-only event. An unkeyed
/// carrier does not match a named subject.
pub fn check_scoped_dispatch(
  event : String,
  receiver : DispatchReceiver,
  subject : ScopeKey?,
) -> Result[Unit, ScopedDispatchError] {
  match scoped_subject_of(event) {
    None => Ok(())
    Some(kind) => {
      if !receiver.is_carrier() {
        return Err(MissingCarrier(event))
      }
      match kind {
        Presence => Ok(())
        Subject =>
          if receiver.key() == subject {
            Ok(())
          } else {
            Err(SubjectMismatch(event))
          }
      }
    }
  }
}
