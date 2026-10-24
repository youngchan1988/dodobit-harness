// Errors raised while restoring a durable Session artifact.
//
// Ported from deepseek-harness
// `packages/session/session-format/src/error.ts` (9 lines).
//
// Deviations from the TS source:
// - TS declares `SessionFormatError extends Error` and
//   `SessionFormatUnsupportedMigrationError extends SessionFormatError`. MoonBit
//   `suberror` has no inheritance, so the two classes become two variants of
//   one error type; `Unsupported` is what a caller previously caught as
//   `SessionFormatUnsupportedMigrationError`. Keeping one type keeps
//   `Result[T, SessionFormatError]` as the single boundary error, matching how
//   the rest of this repository models a closed failure set.

///|
/// A durable Session artifact that cannot be restored or migrated losslessly.
pub(all) suberror SessionFormatError {
  /// The value is malformed.
  Invalid(String)
  /// The value is well-formed but its released policy has no supported
  /// migration in this build.
  Unsupported(String)
}

///|
/// The diagnostic text, identical to the text the TS source throws.
pub fn SessionFormatError::message(self : SessionFormatError) -> String {
  match self {
    Invalid(message) => message
    Unsupported(message) => message
  }
}

///|
pub impl Show for SessionFormatError with fn output(self, logger) {
  logger.write_string(self.message())
}
