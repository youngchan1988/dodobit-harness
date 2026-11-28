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
// **Results, not throws.** The seam closures return `Result`; the service folds
// a failure into its own `WorkingDirectoryError::Fs`.
//
// **Failures are typed.** The closures answer `FsError` with one code from the
// shared `FS_ERROR_CODES` vocabulary (`types.ts`) instead of a bare message, so
// a host routes absence, permission, and I/O failures without parsing text. The
// vocabulary keeps the range's `FS_PATCH_MISMATCH`, `FS_SAME_TARGET`, and
// `FS_ALREADY_EXISTS` codes even though the patch/delete/move provider members
// that raise them are omitted with the rest of `dsh-fs`.
//
// **Errno classification happens in the host.** `src/errno.ts` classifies a
// caught Node errno and returns an unchanged `FsError`; the port has no Node
// errors, so the host classifies its own caught value. `fs_error_from_errno`
// keeps the same errno table as a pure function for a host whose backend does
// surface an errno string.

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
/// Stable, machine-routable filesystem failure codes.
/// Source: `types.ts` `FS_ERROR_CODES`, in declaration order.
pub(all) enum FsErrorCode {
  /// The path does not exist (`FS_NOT_FOUND`).
  NotFound
  /// The path is not a directory (`FS_NOT_DIRECTORY`).
  NotDirectory
  /// The content is not UTF-8 text (`FS_NOT_TEXT`).
  NotText
  /// The target is not a regular file (`FS_NOT_REGULAR_FILE`).
  NotRegularFile
  /// The content exceeds the provider's bound (`FS_TOO_LARGE`).
  TooLarge
  /// The host refused access (`FS_PERMISSION_DENIED`).
  PermissionDenied
  /// The sandbox policy refused the operation (`FS_SANDBOX_DENIED`).
  SandboxDenied
  /// The backend failed for any other reason (`FS_IO_ERROR`).
  IoError
  /// A version guard rejected a stale target (`FS_STALE_VERSION`).
  StaleVersion
  /// No authoritative observation backs a guarded write (`FS_NOT_OBSERVED`).
  NotObserved
  /// A literal edit matched ambiguously (`FS_AMBIGUOUS_EDIT`).
  AmbiguousEdit
  /// A literal edit matched nothing (`FS_EDIT_NOT_FOUND`).
  EditNotFound
  /// The caller's signal aborted the operation (`FS_ABORTED`).
  Aborted
  /// A patch hunk did not apply (`FS_PATCH_MISMATCH`).
  PatchMismatch
  /// A move named one target as both source and destination (`FS_SAME_TARGET`).
  SameTarget
  /// A guarded create found an existing file (`FS_ALREADY_EXISTS`).
  AlreadyExists
}

///|
/// The wire name of one filesystem failure code.
pub fn FsErrorCode::name(self : FsErrorCode) -> String {
  match self {
    NotFound => "FS_NOT_FOUND"
    NotDirectory => "FS_NOT_DIRECTORY"
    NotText => "FS_NOT_TEXT"
    NotRegularFile => "FS_NOT_REGULAR_FILE"
    TooLarge => "FS_TOO_LARGE"
    PermissionDenied => "FS_PERMISSION_DENIED"
    SandboxDenied => "FS_SANDBOX_DENIED"
    IoError => "FS_IO_ERROR"
    StaleVersion => "FS_STALE_VERSION"
    NotObserved => "FS_NOT_OBSERVED"
    AmbiguousEdit => "FS_AMBIGUOUS_EDIT"
    EditNotFound => "FS_EDIT_NOT_FOUND"
    Aborted => "FS_ABORTED"
    PatchMismatch => "FS_PATCH_MISMATCH"
    SameTarget => "FS_SAME_TARGET"
    AlreadyExists => "FS_ALREADY_EXISTS"
  }
}

///|
/// Parse one filesystem failure code, or `None`.
pub fn fs_error_code_of(name : String) -> FsErrorCode? {
  for
    code in [
      NotFound,
      NotDirectory,
      NotText,
      NotRegularFile,
      TooLarge,
      PermissionDenied,
      SandboxDenied,
      IoError,
      StaleVersion,
      NotObserved,
      AmbiguousEdit,
      EditNotFound,
      Aborted,
      PatchMismatch,
      SameTarget,
      AlreadyExists,
    ] {
    if code.name() == name {
      return Some(code)
    }
  }
  None
}

///|
/// Every shared filesystem failure code, in declaration order.
/// Source: `types.ts` `FS_ERROR_CODES`.
pub let fs_error_codes : Array[String] = [
  "FS_NOT_FOUND", "FS_NOT_DIRECTORY", "FS_NOT_TEXT", "FS_NOT_REGULAR_FILE", "FS_TOO_LARGE",
  "FS_PERMISSION_DENIED", "FS_SANDBOX_DENIED", "FS_IO_ERROR", "FS_STALE_VERSION",
  "FS_NOT_OBSERVED", "FS_AMBIGUOUS_EDIT", "FS_EDIT_NOT_FOUND", "FS_ABORTED", "FS_PATCH_MISMATCH",
  "FS_SAME_TARGET", "FS_ALREADY_EXISTS",
]

///|
/// One typed filesystem failure: a shared code plus the backend's diagnostic.
/// Source: `types.ts` `FsError` (`name = 'FsError'`), reduced to the code and
/// message the seam carries.
pub(all) struct FsError {
  /// The routable failure class.
  code : FsErrorCode
  /// The backend's diagnostic, naming the path and what failed.
  message : String
}

///|
/// Build one typed filesystem failure.
pub fn fs_error(code : FsErrorCode, message : String) -> FsError {
  { code, message, }
}

///|
pub impl Show for FsError with fn output(self, logger) {
  logger.write_string(self.message)
}

///|
/// Classify one host errno failure into the shared codes.
/// Source: `errno.ts` `fsErrorFromErrno`. The port takes the errno `code` and
/// message the host already caught; an already-typed failure never reaches
/// here, and a value without a string errno code stays the host's own defect.
pub fn fs_error_from_errno(
  operation : String,
  display_path : String,
  errno_code : String,
  errno_message : String,
) -> FsError {
  let failure = "cannot " + operation + " " + json_quote(display_path)
  match errno_code {
    "ENOENT" | "ENOTDIR" => fs_error(NotFound, failure + ": not found")
    "EACCES" | "EPERM" =>
      fs_error(PermissionDenied, failure + ": permission denied")
    "EISDIR" => fs_error(NotRegularFile, failure + ": not a regular file")
    _ => fs_error(IoError, failure + ": " + errno_message)
  }
}

///|
/// The host's filesystem, as this package consumes it.
/// Source: `fs/src/index.ts:132/142` plus `stat`, restricted to the
/// working-directory call sites.
pub(all) struct WorkingDirectoryFs {
  /// Resolve a model/plugin-supplied path into a stable target; relative
  /// paths resolve against `cwd` when it is `Some`.
  resolve : (String, String?) -> Result[FsTarget, FsError]
  /// Observe one target; `None` means the target is absent.
  stat : (FsTarget) -> Result[FsInfo?, FsError]
  /// Return the canonical absolute path a subprocess in this filesystem's
  /// execution world can open.
  process_path : (FsTarget) -> Result[String, FsError]
}

///|
/// Build one filesystem seam over its three closures.
pub fn fs_seam(
  resolve~ : (String, String?) -> Result[FsTarget, FsError],
  stat~ : (FsTarget) -> Result[FsInfo?, FsError],
  process_path~ : (FsTarget) -> Result[String, FsError],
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
