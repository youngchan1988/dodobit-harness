// Blackbox tests for the workspace path helpers.
//
// Source: `packages/util/workspace-path/tests/index.spec.ts` at 0.2.1-rc.3.
// The `./` cases are the `8656e1c23d` fix: leading relative segments are
// dropped when joining, while `../` is preserved.

///|
test "classifies POSIX, Windows drive, and UNC paths as absolute" {
  for path in ["/a/b", "C:\\x\\a.ts", "C:/x/a.ts", "\\\\server\\share"] {
    assert_true(@util.is_absolute_workspace_path(path))
  }
  // A lone leading backslash and a drive-relative path are not roots.
  for path in ["src/a.ts", "", "\\x", "C:x"] {
    assert_false(@util.is_absolute_workspace_path(path))
  }
}

///|
test "resolves relative paths without changing absolute paths" {
  assert_eq(@util.resolve_workspace_path(Some("/w"), "src/a.ts"), "/w/src/a.ts")
  // `8656e1c23d`: leading `./` segments are dropped when joining.
  assert_eq(
    @util.resolve_workspace_path(Some("/w"), "././src/a.ts"),
    "/w/src/a.ts",
  )
  assert_eq(
    @util.resolve_workspace_path(Some("C:\\w"), ".\\src\\a.ts"),
    "C:\\w\\src\\a.ts",
  )
  // A parent segment is preserved, not resolved away.
  assert_eq(@util.resolve_workspace_path(Some("/w"), "../a.ts"), "/w/../a.ts")
  assert_eq(@util.resolve_workspace_path(Some("/w/"), "/abs/a.ts"), "/abs/a.ts")
  assert_eq(@util.resolve_workspace_path(None, "src/a.ts"), "src/a.ts")
  assert_eq(@util.resolve_workspace_path(Some(""), "src/a.ts"), "src/a.ts")
  assert_eq(
    @util.resolve_workspace_path(Some("/w"), "C:\\x\\a.ts"),
    "C:\\x\\a.ts",
  )
  assert_eq(
    @util.resolve_workspace_path(Some("/w"), "\\\\server\\share"),
    "\\\\server\\share",
  )
}

///|
test "keeps Windows drive-root and directory joins fully qualified" {
  assert_eq(
    @util.resolve_workspace_path(Some("C:\\"), "src\\a.ts"),
    "C:\\src\\a.ts",
  )
  assert_eq(
    @util.resolve_workspace_path(Some("C:\\work\\"), "src\\a.ts"),
    "C:\\work\\src\\a.ts",
  )
  assert_eq(
    @util.resolve_workspace_path(Some("C:/work/"), "src/a.ts"),
    "C:/work/src/a.ts",
  )
}
