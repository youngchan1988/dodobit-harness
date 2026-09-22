// Ownership of one unpublished Session before registry publication.
//
// Ported from deepseek-harness `packages/core/session/src/preparation.ts` (49
// lines).
//
// Deviations from the TS source:
// - `[Symbol.dispose]` is a MoonBit method, `dispose()`; there is no
//   `using`-style scope to bind it to, so a caller invokes it explicitly, which
//   is what the TS `using` declaration desugars to anyway.
// - `SessionPreparationOptions.release` is `(() -> Unit)?`; the TS `release?:
//   () => void` is the same optional callback. `options ?? {}` at the TS
//   `create` site is the port's `None` default.

///|
/// Options for a preparation whose provider retains unpublished state.
/// Source: `preparation.ts:9` `SessionPreparationOptions`.
pub(all) struct SessionPreparationOptions {
  /// Release provider-owned state when the Session was not published.
  release : (() -> Unit)?
}

///|
/// One exact unpublished Session and the provider state that keeps it usable.
/// Disposal is synchronous and idempotent. Providers decide whether release
/// returns the Session to a cache or discards it; publication may consume that
/// state before disposal, making the callback a no-op.
/// Source: `preparation.ts:20` `SessionPreparation`.
pub(all) struct SessionPreparation {
  /// The exact Session to use for setup and publication.
  session : Session
  /// Optional provider release behavior.
  priv options : SessionPreparationOptions
  /// Whether `dispose` has already run; makes disposal idempotent.
  priv mut released : Bool
}

///|
/// Wrap an unpublished Session in one preparation lifetime.
/// Source: `preparation.ts:39` `SessionPreparation.create`.
pub fn SessionPreparation::create(
  session : Session,
  options? : SessionPreparationOptions,
) -> SessionPreparation {
  let options = match options {
    Some(options) => options
    None => { release: None, }
  }
  { session, options, released: false, }
}

///|
/// Release provider state once when this preparation leaves its caller.
/// Source: `preparation.ts:44` `[Symbol.dispose]`.
pub fn SessionPreparation::dispose(self : SessionPreparation) -> Unit {
  if self.released {
    return
  }
  self.released = true
  match self.options.release {
    Some(release) => release()
    None => ()
  }
}
