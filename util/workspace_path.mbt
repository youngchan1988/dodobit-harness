// Workspace path classification and joining for Host-facing paths.
//
// Ported from deepseek-harness `packages/util/workspace-path/src/index.ts`
// (`isAbsoluteWorkspacePath` / `resolveWorkspacePath`, lines 11-33) at
// 0.2.1-rc.3, including `8656e1c23d`'s leading `./` stripping.
//
// Deviations from the TS source:
// - Only the two path helpers are ported. The display helpers
//   (`abbreviateHomePath`, `workspaceTitleOf`, `pathPartsOf`) and the
//   `file-address` submodule are called only by unported UI and fs-local
//   packages, so they have no consumer here.
// - `undefined` becomes `None` for an unknown cwd.
//
// This predicate is deliberately narrower than `paths.mbt`'s platform-union
// `is_absolute_path`: a lone leading backslash is not a Windows root, and
// only a drive or UNC prefix makes a Windows path absolute. Session durability
// and workspace joins answer different questions, so the two are not merged.

///|
/// Whether a path uses a Windows drive or UNC prefix.
/// Source: `index.ts:11-13` `isWindowsStylePath`.
fn is_windows_style_path(value : String) -> Bool {
  if value.has_prefix("\\\\") {
    return true
  }
  match (value.get_char(0), value.get_char(1), value.get_char(2)) {
    (Some(letter), Some(':'), Some(separator)) =>
      is_ascii_letter(letter) && (separator == '\\' || separator == '/')
    _ => false
  }
}

///|
/// Whether a path is absolute in either spelling the Host accepts: POSIX
/// (`/a/b`), or a Windows drive or UNC prefix.
/// Source: `index.ts:17-20` `isAbsoluteWorkspacePath`.
pub fn is_absolute_workspace_path(path : String) -> Bool {
  path.has_prefix("/") || is_windows_style_path(path)
}

///|
/// Whether a character is one of the two path separators.
fn is_separator(value : Char) -> Bool {
  value == '/' || value == '\\'
}

///|
/// Whether the character at `index` is a path separator.
fn separator_at(value : String, index : Int) -> Bool {
  match value.get_char(index) {
    Some(character) => is_separator(character)
    None => false
  }
}

///|
/// Drop every trailing separator.
/// Source: `index.ts:31` `cwd.replace(/[/\\]+$/, '')`.
fn trim_trailing_separators(value : String) -> String {
  let mut end = value.length()
  while end > 0 {
    match value.get_char(end - 1) {
      Some(character) =>
        if is_separator(character) {
          end = end - 1
        } else {
          break
        }
      None => break
    }
  }
  value[0:end].to_owned()
}

///|
/// Drop leading separator runs and leading `./` segments.
/// Source: `index.ts:32` `path.replace(/^(?:\.?[/\\])+/, '')` — the repeated
/// group strips `./`, `.\`, `/` and `\` in any mix, so `././src` becomes
/// `src`, while `../a.ts` is left alone (a `..` is not a `./` segment).
fn trim_leading_relative_segments(value : String) -> String {
  let mut index = 0
  let mut scanning = true
  while scanning {
    scanning = false
    match value.get_char(index) {
      Some('.') =>
        if separator_at(value, index + 1) {
          index = index + 2
          scanning = true
        }
      Some(separator) =>
        if is_separator(separator) {
          index = index + 1
          scanning = true
        }
      None => ()
    }
  }
  value[index:].to_owned()
}

///|
/// Resolve a Workspace-relative path into the Host-facing spelling used by
/// path operations: join it to `cwd` when a root is known, dropping leading
/// separators and `./` segments; return the path unchanged when it is already
/// absolute or when no root is known.
/// Source: `index.ts:27-33` `resolveWorkspacePath`.
pub fn resolve_workspace_path(cwd : String?, path : String) -> String {
  if is_absolute_workspace_path(path) {
    return path
  }
  let cwd = match cwd {
    None => return path
    Some(cwd) => cwd
  }
  if cwd == "" {
    return path
  }
  let separator = if is_windows_style_path(cwd) && cwd.contains("\\") {
    "\\"
  } else {
    "/"
  }
  trim_trailing_separators(cwd) +
  separator +
  trim_leading_relative_segments(path)
}
