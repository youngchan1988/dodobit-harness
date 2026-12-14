// The wasm import object: only the wasm backends link these. The native
// service's worker process never references them — it boots the world through
// `abi_init_with_io` with its own seam record (see `host.mbt`).
//
// Host strings cross the boundary differently per wasm target:
//   - wasm-gc: MoonBit `String` (an externref when linked with
//     `-use-js-builtin-string`), exactly as the JS host expects.
//   - wasm (non-GC): extern stubs cannot use `String` at all, so the seam
//     passes UTF-8 `Bytes` and converts around the import. This keeps the
//     linear-memory backend usable from non-JS wasm runtimes.

///|
/// One-way event delivery. The host never blocks the caller; events are
/// queued and flushed to connected clients by the host's own scheduler.
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(json)
extern "wasm" fn host_emit_ffi(json : Bytes) = "host" "emit"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_emit_ffi(json : String) = "host" "emit"

///|
/// Blocking LLM dispatch. `request` is the JSON form of one `LoopRequest`
/// (see `llm_seam.mbt`); the return value is a JSON array of chunk records
/// (see `decode_chunk`) or `{"error": "..."}`. The host runs the network call
/// synchronously, so this import may block for seconds.
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(request)
extern "wasm" fn host_llm_request_ffi(request : Bytes) -> Bytes = "host" "llm_request"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_llm_request_ffi(request : String) -> String = "host" "llm_request"

///|
/// Wall-clock milliseconds from the host, used for session metadata only.
extern "wasm" fn host_now_ms() -> Int64 = "host" "now_ms"

///|
/// Session persistence files. One JSONL file per session under the host's
/// `sessions/` directory: line 1 is the stored header, every following line
/// one event row. An empty return from `read_session_file` means "no such
/// session"; the other operations are fire-and-forget (the host's writes are
/// synchronous).
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(id)
extern "wasm" fn host_read_session_file_ffi(id : Bytes) -> Bytes = "host" "read_session_file"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_read_session_file_ffi(id : String) -> String = "host" "read_session_file"

///|
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(id, content)
extern "wasm" fn host_write_session_file_ffi(
  id : Bytes,
  content : Bytes,
) -> Unit = "host" "write_session_file"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_write_session_file_ffi(
  id : String,
  content : String,
) -> Unit = "host" "write_session_file"

///|
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(id, content)
extern "wasm" fn host_append_session_file_ffi(
  id : Bytes,
  content : Bytes,
) -> Unit = "host" "append_session_file"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_append_session_file_ffi(
  id : String,
  content : String,
) -> Unit = "host" "append_session_file"

///|
/// JSON array of the stored session ids currently visible to the host.
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(_unused)
extern "wasm" fn host_list_session_ids_ffi(_unused : Bytes) -> Bytes = "host" "list_session_ids"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_list_session_ids_ffi(_unused : String) -> String = "host" "list_session_ids"

///|
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(id)
extern "wasm" fn host_remove_session_file_ffi(id : Bytes) -> Unit = "host" "remove_session_file"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_remove_session_file_ffi(id : String) -> Unit = "host" "remove_session_file"

///|
/// Blocking user decision. The host parks the worker thread until the UI
/// answers; the return value is the answer JSON the UI submitted (empty
/// string = abandoned). Used by the approval channel and the user-question
/// service; may block indefinitely.
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(json)
extern "wasm" fn host_decision_request_ffi(json : Bytes) -> Bytes = "host" "decision_request"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_decision_request_ffi(json : String) -> String = "host" "decision_request"

///|
/// Blocking local execution seam backing the bash/fs/search tools. The
/// request is one JSON object `{op, cwd, ...}` with `op` one of
/// `shell|read|write|edit|glob|grep`; the return value is
/// `{"ok": true, "data": {...}}` or `{"ok": false, "error": "..."}`. The
/// host does the process spawn, filesystem IO, and search (with the
/// truncation caps and the read-before-write observation policy) and may
/// block for the duration of the operation.
#cfg(target="wasm")
#unsafe_skip_stub_check
#borrow(request)
extern "wasm" fn host_exec_ffi(request : Bytes) -> Bytes = "host" "exec"

///|
#cfg(target="wasm-gc")
extern "wasm" fn host_exec_ffi(request : String) -> String = "host" "exec"

// --- String marshalling around the target-specific stubs -------------------

///|
#cfg(target="wasm")
fn host_string_in(text : String) -> Bytes {
  @utf8.encode(text)
}

///|
#cfg(target="wasm-gc")
fn host_string_in(text : String) -> String {
  text
}

///|
#cfg(target="wasm")
fn host_string_out(bytes : Bytes) -> String {
  @utf8.decode_lossy(bytes)
}

///|
#cfg(target="wasm-gc")
fn host_string_out(text : String) -> String {
  text
}

///|
/// The real bridge: one record over the imports above. Only `abi_init` (and
/// through it the exported surface) references this, so a test build never
/// links the imports. Wasm backends only — the native service boots through
/// `abi_init_with_io` instead.
fn host_io_real() -> HostIo {
  {
    emit: fn(json) { host_emit_ffi(host_string_in(json)) },
    llm_request: fn(request) {
      host_string_out(host_llm_request_ffi(host_string_in(request)))
    },
    now_ms: fn() { host_now_ms() },
    read_session_file: fn(id) {
      host_string_out(host_read_session_file_ffi(host_string_in(id)))
    },
    write_session_file: fn(id, content) {
      host_write_session_file_ffi(host_string_in(id), host_string_in(content))
    },
    append_session_file: fn(id, content) {
      host_append_session_file_ffi(host_string_in(id), host_string_in(content))
    },
    list_session_ids: fn(unused) {
      host_string_out(host_list_session_ids_ffi(host_string_in(unused)))
    },
    remove_session_file: fn(id) { host_remove_session_file_ffi(host_string_in(id)) },
    decision_request: fn(json) {
      host_string_out(host_decision_request_ffi(host_string_in(json)))
    },
    exec: fn(request) {
      host_string_out(host_exec_ffi(host_string_in(request)))
    },
  }
}

///|
/// Initialize the harness world over the wasm host imports. Native builds
/// have no `host` import object; the native service's worker process calls
/// `abi_init_with_io` with its own seam record instead (see `host.mbt`).
pub fn abi_init(config : String) -> String {
  abi_init_with_io(host_io_real(), config)
}
