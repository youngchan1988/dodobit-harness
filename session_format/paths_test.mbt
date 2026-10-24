// Blackbox regression for the public wrapper in `paths.mbt`.
//
// The rule and its full case table live in `util/paths_test.mbt`; this file only
// checks that `session_format`'s exported spelling still delegates to it, so the
// released v3/v4 admission keeps answering exactly what `session` answers. It
// samples one form per rule branch rather than copying the util table.

///|
test "delegates to util for every branch of the rule" {
  for
    path in [
      // accepted: POSIX root, drive root (both separators), UNC root
      "/x", "C:\\x", "C:/x", "\\\\server\\share",
      // refused: empty, drive-relative, relative
       "", "C:x", "Z:relative/path", "x/y",
    ] {
    assert_eq(is_absolute_path(path), @util.is_absolute_path(path))
  }
}

///|
test "keeps the accepted and refused outcomes the v3/v4 headers rely on" {
  assert_true(is_absolute_path("/work/project"))
  assert_true(is_absolute_path("C:\\work"))
  assert_false(is_absolute_path("relative"))
}
