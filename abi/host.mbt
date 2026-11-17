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
extern "wasm" fn host_append_session_file(id : String, content : String) -> Unit = "host" "append_session_file"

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
