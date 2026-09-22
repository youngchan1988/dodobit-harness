// Package-owned scoped-dispatch invariants.
//
// Ported from deepseek-harness `packages/core/scope/src/invariant.ts` (41 lines).
//
// Deviations from the TS source:
// - TS installs a Cordis companion plugin (`name` / `inject` / `apply`) into the
//   `invariants` service and reacts to the `internal/dispatch` event. Neither
//   the invariants service nor a fiber-carrying dispatch event is part of the
//   ported surface, so what survives is the check that companion ran, as a pure
//   function: the observation point is `EventBus::on_dispatch`, and the host
//   calls this from its observer.
// - `thisArg` is `unknown` in TS, narrowed by `isScopeCarrier` / `carrierKeyOf`.
//   Here the receiver is a `DispatchReceiver`, which is how those two lookups —
//   "is there a carrier" and "which key" — reach the check; `DispatchReceiver::of`
//   performs both in one call.
// - `fail(message)` becomes `Err(ScopedDispatchError)` and the message assembly
//   stays with the caller, as it does for the ported `FiberError`.
// - TS reads the subject out of `args` through the generated resolver; here the
//   host passes the subject it read, because it owns the payload type.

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
