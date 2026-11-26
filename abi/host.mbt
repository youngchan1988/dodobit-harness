// The host seams: the wasm module is embedded by the dodobit-desktop Node
// service, which instantiates it with the `host` import object below. Every
// crossing is a JSON string; the ABI never leaks MoonBit GC structs.

///|
/// One-way event delivery. The host never blocks the caller; events are
/// queued and flushed to connected clients by the host's own scheduler.
extern "wasm" fn host_emit(json : String) = "host" "emit"

///|
/// Blocking LLM dispatch. `request` is the JSON form of one `LoopRequest`
/// (see `llm_seam.mbt`); the return value is a JSON array of chunk records
/// (see `decode_chunk`) or `{"error": "..."}`. The host runs the network call
/// synchronously (a spawned child), so this import may block for seconds.
extern "wasm" fn host_llm_request(request : String) -> String = "host" "llm_request"

///|
/// Wall-clock milliseconds from the host, used for session metadata only.
extern "wasm" fn host_now_ms() -> Int64 = "host" "now_ms"

///|
/// Session persistence files. One JSONL file per session under the host's
/// `sessions/` directory: line 1 is the stored header, every following line
/// one event row. An empty return from `read_session_file` means "no such
/// session"; the other operations are fire-and-forget (the host's writes are
/// synchronous).
extern "wasm" fn host_read_session_file(id : String) -> String = "host" "read_session_file"

///|
extern "wasm" fn host_write_session_file(id : String, content : String) -> Unit = "host" "write_session_file"

///|
extern "wasm" fn host_append_session_file(
  id : String,
  content : String,
) -> Unit = "host" "append_session_file"

///|
/// JSON array of the stored session ids currently visible to the host.
extern "wasm" fn host_list_session_ids(_unused : String) -> String = "host" "list_session_ids"

///|
extern "wasm" fn host_remove_session_file(id : String) -> Unit = "host" "remove_session_file"

///|
/// Blocking user decision. The host parks the worker thread (Atomics.wait)
/// until the desktop UI answers over HTTP; the return value is the answer
/// JSON the UI submitted (empty string = abandoned). Used by the approval
/// channel and the user-question service; may block indefinitely.
extern "wasm" fn host_decision_request(json : String) -> String = "host" "decision_request"

///|
/// Blocking local execution seam backing the bash/fs/search tools. The
/// request is one JSON object `{op, cwd, ...}` with `op` one of
/// `shell|read|write|edit|glob|grep`; the return value is
/// `{"ok": true, "data": {...}}` or `{"ok": false, "error": "..."}`. The
/// host does the process spawn, filesystem IO, and search (with the
/// truncation caps and the read-before-write observation policy) and may
/// block for the duration of the operation.
extern "wasm" fn host_exec(request : String) -> String = "host" "exec"

///|
/// Every host crossing above, as one record.
///
/// The wasm imports resolve only inside the embedding host module: a bare or
/// test build has no `host` import object and fails to instantiate as soon as
/// one of them is linked. So nothing below this file calls an import
/// directly. `abi_init` takes `host_io_real()`; the rest of the ABI reads the
/// crossings off this record, which lets whitebox tests drive the whole
/// surface (`build_world`, the mount paths, `abi_fork_session`, restore) with
/// in-memory fakes and no host module at all.
priv struct HostIo {
  emit : (String) -> Unit
  llm_request : (String) -> String
  now_ms : () -> Int64
  read_session_file : (String) -> String
  write_session_file : (String, String) -> Unit
  append_session_file : (String, String) -> Unit
  list_session_ids : (String) -> String
  remove_session_file : (String) -> Unit
  decision_request : (String) -> String
  exec : (String) -> String
}

///|
/// The real bridge: one record over the imports above. Only `abi_init` (and
/// through it the exported surface) references this, so a test build never
/// links the imports.
fn host_io_real() -> HostIo {
  {
    emit: fn(json) { host_emit(json) },
    llm_request: fn(request) { host_llm_request(request) },
    now_ms: fn() { host_now_ms() },
    read_session_file: fn(id) { host_read_session_file(id) },
    write_session_file: fn(id, content) { host_write_session_file(id, content) },
    append_session_file: fn(id, content) {
      host_append_session_file(id, content)
    },
    list_session_ids: fn(unused) { host_list_session_ids(unused) },
    remove_session_file: fn(id) { host_remove_session_file(id) },
    decision_request: fn(json) { host_decision_request(json) },
    exec: fn(request) { host_exec(request) },
  }
}
