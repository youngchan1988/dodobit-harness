// Black-box tests for the shared absolute-path predicate.
//
// Source: `packages/session/session-format-v3-to-v4/tests/codec.spec.ts`'s
// header cases (`cwd: 'relative'`) and the plan's rule 8: POSIX roots, drive
// roots with either separator, and UNC roots are absolute; the empty string, a
// drive-relative path, and a plain relative path are not.

///|
test "accepts POSIX, drive, and UNC roots" {
  for
    path in [
      "/", "/x", "/work", "C:\\x", "C:\\", "C:/x", "c:/work", "\\\\server\\share",
      "\\\\server\\share\\dir", "\\x",
    ] {
    assert_true(is_absolute_path(path))
  }
}

///|
test "refuses empty, drive-relative, and relative paths" {
  for path in ["", "C:x", "C:", "x/y", "work", "./x", "../x", "1:/x", ":x"] {
    assert_false(is_absolute_path(path))
  }
}

///|
test "refuses a drive letter followed by a non-separator" {
  // `C:work` is drive-relative on Windows and must stay refused; `C:\work`
  // and `C:/work` are roots on Windows and are accepted above.
  assert_false(is_absolute_path("C:work"))
  assert_false(is_absolute_path("Z:relative/path"))
}

///|
test "accepts any ASCII drive letter case" {
  assert_true(is_absolute_path("A:\\root"))
  assert_true(is_absolute_path("z:/root"))
}
