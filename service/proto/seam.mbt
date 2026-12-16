// Seam channel codec: the blocking-request protocol the worker's harness
// seams ride to reach the async host. One TCP connection, NDJSON lines both
// ways, requests correlated by id. The worker is strictly sequential, so at
// most one request is in flight; the host answers in kind.

///|
/// One seam request from the worker.
pub(all) enum SeamRequest {
  /// Session-file persistence: `read` returns the file content ("" = no such
  /// session), `write`/`append`/`remove` are fire-and-forget, `list` returns
  /// the stored session ids.
  Fs(String, String, String, String)
  /// One `host_exec` op; `request` is the exact JSON object the harness ABI
  /// serializes (`{op, cwd, ...}`), and the reply `raw` is the exact envelope
  /// string the ABI expects back.
  Exec(String, String)
  /// One LLM dispatch: `request` is the serialized `LoopRequest`; the host
  /// streams `chunk` lines before the final answer (the worker feeds each
  /// into the live attempt re-entrantly, exactly like the JS llm-fetch child).
  Llm(String, String)
  /// One decision request (approval gate / user questions). The reply `raw`
  /// is the answer JSON the HTTP decision route delivered, or
  /// `{"action":"cancel"}` when abandoned/cancelled.
  Decision(String, String)
}

///|
/// One seam reply from the host.
pub(all) enum SeamReply {
  /// Final answer for request `id`. For LLM requests `raw` is the full chunk
  /// record array (ignored by the worker when live chunks were already fed);
  /// for fs `raw` is the file content or the ids array; for exec/decision it
  /// is the envelope/answer string.
  Final(String, Bool, String, String)
  /// One streamed LLM chunk record line for request `id` (NDJSON record,
  /// fed straight into `abi_llm_stream_feed`).
  Chunk(String, String)
  /// Abort a streaming LLM request: the worker stops reading and settles the
  /// seam with the cancellation records (mirrors the JS SAB cancel flag
  /// producing `{"t":"finish","r":"error","code":"cancelled"}`).
  Abort(String)
}

///|
pub fn parse_seam_line(line : String) -> SeamRequest raise {
  let value = @json.parse(line)
  guard value is Object(fields) else {
    raise Failure("seam request is not an object")
  }
  let id = match fields.get("id") {
    Some(String(text)) => text
    _ => ""
  }
  match fields.get("kind") {
    Some(String("fs")) => {
      let op = match fields.get("op") {
        Some(String(text)) => text
        _ => ""
      }
      let session_id = match fields.get("session") {
        Some(String(text)) => text
        _ => ""
      }
      let content = match fields.get("content") {
        Some(String(text)) => text
        _ => ""
      }
      Fs(id, op, session_id, content)
    }
    Some(String("exec")) =>
      Exec(id, match fields.get("request") {
        Some(String(text)) => text
        _ => "{}"
      })
    Some(String("llm")) =>
      Llm(id, match fields.get("request") {
        Some(String(text)) => text
        _ => "{}"
      })
    Some(String("decision")) =>
      Decision(id, match fields.get("payload") {
        Some(String(text)) => text
        _ => "{}"
      })
    _ => raise Failure("unknown seam request kind")
  }
}

///|
pub fn parse_seam_reply(line : String) -> SeamReply raise {
  let value = @json.parse(line)
  guard value is Object(fields) else {
    raise Failure("seam reply is not an object")
  }
  let id = match fields.get("id") {
    Some(String(text)) => text
    _ => ""
  }
  if fields.get("abort") is Some(True) {
    return Abort(id)
  }
  match fields.get("chunk") {
    Some(String(line)) => return Chunk(id, line)
    _ => ()
  }
  let ok = fields.get("ok") is Some(True)
  let raw = match fields.get("raw") {
    Some(String(text)) => text
    _ => ""
  }
  let error = match fields.get("error") {
    Some(String(text)) => text
    _ => ""
  }
  Final(id, ok, raw, error)
}

///|
/// Encode one seam request line (no trailing newline).
pub fn encode_seam_request(request : SeamRequest) -> String {
  let pairs : Array[(String, Json)] = match request {
    Fs(id, op, session_id, content) => [
      ("kind", Json::string("fs")),
      ("id", Json::string(id)),
      ("op", Json::string(op)),
      ("session", Json::string(session_id)),
      ("content", Json::string(content)),
    ]
    Exec(id, request) => [
      ("kind", Json::string("exec")),
      ("id", Json::string(id)),
      ("request", Json::string(request)),
    ]
    Llm(id, request) => [
      ("kind", Json::string("llm")),
      ("id", Json::string(id)),
      ("request", Json::string(request)),
    ]
    Decision(id, payload) => [
      ("kind", Json::string("decision")),
      ("id", Json::string(id)),
      ("payload", Json::string(payload)),
    ]
  }
  object_of(pairs).stringify()
}

///|
/// Encode one seam reply line (no trailing newline).
pub fn encode_seam_reply(reply : SeamReply) -> String {
  match reply {
    Final(id, ok, raw, error) =>
      object_of([
        ("id", Json::string(id)),
        ("ok", Json::boolean(ok)),
        ("raw", Json::string(raw)),
        ("error", Json::string(error)),
      ]).stringify()
    Chunk(id, line) =>
      object_of([
        ("id", Json::string(id)),
        ("chunk", Json::string(line)),
      ]).stringify()
    Abort(id) => object_of([("id", Json::string(id)), ("abort", Json::boolean(true))]).stringify()
  }
}
