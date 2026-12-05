// The wasm import object: only the wasm backends link these. The native
// service's worker process never references them — it boots the world through
// `abi_init_with_io` with its own seam record (see `host.mbt`).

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
/// The real bridge: one record over the imports above. Only `abi_init` (and
/// through it the exported surface) references this, so a test build never
/// links the imports. Wasm backends only — the native service boots through
/// `abi_init_with_io` instead.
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

///|
/// Initialize the harness world over the wasm host imports. Native builds
/// have no `host` import object; the native service's worker process calls
/// `abi_init_with_io` with its own seam record instead (see `host.mbt`).
pub fn abi_init(config : String) -> String {
  abi_init_with_io(host_io_real(), config)
}
