// Platform-neutral absolute-path admission for durable Session paths.
//
// The v3 and v4 header rules both ask Node's `path.isAbsolute` what an
// absolute `cwd` is. The repository ported that predicate twice (here in
// `v3_admission.mbt` and again in `session/session.mbt`); this module is the
// shared spelling the format packages use, so a durable `cwd` accepted by one
// generation is accepted by the other.
//
// Deviations from the TS source:
// - There is no platform split. TS dispatches on `process.platform`, so the
//   same string can be absolute on Windows and relative on POSIX. A ported
//   reader restores logs written on either platform, and the durable rule is
//   therefore the union: POSIX lexical roots, drive-letter roots, and UNC
//   roots are all absolute, whatever host is reading them.
// - TS resolves `\\?\` and `\\.\` device paths as absolute through the same
//   leading-separator rule; the port states that rule directly rather than
//   enumerating prefixes.
// - `session/session.mbt` keeps its own private copy because `session` is a
//   lower layer than `session_format` and cannot import it; the behaviour is
//   identical.

///|
/// Whether a path is absolute on any supported platform.
///
/// Accepts a POSIX root (`/x`), a Windows drive root with either separator
/// (`C:\x`, `C:/x`), and a UNC root (`\\server\share`). Refuses the empty
/// string, a drive-relative path (`C:x`), and any other relative path
/// (`x/y`).
///
/// Source: Node's `path.isAbsolute` with the platform union described above.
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
