// The repository's single absolute-path predicate for durable Session paths.
//
// Source: Node's `path.isAbsolute` (`node:path`), which the session format's
// header rules and `packages/core/session/src/index.ts:114` both call to admit
// a `cwd`. Two packages need the answer — `session` validates a creation header
// and `session_format` admits v3/v4 headers — so the rule lives in this shared
// lower layer rather than in either of them.
//
// Deviations from the TS source, all deliberate:
// - There is no platform split. TS dispatches on `process.platform`, so the
//   POSIX and Win32 rules are mutually exclusive and one host answers with one
//   of them. A ported reader restores durable logs that may have been written
//   on either platform, so the durable rule is their union: a POSIX root, a
//   drive-letter root, and a UNC root are all absolute, whatever host is
//   reading them. Rejecting a `C:\` cwd because the reader happens to run on
//   POSIX would refuse a log this code has no business judging, and accepting
//   `/x` on Windows likewise restores a log written elsewhere.
// - TS resolves `\\?\` and `\\.\` device paths as absolute through the same
//   leading-separator rule; the port states that rule directly rather than
//   enumerating prefixes.
//
// The union stays honest by refusing what neither platform calls a root: the
// empty string, a drive-relative path (`C:x`), and any relative path (`x/y`,
// `Z:relative/path`).

///|
/// Whether a path is absolute on any supported platform.
///
/// Accepts a POSIX root (`/x`), a Windows drive root with either separator
/// (`C:\x`, `C:/x`), and any other path with a leading separator — which covers
/// UNC roots (`\\server\share`) and the `\\?\` / `\\.\` device forms. Refuses
/// the empty string, a drive-relative path (`C:x`), and any other relative path
/// (`x/y`, `Z:relative/path`).
pub fn is_absolute_path(path : String) -> Bool {
  if path.has_prefix("/") || path.has_prefix("\\") {
    return true
  }
  match (path.get_char(0), path.get_char(1), path.get_char(2)) {
    (Some(letter), Some(':'), Some(separator)) =>
      is_ascii_letter(letter) && (separator == '\\' || separator == '/')
    _ => false
  }
}

///|
/// Whether a character is an ASCII letter, the drive-letter rule above.
fn is_ascii_letter(value : Char) -> Bool {
  (value >= 'a' && value <= 'z') || (value >= 'A' && value <= 'Z')
}
