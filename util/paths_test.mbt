// Blackbox tests for the platform-union absolute-path predicate.
//
// Source: `node:path` `isAbsolute` with the platform union declared in
// `paths.mbt`'s header. The cases below are the rule's contract: every accepted
// root form, and every form the union still refuses.

///|
test "accepts POSIX roots" {
  for path in ["/", "/x", "/work", "/work/project", "/."] {
    assert_true(@util.is_absolute_path(path))
  }
}

///|
test "accepts drive roots with either separator" {
  for path in ["C:\\x", "C:\\", "C:/x", "c:/work", "Z:\\", "a:/"] {
    assert_true(@util.is_absolute_path(path))
  }
}

///|
test "accepts UNC roots and other leading-separator paths" {
  // UNC (`\\server\share`), the `\\?\` / `\\.\` device forms, and lone
  // backslash roots all fall under the leading-separator rule.
  for
    path in [
      "\\\\server\\share", "\\\\server\\share\\dir", "\\\\?\\C:\\x", "\\\\.\\PhysicalDrive0",
      "\\x", "\\",
    ] {
    assert_true(@util.is_absolute_path(path))
  }
}

///|
test "refuses the empty string" {
  assert_false(@util.is_absolute_path(""))
}

///|
test "refuses drive-relative paths" {
  // `C:x` is not `C:\x`: Windows resolves it against the drive's current
  // directory, so it is not a root the union may accept.
  for path in ["C:x", "C:", "C:work", "Z:relative/path"] {
    assert_false(@util.is_absolute_path(path))
  }
}

///|
test "refuses relative paths" {
  for path in ["x/y", "work", "./x", "../x", ".", "..", "~", "1:/x", ":x"] {
    assert_false(@util.is_absolute_path(path))
  }
}

///|
test "refuses a digit or symbol in the drive position" {
  // Only an ASCII letter may name a drive; `1:\x` and `:\x` are relative.
  assert_false(@util.is_absolute_path("1:\\x"))
  assert_false(@util.is_absolute_path(":\\x"))
  assert_false(@util.is_absolute_path("_:/x"))
}
