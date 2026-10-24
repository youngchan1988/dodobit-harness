// The public admission entry for released v3/v4 Session paths.
//
// The v3 and v4 header rules both ask what an absolute `cwd` is, and their
// consumers import that answer from `session_format`. The rule itself lives in
// `util/paths.mbt` — the shared lower layer both `session` and `session_format`
// already depend on — so this module is only the public spelling: the exported
// signature stays put while the implementation is shared, and a durable `cwd`
// accepted by one generation is accepted by the other.
//
// See `util/paths.mbt` for the rule, its refusals, and the platform-union
// policy that replaces the TS source's `process.platform` dispatch.

///|
/// Whether a path is absolute on any supported platform.
///
/// Delegates to `@util.is_absolute_path`; see `util/paths.mbt` for the accepted
/// roots and the refused forms.
pub fn is_absolute_path(path : String) -> Bool {
  @util.is_absolute_path(path)
}
