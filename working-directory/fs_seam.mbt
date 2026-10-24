// The filesystem seam working-directory consumes.
//
// Ported from deepseek-harness `packages/fs/fs/src/types.ts` and
// `src/index.ts`, reduced to the three members `dsh-working-directory` reads
// (`resolve` at `index.ts:132`, `processPath` at `:142`, `stat` at the
// `FileSystem` interface) plus the `FsInfo.type` field the service branches on.
//
// # Deviations from the TS source, all deliberate
//
// **The full `dsh-fs` package is not ported.** It is a Service Definition with
// local and remote backends, guarded writes, literal edits, and directory
// listings; this consumer needs none of that. The seam keeps only the surface
// `working-directory/src/index.ts` touches, so the port's host supplies three
// closures instead of a service registration. The omitted members are a
// documented deviation for every later consumer that needs them; extending this
// seam (or extracting a shared `fs` package) is the follow-up, not silent
// widening here.
//
// **`FsTarget` is its `displayPath` alone.** The TS target carries an opaque
// `targetKey` for stale guards, which no working-directory path reads. The
// process path is derived from the target, so the port keeps one string field
// and `process_path` maps it into the execution world.
//
// **`FsInfo` keeps only `type`.** The version token and byte size serve
// guarded writes, which this consumer never performs.
//
// **Sync and un-signaled.** `resolve` may perform I/O in TS (`index.ts:124`),
// and every call took the cancellation signal. The port's seam is synchronous
// (theme 1 of the chain's deviation table) and takes no signal: the service
// checks its `CancelSignal` before and after the seam calls, which is the
// same observable contract the synchronous port of `agent-loop` established
// for `LlmSeam::stream`.
//
// **Results, not throws.** The seam closures return `Result` with the backend's
// message; the service folds them into its own `WorkingDirectoryError::Fs`.

///|
/// One target a backend resolved from a caller-supplied path.
/// Source: `types.ts:59` `FsTarget`, reduced to the display path.
pub(all) struct FsTarget {
  /// Path for model/UI-facing output. May be a local absolute path,
  /// workspace-relative path, or remote URI depending on the backend.
  display_path : String
}

///|
/// What a backend observed at one target.
/// Source: `types.ts:74` `FsInfo.type`.
pub(all) enum FsEntryType {
  File
  Directory
  Other
} derive(Eq, @debug.Debug)

///|
/// Metadata about one target.
/// Source: `types.ts:71` `FsInfo`, reduced to `type`.
pub(all) struct FsInfo {
  /// Whether the target is a regular file, a directory, or something else.
  entry_type : FsEntryType
} derive(Eq, @debug.Debug)

///|
/// The host's filesystem, as this package consumes it.
/// Source: `fs/src/index.ts:132/142` plus `stat`, restricted to the
/// working-directory call sites.
pub(all) struct WorkingDirectoryFs {
  /// Resolve a model/plugin-supplied path into a stable target; relative
  /// paths resolve against `cwd` when it is `Some`.
  resolve : (String, String?) -> Result[FsTarget, String]
  /// Observe one target; `None` means the target is absent.
  stat : (FsTarget) -> Result[FsInfo?, String]
  /// Return the canonical absolute path a subprocess in this filesystem's
  /// execution world can open.
  process_path : (FsTarget) -> Result[String, String]
}

///|
/// Build one filesystem seam over its three closures.
pub fn fs_seam(
  resolve~ : (String, String?) -> Result[FsTarget, String],
  stat~ : (FsTarget) -> Result[FsInfo?, String],
  process_path~ : (FsTarget) -> Result[String, String],
) -> WorkingDirectoryFs {
  { resolve, stat, process_path, }
}

///|
/// Join one cwd and a relative path the way the local backend's resolve does.
fn join_path(cwd : String, path : String) -> String {
  if cwd.has_suffix("/") {
    cwd + path
  } else {
    cwd + "/" + path
  }
}

///|
/// One in-memory filesystem backend for tests and hosts without a real one:
/// relative paths resolve against the supplied cwd, a fixed directory set
/// answers `stat`, and the process path is the resolved path.
pub fn memory_fs(
  directories? : Array[String] = [],
  files? : Array[String] = [],
) -> WorkingDirectoryFs {
  fs_seam(
    resolve=fn(path, cwd) {
      let resolved = if @util.is_absolute_path(path) {
        path
      } else {
        match cwd {
          Some(cwd) => join_path(cwd, path)
          None => path
        }
      }
      Ok({ display_path: resolved, })
    },
    stat=fn(target) {
      let path = target.display_path
      if directories.contains(path) {
        Ok(Some({ entry_type: Directory, }))
      } else if files.contains(path) {
        Ok(Some({ entry_type: File, }))
      } else {
        Ok(None)
      }
    },
    process_path=fn(target) { Ok(target.display_path) },
  )
}
